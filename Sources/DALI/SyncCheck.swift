import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

enum DeviceLatency {
    static func defaultDevice(input: Bool) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var dev = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let ok = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr
        return ok && dev != kAudioObjectUnknown ? dev : nil
    }

    static func nominalRate(_ device: AudioObjectID) -> Double? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0), size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate) == noErr,
              rate.isFinite, rate >= 8_000 else { return nil }
        return rate
    }

    private static func frames(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var val = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val) == noErr ? val : 0
    }

    private static func firstStream(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else { return nil }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &streams) == noErr ? streams.first : nil
    }

    static func inputSeconds(_ device: AudioObjectID) -> Double {
        guard let rate = nominalRate(device) else { return 0 }
        let scope = kAudioObjectPropertyScopeInput
        var total = frames(device, kAudioDevicePropertyLatency, scope)
        if let s = firstStream(device, scope) { total += frames(s, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) }
        return Double(total) / rate
    }

    static func outputSeconds(_ device: AudioObjectID) -> Double {
        guard let rate = nominalRate(device) else { return 0 }
        let scope = kAudioObjectPropertyScopeOutput
        var total = frames(device, kAudioDevicePropertyLatency, scope)
            + frames(device, kAudioDevicePropertySafetyOffset, scope)
            + frames(device, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal)
        if let s = firstStream(device, scope) { total += frames(s, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) }
        let sec = Double(total) / rate
        return sec.isFinite ? min(max(sec, 0), 0.1) : 0
    }
}

final class MicRecorder: @unchecked Sendable {
    struct Recording {
        var samples: [Float]
        let sampleRate: Double
        let startSec: Double
    }
    enum Failure: Error { case noMicrophone, start(OSStatus), noTimestamps, noAudio }

    private let lock = NSLock()
    private var samples: [Float] = []
    private var firstSampleTime: Double?, firstHostSec: Double?
    private var wanted = 0, done = false
    private var continuation: CheckedContinuation<Recording, Error>?
    private var started: (@Sendable () -> Void)?
    private var queue: AudioQueueRef?
    private var rate = 48_000.0, inputLatency = 0.0

    static func hostSeconds(_ host: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(host)) / 1_000_000_000 }

    func record(seconds: Double, started: @escaping @Sendable () -> Void) async throws -> Recording {
        guard let device = DeviceLatency.defaultDevice(input: true) else { throw Failure.noMicrophone }
        rate = DeviceLatency.nominalRate(device) ?? 48_000
        inputLatency = DeviceLatency.inputSeconds(device)
        wanted = Int(seconds * rate)
        self.started = started
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); self.continuation = continuation; lock.unlock()
            var format = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
            var ref: AudioQueueRef?
            let status = AudioQueueNewInputWithDispatchQueue(&ref, &format, 0,
                                                             DispatchQueue(label: "dali.sync.mic", qos: .userInitiated)) {
                [weak self] aq, buffer, start, _, _ in self?.receive(aq, buffer, start)
            }
            guard status == noErr, let ref else { finish(.failure(Failure.start(status))); return }
            queue = ref
            for _ in 0..<4 {
                var buf: AudioQueueBufferRef?
                if AudioQueueAllocateBuffer(ref, 4096 * 4, &buf) == noErr, let buf { AudioQueueEnqueueBuffer(ref, buf, 0, nil) }
            }
            let startStatus = AudioQueueStart(ref, nil)
            if startStatus != noErr { finish(.failure(Failure.start(startStatus))) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds + 3) { [weak self] in self?.finish(.failure(Failure.noAudio)) }
        }
    }

    private func receive(_ aq: AudioQueueRef, _ buffer: AudioQueueBufferRef, _ start: UnsafePointer<AudioTimeStamp>) {
        let count = Int(buffer.pointee.mAudioDataByteSize) / 4
        let stamp = start.pointee
        var notifyStarted: (@Sendable () -> Void)?
        lock.lock()
        if done { lock.unlock(); return }
        if count > 0 {
            if firstSampleTime == nil {
                guard stamp.mFlags.contains(.hostTimeValid), stamp.mFlags.contains(.sampleTimeValid) else {
                    lock.unlock(); finish(.failure(Failure.noTimestamps)); return
                }
                firstSampleTime = stamp.mSampleTime
                firstHostSec = Self.hostSeconds(stamp.mHostTime)
                notifyStarted = started; started = nil
            }
            if let first = firstSampleTime, stamp.mFlags.contains(.sampleTimeValid) {
                let at = Int((stamp.mSampleTime - first).rounded())
                if at > samples.count, at - samples.count < Int(rate) {
                    samples.append(contentsOf: repeatElement(0, count: at - samples.count))
                }
            }
            let ptr = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
            samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
        }
        let complete = samples.count >= wanted
        lock.unlock()
        notifyStarted?()
        if complete {
            lock.lock()
            let rec = Recording(samples: samples, sampleRate: rate, startSec: (firstHostSec ?? 0) - inputLatency)
            lock.unlock()
            finish(.success(rec))
        } else {
            AudioQueueEnqueueBuffer(aq, buffer, 0, nil)
        }
    }

    private func finish(_ result: Result<Recording, Error>) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let cont = continuation; continuation = nil
        let q = queue; queue = nil
        lock.unlock()
        // The lock transfers sole ownership to this one teardown work item.
        // Never block the input callback waiting for its own queue to stop.
        if let q {
            let teardown = DispatchWorkItem { AudioQueueStop(q, true); AudioQueueDispose(q, true) }
            DispatchQueue.global(qos: .userInitiated).async(execute: teardown)
        }
        cont?.resume(with: result)
    }
}
