import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Synchronization

// MARK: - Realtime Side

final class TapContext: @unchecked Sendable {
    let ring: AudioRing
    let bufferCount, channelsPerBuffer, bytesPerFrame: Int
    static let maxFrames = 1 << 16, recordHeaderBytes = 12
    static let maximumRecordAgeNs: UInt64 = 250_000_000
    let callbacks = Atomic<Int>(0), overruns = Atomic<Int>(0), layoutErrors = Atomic<Int>(0), staleRecords = Atomic<Int>(0)

    init(ring: AudioRing, bufferCount: Int, channelsPerBuffer: Int) {
        self.ring = ring; self.bufferCount = bufferCount; self.channelsPerBuffer = channelsPerBuffer
        self.bytesPerFrame = channelsPerBuffer * MemoryLayout<Float>.size
    }

    @inline(__always)
    func deliver(_ list: UnsafePointer<AudioBufferList>) {
        _ = callbacks.wrappingAdd(1, ordering: .relaxed)
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard abl.count >= bufferCount else { _ = layoutErrors.wrappingAdd(1, ordering: .relaxed); return }
        let first = abl.count - bufferCount
        var frames = Int.max
        for i in 0..<bufferCount {
            let b = abl[first + i]
            guard b.mData != nil, Int(b.mNumberChannels) == channelsPerBuffer else {
                _ = layoutErrors.wrappingAdd(1, ordering: .relaxed); return
            }
            frames = min(frames, Int(b.mDataByteSize) / bytesPerFrame)
        }
        guard frames > 0, frames <= Self.maxFrames else { return }
        let payload = frames * bytesPerFrame, need = Self.recordHeaderBytes + bufferCount * payload
        guard ring.freeBytes() >= need else { _ = overruns.wrappingAdd(1, ordering: .relaxed); return }
        var f32 = UInt32(truncatingIfNeeded: frames), hostTime = AudioGetCurrentHostTime()
        withUnsafeBytes(of: &f32) { ring.copyIn($0.baseAddress!, count: 4, at: 0) }
        withUnsafeBytes(of: &hostTime) { ring.copyIn($0.baseAddress!, count: 8, at: 4) }
        for i in 0..<bufferCount {
            ring.copyIn(UnsafeRawPointer(abl[first + i].mData!), count: payload, at: Self.recordHeaderBytes + i * payload)
        }
        ring.commit(need)
    }
}

private func tapIOProc(_: AudioObjectID, _: UnsafePointer<AudioTimeStamp>,
                       _ input: UnsafePointer<AudioBufferList>, _: UnsafePointer<AudioTimeStamp>,
                       _: UnsafeMutablePointer<AudioBufferList>, _: UnsafePointer<AudioTimeStamp>,
                       _ clientData: UnsafeMutableRawPointer?) -> OSStatus {
    if let clientData { Unmanaged<TapContext>.fromOpaque(clientData)._withUnsafeGuaranteedRef { $0.deliver(input) } }
    return noErr
}

final class TapConsumer: @unchecked Sendable {
    private let ctx: TapContext, format: AVAudioFormat, handler: ((AVAudioPCMBuffer) -> Void)?
    private let stopFlag = Atomic<Bool>(false), finished = DispatchSemaphore(value: 0)

    init(context: TapContext, format: AVAudioFormat, handler: ((AVAudioPCMBuffer) -> Void)?) {
        ctx = context; self.format = format; self.handler = handler
    }

    func start() {
        let t = Thread { [self] in run(); finished.signal() }
        t.name = "beam.tap.consumer"; t.qualityOfService = .userInteractive; t.start()
    }

    func requestStop() { stopFlag.store(true, ordering: .releasing) }
    func waitForCompletion(timeout: TimeInterval) -> Bool { finished.wait(timeout: .now() + timeout) == .success }

