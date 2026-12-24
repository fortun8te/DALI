import CoreAudio
import Foundation

// Production CallRouter, AmpInput and VideoMode against a fake amp on this Mac and fake output devices.
@MainActor final class DALIStore {
    enum Phase { case idle, starting, streaming; var isOn: Bool { self != .idle } }
    enum RoomMode { case mirror, player }
    var phase = Phase.streaming, mode = RoomMode.mirror, roomDelaySec = 0.95, log: [String] = []
    let videoMode: VideoModeState
    init(_ v: VideoModeState) { videoMode = v }
    var isVideoMode: Bool { videoMode.isActive }
    func dlog(_ s: String) { log.append(s) }
    func enterVideoMode() -> Bool { videoMode.enter { stopStream() } }
    func exitVideoMode() { videoMode.exit() }
    func stopStream() { phase = .idle; log.append("STOP") }
    func awaitNetwork() async {}
    func startStream(reason: String) { phase = .streaming; log.append("START") }
}
@MainActor final class Devices {
    let mac = WiredOutputDevice(id: 1, name: "Mac", uid: "BuiltInSpeakerDevice"), amp = WiredOutputDevice(id: 2, name: "POWERNODE", uid: "amp"), pods = WiredOutputDevice(id: 3, name: "AirPods", uid: "pods")
    var plugged = true, current = "BuiltInSpeakerDevice"
    var all: [WiredOutputDevice] { plugged ? [mac, amp, pods] : [mac, pods] }
    var hw: VideoModeState.Hardware { .init(firstMatching: { self.plugged ? self.amp : nil }, defaultOutput: { self.all.first { $0.uid == self.current } },
        device: { u in self.all.first { $0.uid == u } }, setDefaultOutput: { id in self.current = self.all.first { $0.id == id }!.uid; return noErr }) }
}
final class Box: @unchecked Sendable { var live: String? }

