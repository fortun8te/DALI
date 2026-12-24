import Accelerate
import AVFoundation
import Foundation

public final class FormatConverter {
    public static let pipeSampleRate: Double = 44100
    public static let pipeChannels: AVAudioChannelCount = 2

    private let converter: AVAudioConverter
    private let outFormat, inFormat, floatFormat: AVAudioFormat
    private var outBuf: AVAudioPCMBuffer?
    private var s16Scratch = [Int16]()
    private var rng: UInt32 = 0x9E3779B9
    private var volume: PCMVolumeRamp
    private var peaks = PeakGuard()
    private var oneSidedFrames = 0
    private var activeChannel = 0
    private var monoBlend: Float = 0

    public var appliedMasterGain: Double { volume.applied }
    public private(set) var outputWasSilent = true
    public private(set) var sourceMeanSquare = 0.0, outputMeanSquare = 0.0
    public private(set) var signalSampleCount = 0

    public init?(from inputFormat: AVAudioFormat, initialGain: Double = 1) {
        volume = PCMVolumeRamp(initialGain: initialGain)
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.pipeSampleRate,
                                      channels: Self.pipeChannels, interleaved: true),
              let flt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.pipeSampleRate,
                                      channels: Self.pipeChannels, interleaved: true),
              let conv = AVAudioConverter(from: inputFormat, to: flt) else { return nil }
        conv.sampleRateConverterQuality = .max
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        conv.primeMethod = .none
        outFormat = out; floatFormat = flt; inFormat = inputFormat; converter = conv
    }

    public func accepts(_ format: AVAudioFormat) -> Bool { format == inFormat }
    public func fadeInNextBuffer() { volume.fadeIn(sampleRate: outFormat.sampleRate) }

    public func convert(_ buffer: AVAudioPCMBuffer, masterGain: Double = 1) -> Data? {
        sourceMeanSquare = 0; outputMeanSquare = 0; signalSampleCount = 0
        let inRate = buffer.format.sampleRate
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

        var fed = false, convError: NSError?
        let status = converter.convert(to: outBuf, error: &convError) { _, outStatus in
            if fed { outStatus.pointee = .noDataNow; return nil }
            fed = true; outStatus.pointee = .haveData; return buffer
        }
        guard status != .error, outBuf.frameLength > 0, let ch = outBuf.floatChannelData else { return nil }
        let count = Int(outBuf.frameLength) * Int(outFormat.channelCount)
        let samples = UnsafeMutableBufferPointer(start: ch[0], count: count)

        if outFormat.channelCount == 2 {
            let frames = Int(outBuf.frameLength)
            var leftSq = 0.0, rightSq = 0.0
            for f in 0..<frames {
                let l = samples[f * 2], r = samples[f * 2 + 1]
                if l.isFinite { leftSq += Double(l) * Double(l) }
                if r.isFinite { rightSq += Double(r) * Double(r) }
            }
            let denom = Double(max(1, frames))
            let louder = max(leftSq / denom, rightSq / denom), quieter = min(leftSq / denom, rightSq / denom)
            // Fill only the missing channel, and only once two seconds of the same side
            // say this is a one-ear recording. Sooner pulls panned intros to the middle.
            // Genuine stereo comes back over 5 ms, so handing over never clicks.
            let channel = leftSq >= rightSq ? 0 : 1
            let oneSided = quieter < louder * 0.001
            // Digital silence between words carries no channel information.
            if louder > 0 && (!oneSided || activeChannel != channel) {
                if monoBlend > 0 {
                    let step: Float = 1 / Float(Self.pipeSampleRate * 0.005)
                    for f in 0..<frames where monoBlend > 0 {
                        monoBlend = max(0, monoBlend - step)
                        fill(samples, frame: f, from: activeChannel)
                    }
                }
                oneSidedFrames = 0
                monoBlend = 0
                activeChannel = channel
            }
            if oneSided, louder > 1.6e-5 || monoBlend > 0 {
                let threshold = Int(Self.pipeSampleRate * 2)
                let start = min(frames, threshold - oneSidedFrames)
                oneSidedFrames += start
                let step: Float = 1 / Float(Self.pipeSampleRate * 0.05)
                for f in start..<frames {
                    monoBlend = min(1, monoBlend + step)
                    fill(samples, frame: f, from: channel)
                }
            }
        }

        var sourceSquares = 0.0
        for s in samples where s.isFinite { sourceSquares += Double(s) * Double(s) }
        sourceMeanSquare = sourceSquares / Double(count)
        outputWasSilent = sourceSquares == 0
        volume.apply(to: samples, channels: Int(outFormat.channelCount), sampleRate: outFormat.sampleRate, gain: masterGain)
        peaks.apply(to: samples, channels: Int(outFormat.channelCount))

        if s16Scratch.count < count { s16Scratch = [Int16](repeating: 0, count: count + 1024) }
        s16Scratch.withUnsafeMutableBufferPointer { dst in
            Self.quantize(UnsafeBufferPointer(start: ch[0], count: count), into: dst, rng: &rng)
        }
        var outputSquares = 0.0
        for i in 0..<count { let v = Double(s16Scratch[i]); outputSquares += v * v }
        outputMeanSquare = outputSquares / (Double(count) * 32768.0 * 32768.0)
        signalSampleCount = count
        return s16Scratch.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count * MemoryLayout<Int16>.size) }
    }

    private func fill(_ samples: UnsafeMutableBufferPointer<Float>, frame f: Int, from channel: Int) {
        let source = samples[f * 2 + channel], dest = f * 2 + (1 - channel)
        let prior = samples[dest].isFinite ? samples[dest] : 0
        if source.isFinite { samples[dest] = prior + (source - prior) * monoBlend }
    }

    static func quantize(_ src: UnsafeBufferPointer<Float>, into dst: UnsafeMutableBufferPointer<Int16>, rng: inout UInt32) {
        let n = src.count
        if !src.contains(where: { $0 != 0 }) { for i in 0..<n { dst[i] = 0 }; return }
        var s = rng == 0 ? 0x9E3779B9 : rng
        let inv = Float(1.0 / 4294967296.0)
        for i in 0..<n {
            s ^= s << 13; s ^= s >> 17; s ^= s << 5; let a = Float(s) * inv
            s ^= s << 13; s ^= s >> 17; s ^= s << 5; let b = Float(s) * inv
            let x = src[i]
            dst[i] = x.isFinite ? Int16(max(-32768, min(32767, (x * 32768.0 + (a + b - 1.0)).rounded(.toNearestOrAwayFromZero)))) : 0
        }
        rng = s
    }
}

