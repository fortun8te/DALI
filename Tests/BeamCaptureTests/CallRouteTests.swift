import CoreAudio
import XCTest
@testable import BeamCapture

final class CallRouteTests: XCTestCase {
    private func p(_ id: String?, _ input: Bool, _ output: Bool, pid: pid_t = 5) -> CallAudio.Process {
        .init(object: 1, pid: pid, bundleID: id, isRunningInput: input, isRunningOutput: output)
    }

    func testOnlyListeningAndPlayingTogetherIsACall() {
        XCTAssertNil(CallAudio.liveCall(in: [p("com.google.Chrome.helper", false, true)], ownPID: 1), "music")
        XCTAssertNil(CallAudio.liveCall(in: [p("com.google.Chrome.helper", true, false)], ownPID: 1), "recording")
        XCTAssertEqual(CallAudio.liveCall(in: [p("com.google.Chrome.helper", true, true)], ownPID: 1), "com.google.chrome")
        XCTAssertEqual(CallAudio.liveCall(in: [p("com.hnc.Discord.helper.Renderer", true, false), p("com.hnc.Discord.helper", false, true)], ownPID: 1), "com.hnc.discord")
        XCTAssertEqual(CallAudio.liveCall(in: [p("com.apple.WebKit.GPU", true, true)], ownPID: 1), "com.apple.webkit.gpu")
        XCTAssertEqual(CallAudio.liveCall(in: [p("com.apple.avconferenced", true, true)], ownPID: 1), "com.apple.avconferenced")
    }

    func testDictationToolsAndTheSystemAreNotCalls() {
        for id in ["com.fortun8te.flow", "com.fortun8te.cleanmic", "com.fortun8te.pure", "com.apple.corespeechd", "com.apple.VoiceMemos",
                   "com.openai.codex.system-audio-spectrum", "", nil] as [String?] {
            XCTAssertNil(CallAudio.liveCall(in: [p(id, true, true)], ownPID: 1), String(describing: id))
        }
        XCTAssertNil(CallAudio.liveCall(in: [p("us.zoom.xos", true, true, pid: 9)], ownPID: 9), "never itself")
        XCTAssertNil(CallAudio.liveCall(in: [p("com.fortun8te.flow", true, false), p("com.spotify.client", false, true)], ownPID: 1), "dictating over music")
    }

    func testPresenceWaitsAndSurvivesMute() {
        var c = CallPresence()
        c.update(live: "us.zoom.xos", now: 0); XCTAssertFalse(c.inCall)
        c.update(live: "us.zoom.xos", now: 1); XCTAssertTrue(c.inCall)
        for t in 2...200 { c.update(live: nil, appStillPlays: { _ in true }, now: Double(t)) }
        XCTAssertTrue(c.inCall, "muted in a call app that still plays")
        c.update(live: nil, now: 210); XCTAssertTrue(c.inCall)
        c.update(live: nil, now: 216); XCTAssertFalse(c.inCall)
        var m = CallPresence()
        m.update(live: "us.zoom.xos", now: 0); m.update(live: "us.zoom.xos", now: 1)
        for t in 2...1900 { m.update(live: nil, appStillPlays: { _ in true }, now: Double(t)) }
        XCTAssertFalse(m.inCall, "a call app that only plays a video afterwards")
        var b = CallPresence()
        b.update(live: "com.google.chrome", now: 0); b.update(live: "com.google.chrome", now: 2); XCTAssertFalse(b.inCall)
        b.update(live: nil, now: 3); b.update(live: "com.google.chrome", now: 4); XCTAssertFalse(b.inCall, "a blip starts over")
        b.update(live: "com.google.chrome", now: 7); XCTAssertTrue(b.inCall)
        b.update(live: nil, appStillPlays: { _ in true }, now: 23); XCTAssertFalse(b.inCall, "a browser playing music is not a call")
    }