    private func run() {
        var capacity: AVAudioFrameCount = 4096
        guard var pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        let ring = ctx.ring, bytesPerFrame = ctx.bytesPerFrame, perBuffer = ctx.channelsPerBuffer
        while !stopFlag.load(ordering: .acquiring) {
            var drained = false
            while !stopFlag.load(ordering: .acquiring), ring.readableBytes() >= TapContext.recordHeaderBytes {
                drained = true
                var f32: UInt32 = 0, capturedHost: UInt64 = 0
                ring.copyOut(&f32, count: 4, at: 0)
                let frames = Int(f32), payload = frames * bytesPerFrame
                let recordBytes = TapContext.recordHeaderBytes + ctx.bufferCount * payload
                guard frames > 0, frames <= TapContext.maxFrames, ring.readableBytes() >= recordBytes else {
                    ring.release(ring.readableBytes()); break
                }
                ring.copyOut(&capturedHost, count: 8, at: 4)
                let hostNow = AudioGetCurrentHostTime()
                if hostNow >= capturedHost,
                   AudioConvertHostTimeToNanos(hostNow - capturedHost) > TapContext.maximumRecordAgeNs {
                    ring.release(recordBytes); _ = ctx.staleRecords.wrappingAdd(1, ordering: .relaxed); continue
                }
                if capacity < AVAudioFrameCount(frames) {
                    capacity = AVAudioFrameCount(frames)
                    guard let bigger = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                        ring.release(recordBytes); continue
                    }
                    pcm = bigger
                }
                pcm.frameLength = AVAudioFrameCount(frames)
                let dst = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
                var ok = dst.count >= ctx.bufferCount
                if ok {
                    for i in 0..<ctx.bufferCount {
                        guard let m = dst[i].mData else { ok = false; break }
                        ring.copyOut(m, count: payload, at: TapContext.recordHeaderBytes + i * payload)
                        let p = m.assumingMemoryBound(to: Float.self)
                        for j in 0..<(frames * perBuffer) {
                            // Past full scale is real music here. Clipping it now would be
                            // audible for good; the converter turns it down instead.
                            let v = p[j], a = abs(v)
                            if a < 1e-20 || a > 8.0 || a.isNaN { p[j] = a > 8.0 ? (v > 0 ? 8.0 : -8.0) : 0 }
                        }
                    }
                }
                ring.release(recordBytes)
                if ok, !stopFlag.load(ordering: .acquiring) { handler?(pcm) }
            }
            usleep(drained ? 5000 : 2000)
        }
    }
}

// MARK: - Exclusion Refresh

enum ProcessTapExclusionRefresh {
    enum Result: Equatable { case unchanged, updated, failed, stale }

    private struct Identity: Equatable {
        let uuid: UUID, name: String, isPrivate: Bool, isExclusive: Bool
        let isMixdown: Bool, isMono: Bool, mute: CATapMuteBehavior, deviceUID: String?
        init(_ d: CATapDescription) {
            uuid = d.uuid; name = d.name; isPrivate = d.isPrivate; isExclusive = d.isExclusive
            isMixdown = d.isMixdown; isMono = d.isMono; mute = d.muteBehavior; deviceUID = d.deviceUID
        }
    }

    static func apply(previous: Set<AudioObjectID>, requested: Set<AudioObjectID>,
                      isCurrent: () -> Bool, read: () -> CATapDescription?,
                      write: (CATapDescription) -> OSStatus,
                      wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Result {
        guard isCurrent() else { return .stale }
        guard !requested.isSubset(of: previous) else { return .unchanged }
        guard let description = read() else { return isCurrent() ? .failed : .stale }
        guard isCurrent() else { return .stale }
        let identity = Identity(description), originalProcesses = Set(description.processes)
        description.processes = requested.sorted()
        guard isCurrent() else { return .stale }
        let status = write(description)
        guard isCurrent() else { return .stale }
        guard status == noErr else { return .failed }
        for attempt in 0...5 {
            guard isCurrent() else { return .stale }
            guard let accepted = read() else { return isCurrent() ? .failed : .stale }
            guard isCurrent() else { return .stale }
            guard Identity(accepted) == identity else { return .failed }
            let processes = Set(accepted.processes)
            if processes == requested { return .updated }
            guard processes == originalProcesses, attempt < 5 else { return .failed }
            guard isCurrent() else { return .stale }
            wait(0.01)
            guard isCurrent() else { return .stale }
        }
        return .failed
    }
}

// MARK: - ProcessTap

public final class ProcessTap: @unchecked Sendable {
    public struct TapError: Error, CustomStringConvertible {
        public let stage: String
        public let status: OSStatus
        public var description: String { "ProcessTap failed at \(stage): OSStatus \(status)" }
    }

