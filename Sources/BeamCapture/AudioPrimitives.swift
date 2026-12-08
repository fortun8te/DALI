import CoreAudio
import Foundation
import Synchronization

// MARK: - Shared HAL Helpers

enum HAL {
    static func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> T? {
        var a = addr(sel), size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment) { buf in
            guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, buf.baseAddress!) == noErr,
                  size == MemoryLayout<T>.size else { return nil }
            return buf.load(as: T.self)
        }
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel), value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard withUnsafeMutablePointer(to: &value, { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }) == noErr,
              let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static func objectList(_ sel: AudioObjectPropertySelector) -> [AudioObjectID]? {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var a = addr(sel), size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr,
              size % UInt32(MemoryLayout<AudioObjectID>.size) == 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count <= 4096 else { return nil }
        if count == 0 { return [] }
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}

// MARK: - Lock-free SPSC Audio Ring

final class AudioRing: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutableRawPointer
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)

    init(capacity requested: Int) {
        var c = 1 << 12
        while c < requested { c <<= 1 }
        capacity = c; mask = c - 1
        storage = UnsafeMutableRawPointer.allocate(byteCount: c, alignment: 64)
        memset(storage, 0, c)
    }

    deinit { storage.deallocate() }

    @inline(__always) func freeBytes() -> Int { capacity - (head.load(ordering: .relaxed) &- tail.load(ordering: .acquiring)) }
    @inline(__always) func readableBytes() -> Int { head.load(ordering: .acquiring) &- tail.load(ordering: .relaxed) }
    @inline(__always) func commit(_ n: Int) { head.store(head.load(ordering: .relaxed) &+ n, ordering: .releasing) }
    @inline(__always) func release(_ n: Int) { tail.store(tail.load(ordering: .relaxed) &+ n, ordering: .releasing) }

    @inline(__always)
    func copyIn(_ src: UnsafeRawPointer, count: Int, at offset: Int) {
        guard count > 0 else { return }
        let start = (head.load(ordering: .relaxed) &+ offset) & mask
        let first = min(count, capacity - start)
        memcpy(storage + start, src, first)
        if first < count { memcpy(storage, src + first, count - first) }
    }

    @inline(__always)
    func copyOut(_ dst: UnsafeMutableRawPointer, count: Int, at offset: Int) {
        guard count > 0 else { return }
        let start = (tail.load(ordering: .relaxed) &+ offset) & mask
        let first = min(count, capacity - start)
        memcpy(dst, storage + start, first)
        if first < count { memcpy(dst + first, storage, count - first) }
    }
}

// MARK: - PCM Volume Ramp

struct PCMVolumeRamp {
    private(set) var applied: Double
    private var target: Double
    private var remaining = 0
    private var step = 0.0
    static let rampSeconds = 0.015
    static let fadeInSeconds = 0.008

    init(initialGain: Double = 1) {
        let g = initialGain.isFinite ? min(max(initialGain, 0), 1) : 0
        applied = g; target = g
    }

    mutating func fadeIn(sampleRate: Double) {
        guard sampleRate.isFinite, sampleRate > 0, target > 0 else { return }
        applied = 0
        remaining = max(1, Int(min(sampleRate, 768_000) * Self.fadeInSeconds))
        step = target / Double(remaining)
    }

    mutating func apply(to samples: UnsafeMutableBufferPointer<Float>, channels: Int,
                        sampleRate: Double, gain: Double) {
        guard channels > 0, sampleRate.isFinite, sampleRate > 0 else { return }
        let requested = gain.isFinite ? min(max(gain, 0), 1) : target
        if requested != target {
            target = requested
            remaining = max(1, Int(min(sampleRate, 768_000) * Self.rampSeconds))
            step = (target - applied) / Double(remaining)
        }
        if applied == 1, target == 1 { return }
        let frames = samples.count / channels
        for frame in 0..<frames {
            if remaining > 0 { remaining -= 1; applied = remaining == 0 ? target : applied + step }
            let g = Float(applied)
            for ch in 0..<channels { let i = frame * channels + ch; samples[i] = g == 0 ? 0 : samples[i] * g }
        }
    }
}

// MARK: - Silence Detector

public struct SilenceDetector {
    public let thresholdDB: Double
    private(set) public var silentSeconds: Double = 0
    public init(thresholdDB: Double = -60) { self.thresholdDB = thresholdDB }

    @discardableResult
    public mutating func feed(rmsDB: Double, duration: Double) -> Double {
        silentSeconds = !(rmsDB >= thresholdDB) ? silentSeconds + duration : 0
        return silentSeconds
    }

    public static func rmsDB(int16Samples: UnsafePointer<Int16>, count: Int) -> Double {
        guard count > 0 else { return -120 }
        var acc = 0.0
        for i in 0..<count { let v = Double(int16Samples[i]) / 32768.0; acc += v * v }
        let rms = (acc / Double(count)).squareRoot()
        return rms > 0 ? 20 * log10(rms) : -120
    }
}

// MARK: - Audio Source Activity

public enum AudioSourceActivity {
    public struct ProcessOutput: Sendable {
        public let pid: pid_t?
        public let isRunningOutput: Bool?
        public init(pid: pid_t?, isRunningOutput: Bool?) { self.pid = pid; self.isRunningOutput = isRunningOutput }
    }

    public static func classify(_ processes: [ProcessOutput], source: ProcessTap.Source, ownPID: pid_t) -> Bool? {
        var unknown = false
        for p in processes {
            guard let pid = p.pid else { unknown = true; continue }
            switch source {
            case .system: if pid == ownPID { continue }
            case .process(let selectedPID): if pid != selectedPID { continue }
            }
            if p.isRunningOutput == true { return true }
            if p.isRunningOutput == nil { unknown = true }
        }
        return unknown ? nil : false
    }

    public static func isOutputActive(source: ProcessTap.Source) -> Bool? {
        guard let objects = HAL.objectList(kAudioHardwarePropertyProcessObjectList) else { return nil }
        if objects.isEmpty { return false }
        let ownPID = getpid()
        var processes = [ProcessOutput]()
        for obj in objects {
            let pid = (HAL.prop(obj, kAudioProcessPropertyPID) as UInt32?).map { pid_t(bitPattern: $0) }
            if source == .system, pid == ownPID || CallAudio.isCallProcess(obj) { continue }
            if case .process(let selectedPID) = source, let pid, pid != selectedPID { continue }
            let running = (HAL.prop(obj, kAudioProcessPropertyIsRunningOutput) as UInt32?).map { $0 != 0 }
            processes.append(ProcessOutput(pid: pid, isRunningOutput: running))
        }
        return classify(processes, source: source, ownPID: ownPID)
    }
}