    func testWholeCallOverTheCable() {
        var r = CallRoute()
        XCTAssertEqual(r.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired), [.enterWired])
        XCTAssertEqual(r.step(inCall: true, roomOn: false, wiredActive: true, choice: .wired), [])
        XCTAssertEqual(r.step(inCall: false, roomOn: false, wiredActive: true, choice: .wired), [.leaveWired, .startRoom])
        XCTAssertEqual(r, CallRoute())
    }

    func testRoomThatWasOffStaysOff() {
        var r = CallRoute()
        XCTAssertEqual(r.step(inCall: true, roomOn: false, wiredActive: false, choice: .wired), [.enterWired])
        XCTAssertEqual(r.step(inCall: false, roomOn: false, wiredActive: true, choice: .wired), [.leaveWired])
    }

    func testHeadphones() {
        var r = CallRoute()
        XCTAssertEqual(r.step(inCall: true, roomOn: true, wiredActive: false, choice: .personal), [.pauseRoom])
        XCTAssertEqual(r.step(inCall: true, roomOn: false, wiredActive: false, choice: .personal), [])
        XCTAssertEqual(r.step(inCall: true, roomOn: false, wiredActive: false, choice: .room), [.startRoom], "AirPods died")
        XCTAssertEqual(r.step(inCall: true, roomOn: true, wiredActive: false, choice: .personal), [.pauseRoom], "and came back")
        XCTAssertEqual(r.step(inCall: false, roomOn: false, wiredActive: false, choice: .personal), [.startRoom])
    }

    func testNoDirectOutputChangesNothing() {
        var r = CallRoute()
        XCTAssertEqual(r.step(inCall: true, roomOn: true, wiredActive: false, choice: .room), [])
        XCTAssertEqual(r.step(inCall: false, roomOn: true, wiredActive: false, choice: .room), [])
        XCTAssertEqual(r, CallRoute())
    }

    func testFailureCableOutAndPlayPressedFallBackToTheRoomOnce() {
        var a = CallRoute()
        _ = a.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired)
        XCTAssertEqual(a.wiredFailed(roomOn: false, wiredActive: true), [.leaveWired, .startRoom])
        XCTAssertEqual(a.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired), [], "no second try in the same call")
        _ = a.step(inCall: false, roomOn: true, wiredActive: false, choice: .wired)
        XCTAssertEqual(a.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired), [.enterWired], "next call tries again")

        var early = CallRoute()                                             // the amp never answered, nothing had moved yet
        _ = early.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired)
        XCTAssertEqual(early.wiredFailed(roomOn: true, wiredActive: false), [])

        var b = CallRoute()
        _ = b.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired)
        XCTAssertEqual(b.step(inCall: true, roomOn: false, wiredActive: false, choice: .room), [.startRoom], "cable pulled")
        XCTAssertEqual(b.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired), [])

        var c = CallRoute()
        _ = c.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired)
        XCTAssertEqual(c.step(inCall: true, roomOn: true, wiredActive: true, choice: .wired), [.leaveWired], "he pressed play")
        XCTAssertEqual(c.step(inCall: true, roomOn: true, wiredActive: false, choice: .wired), [])
    }

    func testWhichOutputsCountAsHisOwn() {
        XCTAssertTrue(CallAudio.isPersonalOutput(transport: kAudioDeviceTransportTypeBluetooth, dataSource: 0))
        XCTAssertTrue(CallAudio.isPersonalOutput(transport: kAudioDeviceTransportTypeUSB, dataSource: 0))
        XCTAssertTrue(CallAudio.isPersonalOutput(transport: kAudioDeviceTransportTypeBuiltIn, dataSource: 0x6864_706E))
        XCTAssertFalse(CallAudio.isPersonalOutput(transport: kAudioDeviceTransportTypeBuiltIn, dataSource: 0x6973_706B), "MacBook speakers")
        XCTAssertFalse(CallAudio.isPersonalOutput(transport: kAudioDeviceTransportTypeVirtual, dataSource: 0))
        XCTAssertFalse(CallAudio.isPersonalOutput(transport: kAudioDeviceTransportTypeAggregate, dataSource: 0))
    }
}