    public enum Source: Equatable, Sendable { case system, process(pid_t) }

    private var tapID = AudioObjectID(kAudioObjectUnknown), aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var context: TapContext?, consumer: TapConsumer?
    private let eventQueue = DispatchQueue(label: "beam.tap.events")

    public private(set) var tapFormat: AVAudioFormat?
    public private(set) var clockAnchored = false
    public var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    public var onInvalidated: ((String) -> Void)?
    public var excludeOwnProcess = false

    public var callbackCount: Int { context?.callbacks.load(ordering: .relaxed) ?? 0 }
    public var overrunCount: Int {
        (context?.overruns.load(ordering: .relaxed) ?? 0) + (context?.staleRecords.load(ordering: .relaxed) ?? 0)
    }
    public var layoutErrorCount: Int { context?.layoutErrors.load(ordering: .relaxed) ?? 0 }

    private let stopping = Atomic<Bool>(false), invalidated = Atomic<Bool>(false), eventGeneration = Atomic<Int>(0)
    private var anchorUID: String?, excludedCallObjects: Set<AudioObjectID>?, ownExcludedObject: AudioObjectID?
    private var startRate = 0.0
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    private static let aggregateUIDPrefix = "com.dali.beam.tap.", aggregateName = "Beam Tap Aggregate"
    private static let liveAggregates = Mutex<Set<AudioObjectID>>([])
    private static let quarantinedContexts = Mutex<[ObjectIdentifier: TapContext]>([:])
    private static let teardownFailures = Atomic<Int>(0)
    public static var teardownFailureCount: Int { teardownFailures.load(ordering: .relaxed) }

    public init() {}
    public static func ownProcessObjectExists() -> Bool { (try? processObject(for: getpid())) != nil }

    private func ownExclusion() -> [AudioObjectID] {
        guard excludeOwnProcess else { return [] }
        if let own = ownExcludedObject { return [own] }
        guard let own = try? Self.processObject(for: getpid()) else { return [] }
        ownExcludedObject = own
        return [own]
    }

    public func start(muteLocal: Bool = false, source: Source = .system) throws {
        if tapID != kAudioObjectUnknown || aggregateID != kAudioObjectUnknown || ioProcID != nil {
            stop()
            guard ioProcID == nil else { throw TapError(stage: "previous tap teardown", status: -3) }
        }
        _ = eventGeneration.wrappingAdd(1, ordering: .relaxed)
        stopping.store(false, ordering: .releasing)
        invalidated.store(false, ordering: .relaxed)
        var ok = false
        defer { if !ok { stop() } }

        Self.sweepStaleAggregates()

        let desc: CATapDescription
        switch source {
        case .system:
            var calls = CallAudio.leftOutObjects(in: CallAudio.currentProcesses())
            if excludeOwnProcess {
                let own = ownExclusion()
                guard !own.isEmpty else { throw TapError(stage: "own process not an audio client", status: -4) }
                calls.append(contentsOf: own.filter { !calls.contains($0) })
            }
            excludedCallObjects = Set(calls)
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: calls)
        case .process(let pid):
            excludedCallObjects = nil
            desc = CATapDescription(stereoMixdownOfProcesses: [try Self.processObject(for: pid)])
        }
        desc.name = "Beam System Tap"; desc.isPrivate = true
        desc.muteBehavior = muteLocal ? .mutedWhenTapped : .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown), newAggID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard status == noErr else { throw TapError(stage: "create tap", status: status) }
        tapID = newTapID

