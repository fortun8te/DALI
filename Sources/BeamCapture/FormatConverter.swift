// Converts tap buffers (any Float32 layout/rate) to OwnTone pipe format:
// PCM signed 16-bit little-endian, 44100 Hz, 2 channels, interleaved.

import Foundation
import AVFoundation

public final class FormatConverter {
    public static let pipeSampleRate: Double = 44100
    public static let pipeChannels: AVAudioChannelCount = 2

    private let converter: AVAudioConverter
    private let outFormat: AVAudioFormat
    private let inFormat: AVAudioFormat
    // Reused across calls: one allocation per stream instead of one per buffer.
    private var outBuf: AVAudioPCMBuffer?     // Float32 interleaved @ 44.1k
    private let floatFormat: AVAudioFormat
    private var s16Scratch = [Int16]()
    private var rng: UInt32 = 0x9E3779B9      // xorshift32 state, persists across buffers

    private var volume: PCMVolumeRamp
    /// Consecutive frames where one stereo channel is active and the other is near-silent (e.g. mono call mic routed to L or R only).
    private var oneSidedFrames = 0
    /// Smooth 0...1 blend into centered mono so one-sided call audio plays evenly on both speakers without touching normal stereo music.
    private var monoBlend: Float = 0
    public var appliedMasterGain: Double { volume.applied }
    // Source state before software master gain, for tap/silence recovery.
    public private(set) var outputWasSilent = true
    // Linear power only on the consumer thread. The controller combines these
    // weighted by sample count and computes dB once per diagnostic snapshot.
    public private(set) var sourceMeanSquare = 0.0
    public private(set) var outputMeanSquare = 0.0
    public private(set) var signalSampleCount = 0