/// Turns the music down for the moment it would pass full scale, instead of cutting
/// its tops off. macOS hands over more than full scale whenever two apps add up or a
/// loud master is resampled. Below full scale it does nothing at all, bit for bit.
struct PeakGuard {
    static let ceiling: Float = 0.9995
    /// The turn-down starts this long before the peak, within the buffer in hand.
    private static let attackFrames = 64
    private static let release: Float = 1 - expf(-1 / (0.12 * 44_100))
    private var gain: Float = 1
    private var curve = [Float]()

    mutating func apply(to samples: UnsafeMutableBufferPointer<Float>, channels: Int) {
        guard channels > 0, let base = samples.baseAddress, samples.count >= channels else { return }
        var peak: Float = 0
        vDSP_maxmgv(base, 1, &peak, vDSP_Length(samples.count))
        // NaN fails the comparison and takes the careful path below.
        if peak <= Self.ceiling, gain == 1 { return }

        let frames = samples.count / channels
        if curve.count < frames { curve = [Float](repeating: 1, count: frames) }
        for f in 0..<frames {
            var top: Float = 0
            for c in 0..<channels { let v = abs(samples[f * channels + c]); if v.isFinite { top = max(top, v) } }
            curve[f] = top > Self.ceiling ? Self.ceiling / top : 1
        }
        // Walk back from each peak so the gain is already down when it arrives.
        var need: Float = 1, slope: Float = 0
        for f in stride(from: frames - 1, through: 0, by: -1) {
            if curve[f] <= need { need = curve[f]; slope = (1 - need) / Float(Self.attackFrames) }
            else { need = min(1, need + slope); curve[f] = min(curve[f], need) }
        }
        for f in 0..<frames {
            gain = min(curve[f], gain + (1 - gain) * Self.release)
            if gain > 0.99999 { gain = 1 }
            for c in 0..<channels { samples[f * channels + c] *= gain }
        }
    }
}
