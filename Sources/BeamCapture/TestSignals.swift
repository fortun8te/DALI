import Accelerate
import Foundation

// MARK: - SpeakerTestSignal

struct SpeakerTestSignal {
    enum Output: Equatable, Sendable { case silence, left, right, circle }
    static let circleSeconds = 5.0, level = 0.1, rampFrames = 220.0

    private var seed: UInt32 = 0x7F4A7C15
    private var low = 0.0, mid = 0.0, circleFrame = 0.0, quadratureDelay = 0.0, circleGain = 0.0
    private var gain = (left: 0.0, right: 0.0)
    private var inPhase = HilbertPath([0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737])
    private var quadrature = HilbertPath([0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278])

    private struct HilbertPath {
        var stages: [(a: Double, x1: Double, x2: Double, y1: Double, y2: Double)]
        init(_ c: [Double]) { stages = c.map { ($0 * $0, 0, 0, 0, 0) } }
        mutating func process(_ input: Double) -> Double {
            var x = input
            for i in stages.indices {
                let y = stages[i].a * (x + stages[i].y2) - stages[i].x2
                stages[i].x2 = stages[i].x1; stages[i].x1 = x; stages[i].y2 = stages[i].y1; stages[i].y1 = y; x = y
            }
            return x
        }
    }

    private mutating func circleSample(_ noise: Double) -> (left: Double, right: Double) {
        let angle = 2 * Double.pi * circleFrame / (Self.circleSeconds * 44_100)
        circleFrame = (circleFrame + 1).truncatingRemainder(dividingBy: Self.circleSeconds * 44_100)
        let i = inPhase.process(noise), q = quadratureDelay
        quadratureDelay = quadrature.process(noise)
        let balance = (sin(angle) + 1) * Double.pi / 4, phase = (1 - cos(angle)) * Double.pi / 2, root2 = 2.0.squareRoot()
        return (cos(balance) * i * root2, sin(balance) * (cos(phase) * i + sin(phase) * q) * root2)
    }

    mutating func write(_ output: Output, into data: inout Data) {
        let wanted = (left: output == .left ? 1.0 : 0.0, right: output == .right ? 1.0 : 0.0), step = 1.0 / Self.rampFrames
        data.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            var frame = 0
            while frame + 1 < samples.count {
                seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                let white = Double(seed) / Double(UInt32.max) * 2 - 1
                low += 0.03 * (white - low); mid += 0.25 * (white - mid)
                let noise = (2.4 * low + 0.9 * mid + 0.22 * white) * Self.level / 0.32
                circleGain += max(-step, min(step, (output == .circle ? 1.0 : 0.0) - circleGain))
                gain.left += max(-step, min(step, wanted.left - gain.left))
                gain.right += max(-step, min(step, wanted.right - gain.right))
                var l = noise * gain.left, r = noise * gain.right
                if output == .circle || circleGain > 0 {
                    let p = circleSample(noise)
                    l += p.left * circleGain; r += p.right * circleGain
                }
                samples[frame] = Int16(max(-32768, min(32767, (l * 32768).rounded())))
                samples[frame + 1] = Int16(max(-32768, min(32767, (r * 32768).rounded())))
                frame += 2
            }
        }
    }
}

// MARK: - SyncProbe

public enum SyncProbe {
    public static let leadSec = 0.4, chirpSec = 0.06, lowHz = 500.0, highHz = 7_000.0, amplitude = 0.3, pipeRate = 44_100.0
    public static let burstOffsets: [Double] = [0, 0.37, 0.95, 1.71]
    public static var patternSec: Double { leadSec + (burstOffsets.last ?? 0) + chirpSec }

    public static func chirp(_ t: Double) -> Double {
        guard t >= 0, t < chirpSec else { return 0 }
        let phase = 2 * Double.pi * (lowHz * t + 0.5 * ((highHz - lowHz) / chirpSec) * t * t)
        return sin(phase) * (0.5 - 0.5 * cos(2 * Double.pi * t / chirpSec))
    }

    public static func value(at t: Double) -> Double {
        let local = t - leadSec
        for offset in burstOffsets where local >= offset && local < offset + chirpSec { return chirp(local - offset) * amplitude }
        return 0
    }

    public struct Writer: Sendable {
        public private(set) var frame = 0
        public init() {}
        public var finished: Bool { Double(frame) / SyncProbe.pipeRate >= SyncProbe.patternSec }