    public init?(from inputFormat: AVAudioFormat, initialGain: Double = 1) {
        volume = PCMVolumeRamp(initialGain: initialGain)
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
              inputFormat.channelCount > 0,
              let out = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: Self.pipeSampleRate,
                                      channels: Self.pipeChannels,
                                      interleaved: true),
              let flt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: Self.pipeSampleRate,
                                      channels: Self.pipeChannels,
                                      interleaved: true),
              let conv = AVAudioConverter(from: inputFormat, to: flt) else { return nil }
        // The tap almost always delivers 48k while the AirPlay pipe contract is
        // 44.1k, so EVERY sample passes through this resampler. The default SRC
        // quality is .medium — that, not the (lossless) ALAC AirPlay encode, is
        // what made the stream sound compressed. .max is the same SRC Core
        // Audio uses for sample-accurate offline conversion.
        conv.sampleRateConverterQuality = .max
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        // Streaming: do not prime with leading silence (adds latency / a gap).
        conv.primeMethod = .none
        // SRC stays in Float32; the only Int16 quantisation is our dithered one.
        outFormat = out
        floatFormat = flt
        inFormat = inputFormat
        converter = conv
    }

    /// True when `format` has the rate and channel count this converter was built
    /// for. A mismatch means the device reconfigured and a new converter is needed.
    public func accepts(_ format: AVAudioFormat) -> Bool {
        format == inFormat
    }

    /// Fade the next converted audio in from silence (see PCMVolumeRamp.fadeIn).
    public func fadeInNextBuffer() { volume.fadeIn(sampleRate: outFormat.sampleRate) }

    /// Convert one buffer; returns interleaved s16le bytes ready for the pipe.
    public func convert(_ buffer: AVAudioPCMBuffer, masterGain: Double = 1) -> Data? {
        sourceMeanSquare = 0; outputMeanSquare = 0; signalSampleCount = 0
        let inRate = buffer.format.sampleRate
        // A zero/NaN rate would make the capacity math inf/NaN, and
        // AVAudioFrameCount(inf) is a hard trap.
        guard inRate.isFinite, inRate > 0, buffer.frameLength > 0 else { return nil }
        let want = (Double(buffer.frameLength) * (outFormat.sampleRate / inRate)).rounded(.up) + 64
        guard want.isFinite, want > 0, want < 16_000_000 else { return nil }
        let capacity = AVAudioFrameCount(want)
        if outBuf == nil || outBuf!.frameCapacity < capacity {
            guard let b = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: capacity) else { return nil }
            outBuf = b
        }
        guard let outBuf else { return nil }
        outBuf.frameLength = 0

        var fed = false
        var convError: NSError?
        let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if fed { outStatus.pointee = .noDataNow; return nil }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, outBuf.frameLength > 0,
              let ch = outBuf.floatChannelData else { return nil }
        let count = Int(outBuf.frameLength) * Int(outFormat.channelCount)
        let samples = UnsafeMutableBufferPointer(start: ch[0], count: count)
        // Auto-center sustained one-sided audio (e.g. a call participant whose mono mic only outputs on L or R)
        // so it plays as clean mono across both speakers instead of only one side.
        if outFormat.channelCount == 2 {
            let frames = Int(outBuf.frameLength)
            var leftSq = 0.0, rightSq = 0.0
            for f in 0..<frames {
                let l = samples[f * 2], r = samples[f * 2 + 1]
                if l.isFinite { leftSq += Double(l) * Double(l) }
                if r.isFinite { rightSq += Double(r) * Double(r) }
            }
            let denom = Double(max(1, frames))
            let lMS = leftSq / denom, rMS = rightSq / denom
            let louder = max(lMS, rMS), quieter = min(lMS, rMS)
            // Active > -48 dBFS (~1.6e-5) and other channel > 30 dB quieter (1000x less power) for >= 150ms.
            let isOneSided = louder > 1.6e-5 && quieter < louder * 0.001
            if isOneSided {
                oneSidedFrames = min(oneSidedFrames + frames, 44100)
            } else if louder > 1.6e-5 {
                oneSidedFrames = max(0, oneSidedFrames - frames * 2)
            }
            let targetBlend: Float = oneSidedFrames >= Int(Self.pipeSampleRate * 0.15) ? 1.0 : 0.0
            if targetBlend > 0 || monoBlend > 0.001 {
                let step: Float = 1.0 / Float(max(1, Int(Self.pipeSampleRate * 0.05)))
                for f in 0..<frames {
                    if monoBlend < targetBlend { monoBlend = min(targetBlend, monoBlend + step) }
                    else if monoBlend > targetBlend { monoBlend = max(targetBlend, monoBlend - step) }
                    if monoBlend > 0.0001 {
                        let l = samples[f * 2], r = samples[f * 2 + 1]
                        let mono = (l + r) // One side is ~0, so l+r preserves full level of the active side.
                        samples[f * 2] = l + (mono - l) * monoBlend
                        samples[f * 2 + 1] = r + (mono - r) * monoBlend
                    }
                }
            }
        }
        var sourceSquares = 0.0
        for sample in samples where sample.isFinite {
            let value = Double(sample)
            sourceSquares += value * value
        }
        sourceMeanSquare = sourceSquares / Double(count)
        outputWasSilent = sourceSquares == 0
        volume.apply(to: samples, channels: Int(outFormat.channelCount),
                     sampleRate: outFormat.sampleRate, gain: masterGain)
        if s16Scratch.count < count { s16Scratch = [Int16](repeating: 0, count: count + 1024) }
        s16Scratch.withUnsafeMutableBufferPointer { dst in
            Self.quantize(UnsafeBufferPointer(start: ch[0], count: count), into: dst, rng: &rng)
        }
        var outputSquares = 0.0
        for index in 0..<count {
            let value = Double(s16Scratch[index])
            outputSquares += value * value
        }
        outputMeanSquare = outputSquares / (Double(count) * 32768.0 * 32768.0)
        signalSampleCount = count
        return s16Scratch.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count * MemoryLayout<Int16>.size) }
    }

    /// Float32 [-1,1] -> S16 with TPDF dither (+-1 LSB), round-to-nearest, clamped.
    /// An all-zero input stays exactly zero (no dither on digital silence).
    /// Non-finite samples become 0. `rng` is xorshift32 state, must be nonzero.
    static func quantize(_ src: UnsafeBufferPointer<Float>, into dst: UnsafeMutableBufferPointer<Int16>,
                         rng: inout UInt32) {
        let n = src.count
        var silent = true
        for i in 0..<n where src[i] != 0 { silent = false; break }
        if silent { for i in 0..<n { dst[i] = 0 }; return }
        var s = rng == 0 ? 0x9E3779B9 : rng
        let inv = Float(1.0 / 4294967296.0)
        for i in 0..<n {
            s ^= s << 13; s ^= s >> 17; s ^= s << 5
            let a = Float(s) * inv
            s ^= s << 13; s ^= s >> 17; s ^= s << 5
            let b = Float(s) * inv
            let d = a + b - 1.0                       // triangular in (-1, 1) LSB
            let x = src[i]
            if !x.isFinite { dst[i] = 0; continue }
            let v = (x * 32768.0 + d).rounded(.toNearestOrAwayFromZero)
            dst[i] = Int16(max(-32768, min(32767, v)))
        }
        rng = s
    }
}
