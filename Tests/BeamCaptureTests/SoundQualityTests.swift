import AVFoundation
import XCTest
@testable import BeamCapture

/// What the listener would hear as harshness or movement that is not in the song.
final class SoundQualityTests: XCTestCase {
    private func buffer(rate: Double, frames: Int, _ sample: (Int) -> (Float, Float)) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        pcm.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { let s = sample(i); pcm.floatChannelData![0][i] = s.0; pcm.floatChannelData![1][i] = s.1 }
        return pcm
    }

    private func run(rate: Double, seconds: Double, _ sample: (Int) -> (Float, Float)) throws -> [Int16] {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
        let converter = try XCTUnwrap(FormatConverter(from: format))
        var out = [Int16]()
        let block = 512
        for b in 0..<Int(seconds * rate) / block {
            guard let data = converter.convert(buffer(rate: rate, frames: block) { sample(b * block + $0) }) else { continue }
            data.withUnsafeBytes { out.append(contentsOf: $0.bindMemory(to: Int16.self)) }
        }
        return out
    }

    /// Distortion and noise left after removing the tone, in dB under the tone.
    private func residual(_ pcm: [Int16], hz: Double) -> Double {
        let left = stride(from: 0, to: pcm.count, by: 2).map { Double(pcm[$0]) }
        let x = Array(left[8820..<(left.count - 4410)]), w = 2 * Double.pi * hz / 44_100
        var cc = 0.0, ss = 0.0, cs = 0.0, xc = 0.0, xs = 0.0
        for (i, v) in x.enumerated() { let c = cos(w * Double(i)), s = sin(w * Double(i)); cc += c * c; ss += s * s; cs += c * s; xc += v * c; xs += v * s }
        let det = cc * ss - cs * cs, a = (xc * ss - xs * cs) / det, b = (xs * cc - xc * cs) / det
        var err = 0.0, tone = 0.0
        for (i, v) in x.enumerated() { let f = a * cos(w * Double(i)) + b * sin(w * Double(i)); err += (v - f) * (v - f); tone += f * f }
        return 10 * log10(err / tone)
    }

    func testAnOrdinaryToneArrivesCleanFromBothCommonRates() throws {
        for rate in [44_100.0, 48_000.0] {
            let pcm = try run(rate: rate, seconds: 2) { let v = Float(0.7 * sin(2 * Double.pi * 997 * Double($0) / rate)); return (v, v) }
            XCTAssertLessThan(residual(pcm, hz: 997), -88, "\(rate)")
        }
    }

    func testMusicOverFullScaleIsTurnedDownNotClipped() throws {
        // Two apps at once, or a loud master resampled by macOS: 2 dB over full scale.
        let rate = 48_000.0
        let pcm = try run(rate: rate, seconds: 2) { let v = Float(1.26 * sin(2 * Double.pi * 997 * Double($0) / rate)); return (v, v) }
        let level = residual(pcm, hz: 997)
        print("over full scale: distortion \(level) dB")
        XCTAssertLessThan(level, -45)
        XCTAssertLessThanOrEqual(pcm.map { abs(Int($0)) }.max()!, 32_767)
    }

    func testAPannedIntroStaysOnItsSideAndStereoReturnsWithoutAClick() throws {
        // A guitar alone on the left for a second and a half, then the band comes in on both sides.
        let rate = 44_100.0, entry = Int(1.5 * rate)
        let pcm = try run(rate: rate, seconds: 3) { i in
            let guitar = Float(0.4 * sin(2 * Double.pi * 220 * Double(i) / rate))
            return (guitar, i < entry ? 0 : Float(0.3 * sin(2 * Double.pi * 330 * Double(i - entry) / rate)))
        }
        let right = stride(from: 1, to: pcm.count, by: 2).map { Int(pcm[$0]) }
        XCTAssertLessThanOrEqual(right[8820..<(entry - 2000)].map(abs).max()!, 2, "The other side stays empty")
        let step = zip(right.dropFirst(), right).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(step, 700, "The band enters without a click")
    }

    func testAOneSidedRecordingFillsBothSidesAndLetsGoSmoothly() throws {
        let rate = 44_100.0, stereo = Int(4 * rate)
        let pcm = try run(rate: rate, seconds: 5) { i in
            let voice = Float(0.4 * sin(2 * Double.pi * 220 * Double(i) / rate))
            return (voice, i < stereo ? 0 : Float(0.02 * sin(2 * Double.pi * 330 * Double(i - stereo) / rate)))
        }
        let right = stride(from: 1, to: pcm.count, by: 2).map { Int(pcm[$0]) }
        XCTAssertGreaterThan(right[Int(3 * rate)..<Int(3.5 * rate)].map(abs).max()!, 12_000, "A one-ear recording plays from both sides")
        let step = zip(right.dropFirst(), right).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(step, 700, "Handing back to stereo does not click")
    }
}