@main struct Main {
    @MainActor static func main() async {
        let name = CommandLine.arguments[1], control = CommandLine.arguments[2]
        func ask(_ p: String) async -> String { String(decoding: (try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(control)/\(p)")!).0) ?? Data(), as: UTF8.self) }
        var n = 0
        func expect(_ ok: Bool, _ what: String) { n += 1; print(ok ? "ok   \(what)" : "FAIL \(what)"); if !ok { exit(1) } }
        func world() -> (CallRouter, DALIStore, Devices, Box) {
            let d = Devices(), defaults = UserDefaults(suiteName: "dali-call-router-test")!; defaults.removePersistentDomain(forName: "dali-call-router-test")
            let store = DALIStore(VideoModeState(defaults: defaults, hardware: d.hw, observeDevices: false)), r = CallRouter(), b = Box()
            r.defaults = defaults; r.hardware = d.hw; r.ampName = name; r.personalOutput = { d.current == "pods" }
            r.scan = { _ in .init(live: b.live) }
            return (r, store, d, b)
        }
        func run(_ r: CallRouter, _ s: DALIStore, _ seconds: Double) async { let end = Date().addingTimeInterval(seconds); while Date() < end { s.videoMode.refresh(); await r.tick(s); try? await Task.sleep(for: .milliseconds(250)) } }

        do { // a whole call over the cable; the amp ignores the first two requests, like while AirPlay lets go
            _ = await ask("reset?stubborn=2&volume=30"); let (r, s, d, b) = world()
            await run(r, s, 0.6); expect(s.phase == .streaming, "no call: the room keeps playing")
            b.live = "com.hnc.discord"; let t = Date(); while !(s.log.contains { $0.contains("over the cable") }), Date().timeIntervalSince(t) < 9 { await run(r, s, 0.2) }
            expect(d.current == "amp" && s.phase == .idle, "call: Mac plays to the amp, room stream off")
            expect(await ask("state").contains("Capture 30"), "amp is on USB at the room's level (the fake has no volume knob)")
            print(String(format: "     switched %.1f s after the call began", Date().timeIntervalSince(t)))
            b.live = nil; await run(r, s, 16)
            expect(d.current == "BuiltInSpeakerDevice" && s.phase == .streaming, "call over: usual output and room back")
            expect(await ask("state").contains(" 30"), "amp volume as before")
        }
        do { // amp refuses: never leave him in silence
            _ = await ask("reset?stubborn=99&volume=30"); let (r, s, d, b) = world(); b.live = "us.zoom.xos"
            await run(r, s, 12)
            expect(d.current == "BuiltInSpeakerDevice" && s.phase == .streaming && s.log.filter { $0 == "STOP" }.count == 1, "amp refuses: room is back, tried once")
        }
        do { // amp not on the network
            let (r, s, d, b) = world(); r.ampName = "nobody"; b.live = "us.zoom.xos"; await run(r, s, 6)
            expect(d.current == "BuiltInSpeakerDevice" && !s.log.contains("STOP"), "amp unreachable: the room never stopped")
        }
        func wire(_ r: CallRouter, _ s: DALIStore) async { for _ in 0..<40 where !(s.log.contains { $0.contains("over the cable") }) { await run(r, s, 0.2) } }
        do { // cable pulled in the middle of a call
            _ = await ask("reset?stubborn=0&volume=30"); let (r, s, d, b) = world(); b.live = "us.zoom.xos"; await wire(r, s)
            _ = await ask("Volume?level=50"); d.plugged = false; d.current = "BuiltInSpeakerDevice"; await run(r, s, 1.5)
            expect(s.phase == .streaming, "cable out: room back"); expect(await ask("state").hasSuffix(" 30"), "cable out: amp volume back")
            expect(!r.defaults.bool(forKey: CallRouter.ownsWireKey), "cable out: nothing left behind")
        }
        do { // AirPods in the middle of a wired call
            _ = await ask("reset?stubborn=0&volume=30"); let (r, s, d, b) = world(); b.live = "us.zoom.xos"; await wire(r, s)
            _ = await ask("Volume?level=50"); d.current = "pods"; await run(r, s, 1.5)
            expect(s.phase == .idle && d.current == "pods", "AirPods during a wired call: he keeps them"); expect(await ask("state").hasSuffix(" 30"), "and the amp volume is back")
            b.live = nil; await run(r, s, 16); expect(s.phase == .streaming, "room back afterwards")
        }
        do { // play pressed while the amp is still being asked
            _ = await ask("reset?stubborn=6&volume=30"); let (r, s, d, b) = world(); b.live = "us.zoom.xos"
            while s.phase != .idle { await run(r, s, 0.2) }; s.startStream(reason: "user"); await run(r, s, 7)
            expect(s.phase == .streaming && d.current == "BuiltInSpeakerDevice", "play pressed during the switch: the room wins"); expect(await ask("state") == "AirPlay 30", "and the amp is left alone")
        }
        do { // player mode chosen during the call
            _ = await ask("reset?stubborn=0&volume=30"); let (r, s, d, b) = world(); b.live = "us.zoom.xos"; await wire(r, s)
            s.mode = .player; b.live = nil; await run(r, s, 16)
            expect(d.current == "BuiltInSpeakerDevice" && s.phase == .idle, "player mode: output back, no stream started")
        }
        do { // AirPods
            let (r, s, d, b) = world(); d.current = "pods"; b.live = "us.zoom.xos"; await run(r, s, 1.6)
            expect(s.phase == .idle && d.current == "pods", "AirPods: room pauses, output untouched")
            b.live = nil; await run(r, s, 16); expect(s.phase == .streaming, "AirPods: room back")
        }
        do { // no cable, no headphones
            let (r, s, d, b) = world(); d.plugged = false; b.live = "us.zoom.xos"; await run(r, s, 2)
            expect(s.phase == .streaming && !s.log.contains("STOP"), "nothing direct: as before")
        }
        do { // macOS picks the amp when the cable goes in
            let (r, s, d, _) = world(); d.plugged = false; r.keepUsualOutput(s); d.plugged = true; d.current = "amp"; r.keepUsualOutput(s)
            expect(d.current == "BuiltInSpeakerDevice", "cable in while the room plays: usual output stays")
            s.phase = .idle; d.current = "amp"; r.keepUsualOutput(s); expect(d.current == "amp", "room off: his pick is left alone")
        }
        print("\(n) checks passed")
    }
}
