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
    private var oneSidedFrames = 0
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
            if louder > 1.6e-5 && quieter < louder * 0.001 { oneSidedFrames = min(oneSidedFrames + frames, 44100) }
            else if louder > 1.6e-5 { oneSidedFrames = max(0, oneSidedFrames - frames * 2) }
            let targetBlend: Float = oneSidedFrames >= Int(Self.pipeSampleRate * 0.15) ? 1.0 : 0.0
            if targetBlend > 0 || monoBlend > 0.001 {
                let step: Float = 1.0 / Float(max(1, Int(Self.pipeSampleRate * 0.05)))
                for f in 0..<frames {
                    monoBlend = monoBlend < targetBlend ? min(targetBlend, monoBlend + step) : max(targetBlend, monoBlend - step)
                    if monoBlend > 0.0001 {
                        let l = samples[f * 2], r = samples[f * 2 + 1], mono = l + r
                        samples[f * 2] = l + (mono - l) * monoBlend
                        samples[f * 2 + 1] = r + (mono - r) * monoBlend
                    }
                }
            }
        }

        var sourceSquares = 0.0
        for s in samples where s.isFinite { sourceSquares += Double(s) * Double(s) }
        sourceMeanSquare = sourceSquares / Double(count)
        outputWasSilent = sourceSquares == 0
        volume.apply(to: samples, channels: Int(outFormat.channelCount), sampleRate: outFormat.sampleRate, gain: masterGain)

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
