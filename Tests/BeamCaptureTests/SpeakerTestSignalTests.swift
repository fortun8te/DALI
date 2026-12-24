import XCTest
@testable import BeamCapture

final class SpeakerTestSignalTests: XCTestCase {
    private func run(_ output: SpeakerTestSignal.Output, frames: Int = 44_100,
                     signal: inout SpeakerTestSignal) -> [Int16] {
        var data = Data(repeating: 0x7F, count: frames * 4)
        let before = data.count
        signal.write(output, into: &data)
        XCTAssertEqual(data.count, before, "the pipe's pacing depends on the length staying the same")
        return data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    private func rms(_ samples: [Int16], channel: Int) -> Double {
        let values = stride(from: channel, to: samples.count, by: 2).map { Double(samples[$0]) / 32768 }
        return (values.map { $0 * $0 }.reduce(0, +) / Double(values.count)).squareRoot()
    }

    func testLeftPlaysOnlyLeftAndRightOnlyRight() {
        var signal = SpeakerTestSignal()
        let left = run(.left, signal: &signal)
        XCTAssertEqual(rms(left, channel: 1), 0, "not a single sample may leak into the other channel")
        XCTAssertGreaterThan(rms(left, channel: 0), 0.03)
        XCTAssertLessThan(rms(left, channel: 0), 0.3)
        _ = run(.silence, frames: 1_000, signal: &signal)
        let right = run(.right, signal: &signal)
        XCTAssertEqual(rms(right, channel: 0), 0)
        XCTAssertGreaterThan(rms(right, channel: 1), 0.03)
    }

    func testItStartsAndStopsWithoutAClick() {
        var signal = SpeakerTestSignal()
        let start = run(.left, frames: 40, signal: &signal)
        XCTAssertLessThan(abs(Int(start[0])), 200, "the first sample starts from nothing")
        _ = run(.left, frames: 4_000, signal: &signal)
        let stop = run(.silence, frames: 1_000, signal: &signal)
        XCTAssertEqual(stop[stop.count - 2], 0, "a ramp ends in true silence")
    }

    func testBothPlaysTheSameSoundInBothChannels() {
        var signal = SpeakerTestSignal()
        let both = run(.both, signal: &signal)
        XCTAssertGreaterThan(rms(both, channel: 0), 0.03)
        XCTAssertTrue(stride(from: 0, to: both.count, by: 2).allSatisfy { both[$0] == both[$0 + 1] })
    }

    func testTheSideFaderOnlyTurnsTheOtherSideDown() {
        let music = (0..<8_820).map { Int16(truncatingIfNeeded: ($0 * 7_919) % 60_000 - 30_000) }
        func fade(_ position: Double, _ fader: inout StereoFader) -> [Int16] {
            var data = music.withUnsafeBytes { Data($0) }
            fader.apply(position, to: &data)
            return data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        }
        var fader = StereoFader()
        XCTAssertEqual(fade(0, &fader), music, "the middle is the recording, bit for bit")
        let moving = fade(-1, &fader)
        XCTAssertLessThan(abs(Int(moving[1]) - Int(music[1])), 32, "it moves, it does not jump")
        let left = fade(-1, &fader)
        for i in stride(from: 0, to: music.count, by: 2) { XCTAssertEqual(left[i], music[i]); XCTAssertEqual(left[i + 1], 0) }
        _ = fade(1, &fader)
        let right = fade(1, &fader)
        for i in stride(from: 0, to: music.count, by: 2) { XCTAssertEqual(right[i], 0); XCTAssertEqual(right[i + 1], music[i + 1]) }
        _ = fade(0, &fader)
        XCTAssertEqual(fade(.nan, &fader), music, "and it comes all the way back")
        XCTAssertEqual(StereoFader.levels(0.5).first, 0.5)
        XCTAssertEqual(StereoFader.levels(0.5).second, 1)
    }

    func testSilenceReplacesTheCapturedAudio() {
        var signal = SpeakerTestSignal()
        XCTAssertTrue(run(.silence, frames: 500, signal: &signal).allSatisfy { $0 == 0 })
    }
}