        let clockUID = Self.defaultOutputDeviceUID()
        var anchored = clockUID != nil
        var aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: Self.aggregateName,
            kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        if let clockUID {
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey] = clockUID
            aggDesc[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: clockUID]]
        }
        status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        if status != noErr && anchored {
            aggDesc.removeValue(forKey: kAudioAggregateDeviceMainSubDeviceKey)
            aggDesc.removeValue(forKey: kAudioAggregateDeviceSubDeviceListKey)
            anchored = false
            status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        }
        guard status == noErr else { throw TapError(stage: "create aggregate", status: status) }
        clockAnchored = anchored; anchorUID = clockUID; aggregateID = newAggID
        Self.liveAggregates.withLock { _ = $0.insert(newAggID) }

        guard var asbd: AudioStreamBasicDescription = HAL.prop(tapID, kAudioTapPropertyFormat),
              let format = AVAudioFormat(streamDescription: &asbd) else {
            throw TapError(stage: "read tap format", status: -1)
        }
        guard format.commonFormat == .pcmFormatFloat32, format.sampleRate.isFinite,
              format.sampleRate > 0, format.sampleRate <= 768_000, (1...8).contains(Int(format.channelCount)) else {
            throw TapError(stage: "unsupported tap format", status: -2)
        }
        tapFormat = format; startRate = Self.nominalRate(aggregateID)

        let interleaved = format.isInterleaved
        let ctx = TapContext(
            ring: AudioRing(capacity: min(1 << 22, Int(format.sampleRate * Double(format.channelCount) * 4 * 0.5))),
            bufferCount: interleaved ? 1 : Int(format.channelCount),
            channelsPerBuffer: interleaved ? Int(format.channelCount) : 1)
        context = ctx
        let cons = TapConsumer(context: ctx, format: format, handler: onBuffer)
        consumer = cons

        status = AudioDeviceCreateIOProcID(aggregateID, tapIOProc, Unmanaged.passUnretained(ctx).toOpaque(), &ioProcID)
        guard status == noErr, ioProcID != nil else { throw TapError(stage: "create ioproc", status: status) }
        cons.start(); eventQueue.sync { installListeners() }
        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else { throw TapError(stage: "start device", status: status) }
        ok = true
    }

    private func installListeners() {
        let sys = AudioObjectID(kAudioObjectSystemObject), generation = eventGeneration.load(ordering: .relaxed)
        func add(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector, _ why: String) {
            var addr = HAL.addr(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.eventGeneration.load(ordering: .acquiring) == generation else { return }
                self.evaluate(trigger: why)
            }
            if AudioObjectAddPropertyListenerBlock(obj, &addr, eventQueue, block) == noErr {
                listeners.append((obj, addr, block))
            }
        }
        add(sys, kAudioHardwarePropertyDefaultOutputDevice, "default_output_changed")
        add(sys, kAudioHardwarePropertyServiceRestarted, "hal_restarted")
        add(aggregateID, kAudioDevicePropertyNominalSampleRate, "rate_changed")
        add(aggregateID, kAudioDevicePropertyDeviceIsAlive, "aggregate_dead")
        add(tapID, kAudioTapPropertyFormat, "tap_format_changed")
        if excludedCallObjects != nil { add(sys, kAudioHardwarePropertyProcessObjectList, "process_list_changed") }
    }

    private func removeListeners() {
        for (obj, addr, block) in listeners { var a = addr; AudioObjectRemovePropertyListenerBlock(obj, &a, eventQueue, block) }
        listeners.removeAll()
    }

    private func evaluate(trigger: String) {
        guard !stopping.load(ordering: .relaxed) else { return }
        let generation = eventGeneration.load(ordering: .acquiring)
        var reason: String?
        if trigger == "hal_restarted" { reason = trigger }
        else if (HAL.prop(aggregateID, kAudioDevicePropertyDeviceIsAlive) as UInt32?) == 0 { reason = "aggregate_dead" }
        else if Self.defaultOutputDeviceUID() != anchorUID { reason = "default_output_changed" }
        else if startRate > 0, abs(Self.nominalRate(aggregateID) - startRate) > 0.5 { reason = "rate_changed" }
        // The ring's buffer layout is fixed at creation. Interleaving and
        // sample type can change while channel count and sample rate stay put.
        else if let f = tapFormat, let now = Self.currentTapFormat(tapID), now != f { reason = "tap_format_changed" }
        else if trigger == "process_list_changed", let excluded = excludedCallObjects {
            let requested = Set(CallAudio.leftOutObjects(in: CallAudio.currentProcesses()) + ownExclusion())
            let result = ProcessTapExclusionRefresh.apply(
                previous: excluded, requested: requested,
                isCurrent: { !self.stopping.load(ordering: .acquiring) && self.eventGeneration.load(ordering: .acquiring) == generation },
                read: { Self.currentTapDescription(self.tapID) },
                write: { Self.setTapDescription(self.tapID, description: $0) })
            switch result {
            case .updated: excludedCallObjects = requested
            case .failed: reason = "call_exclusion_update_failed"
            case .unchanged, .stale: break
            }
        }
        guard let reason, !stopping.load(ordering: .acquiring),
              eventGeneration.load(ordering: .acquiring) == generation,
              !invalidated.exchange(true, ordering: .relaxed) else { return }
        onInvalidated?(reason)
    }

    private static func currentTapDescription(_ tap: AudioObjectID) -> CATapDescription? {
        var addr = HAL.addr(kAudioTapPropertyDescription), desc: Unmanaged<CATapDescription>?
        var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        guard AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &desc) == noErr else { return nil }
        return desc?.takeRetainedValue()
    }

    private static func setTapDescription(_ tap: AudioObjectID, description: CATapDescription) -> OSStatus {
        var addr = HAL.addr(kAudioTapPropertyDescription)
        var value: UnsafeMutableRawPointer? = Unmanaged.passUnretained(description).toOpaque()
        return withExtendedLifetime(description) {
            AudioObjectSetPropertyData(tap, &addr, 0, nil, UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size), &value)
        }
    }

    private static func nominalRate(_ dev: AudioObjectID) -> Double {
        guard let r: Float64 = HAL.prop(dev, kAudioDevicePropertyNominalSampleRate), r.isFinite else { return 0 }
        return r
    }

    private static func currentTapFormat(_ tap: AudioObjectID) -> AVAudioFormat? {
        guard var asbd: AudioStreamBasicDescription = HAL.prop(tap, kAudioTapPropertyFormat) else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }

    private static func sweepStaleAggregates() {
        guard let ids = HAL.objectList(kAudioHardwarePropertyDevices) else { return }
        let live = liveAggregates.withLock { $0 }
        for id in ids where id != kAudioObjectUnknown && !live.contains(id) {
            let uid = HAL.string(id, kAudioDevicePropertyDeviceUID) ?? ""
            let name = HAL.string(id, kAudioObjectPropertyName) ?? ""
            guard uid.hasPrefix(aggregateUIDPrefix) || name == aggregateName else { continue }
            let st = AudioHardwareDestroyAggregateDevice(id)
            FileHandle.standardError.write(Data("ProcessTap: removed stale aggregate device \(id) (status \(st))\n".utf8))
        }
    }

    private static func defaultOutputDeviceUID() -> String? {
        guard let dev: AudioObjectID = HAL.prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              dev != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return HAL.string(dev, kAudioDevicePropertyDeviceUID)
    }

    private static func processObject(for pid: pid_t) throws -> AudioObjectID {
        var addr = HAL.addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var inPID = pid, obj = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeBytes(of: &inPID) { raw in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(raw.count), raw.baseAddress, &size, &obj)
        }
        guard status == noErr, obj != kAudioObjectUnknown else { throw TapError(stage: "translate pid \(pid)", status: status) }
        return obj
    }

    public func stop() {
        stopping.store(true, ordering: .releasing)
        _ = eventGeneration.wrappingAdd(1, ordering: .releasing)
        consumer?.requestStop()
        eventQueue.sync { removeListeners() }
        if let proc = ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, proc)
            let status = AudioDeviceDestroyIOProcID(aggregateID, proc)
            guard status == noErr else {
                FileHandle.standardError.write(Data("ProcessTap: IOProc teardown failed: \(status)\n".utf8))
                _ = Self.teardownFailures.wrappingAdd(1, ordering: .relaxed)
                if let context { Self.quarantinedContexts.withLock { $0[ObjectIdentifier(context)] = context } }
                return
            }
        }
        ioProcID = nil
        if let context { Self.quarantinedContexts.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(context)) } }
        consumer = nil; context = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            Self.liveAggregates.withLock { _ = $0.remove(aggregateID) }
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit { stop() }
}