        public mutating func write(into data: inout Data) {
            var next = frame
            data.withUnsafeMutableBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                var i = 0
                while i + 1 < samples.count {
                    let s = Int16(max(-32768, min(32767, (SyncProbe.value(at: Double(next) / SyncProbe.pipeRate) * 32768).rounded())))
                    samples[i] = s; samples[i + 1] = s; i += 2; next += 1
                }
            }
            frame = next
        }
    }

    public struct Result: Equatable, Sendable {
        public let delaySec: Double, heard: Int, spreadMs: Double, uniqueness: Double
    }

    public static func measure(recording: [Float], sampleRate: Double, recordingStart: Double,
                               emittedAt: Double, search: ClosedRange<Double>) -> Result? {
        guard sampleRate > 8_000, search.lowerBound >= 0 else { return nil }
        let templateCount = Int((chirpSec * sampleRate).rounded())
        guard templateCount > 16, recording.count > templateCount * 4 else { return nil }
        let template = (0..<templateCount).map { Float(chirp(Double($0) / sampleRate)) }
        let outCount = recording.count - templateCount + 1
        var matched = [Float](repeating: 0, count: outCount), magnitude = [Float](repeating: 0, count: outCount)
        recording.withUnsafeBufferPointer { x in
            template.withUnsafeBufferPointer { f in
                matched.withUnsafeMutableBufferPointer { c in
                    vDSP_conv(x.baseAddress!, 1, f.baseAddress!, 1, c.baseAddress!, 1, vDSP_Length(outCount), vDSP_Length(templateCount))
                }
            }
        }
        vDSP_vabs(matched, 1, &magnitude, 1, vDSP_Length(outCount))

        let half = max(1, Int(0.0005 * sampleRate))
        var envelope = [Float](repeating: 0, count: outCount)
        if outCount > 2 * half {
            magnitude.withUnsafeBufferPointer { m in
                envelope.withUnsafeMutableBufferPointer { e in
                    vDSP_vswmax(m.baseAddress!, 1, e.baseAddress! + half, 1, vDSP_Length(outCount - 2 * half), vDSP_Length(2 * half + 1))
                }
            }
        }

        let sortedMag = stride(from: 0, to: outCount, by: max(1, outCount / 4096)).map { magnitude[$0] }.sorted()
        let floor = max(sortedMag[sortedMag.count / 2], 1e-9)
        func index(_ burst: Int, delay: Double) -> Int {
            Int(((emittedAt + leadSec + burstOffsets[burst] + delay - recordingStart) * sampleRate).rounded())
        }
        let first = Int((search.lowerBound * sampleRate).rounded()), last = Int((search.upperBound * sampleRate).rounded())
        guard last > first else { return nil }

        var scores = [Float](repeating: 0, count: last - first + 1), best = 0
        for s in 0...(last - first) {
            let delay = Double(first + s) / sampleRate
            var score: Float = 0
            for b in burstOffsets.indices { let n = index(b, delay: delay); if n >= 0, n < outCount { score += envelope[n] } }
            scores[s] = score; if score > scores[best] { best = s }
        }
        guard scores[best] > 0 else { return nil }

        let exclusion = Int(0.03 * sampleRate)
        let runnerUp = scores.indices.reduce(Float(0)) { abs($1 - best) > exclusion ? max($0, scores[$1]) : $0 }
        let uniqueness = Double(scores[best] / max(runnerUp, 1e-9))
        let coarse = Double(first + best) / sampleRate, reach = Int(0.002 * sampleRate)
        var estimates: [Double] = []
        for b in burstOffsets.indices {
            let centre = index(b, delay: coarse), lo = max(0, centre - reach), hi = min(outCount - 1, centre + reach)
            guard lo <= hi else { continue }
            var peak = lo
            for n in lo...hi where magnitude[n] > magnitude[peak] { peak = n }
            guard magnitude[peak] / floor >= 8 else { continue }
            estimates.append(recordingStart + Double(peak) / sampleRate - (emittedAt + leadSec + burstOffsets[b]))
        }
        guard estimates.count >= 3 else { return nil }
        estimates.sort()
        let spreadMs = (estimates.last! - estimates.first!) * 1_000
        let median = estimates.count.isMultiple(of: 2)
            ? (estimates[estimates.count / 2 - 1] + estimates[estimates.count / 2]) / 2 : estimates[estimates.count / 2]
        guard spreadMs <= 4, uniqueness >= 1.4 else { return nil }
        return Result(delaySec: median, heard: estimates.count, spreadMs: spreadMs, uniqueness: uniqueness)
    }
}
