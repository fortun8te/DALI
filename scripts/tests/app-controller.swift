import Foundation
import AVFoundation
import AppKit
import Observation
import Synchronization

private final class RecoveryFixtureTap: CaptureTap, @unchecked Sendable {
    var clockAnchored = true
    var overrunCount = 0
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onInvalidated: ((String) -> Void)?
    func start(muteLocal: Bool, source: ProcessTap.Source) throws {}
    func stop() {}
    func emitSilence() { emit(0) }
    func emit(_ sample: Float) {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100,
                                   channels: 2, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441)!
        buffer.frameLength = 441
        for channel in 0..<2 { for frame in 0..<441 { buffer.floatChannelData![channel][frame] = sample } }
        onBuffer?(buffer)
    }
}

// Only the hardware boundary is a fixture. DALIStore, RoomVolumePolicy, and
// RoomVolumeCoordinator below are the same production sources built by the app.
private actor RecordedVolumes {
    struct Write: Equatable, Sendable {
        let id: String
        let value: Int
    }
    private var writes: [Write] = []
    private var heldReply: CheckedContinuation<RoomVolumeWriteResult, Never>?
    private var holdNext = false
    private var receivedAt: [ContinuousClock.Instant] = []

    func send(id: String, value: Int) async -> RoomVolumeWriteResult {
        writes.append(Write(id: id, value: value))
        receivedAt.append(ContinuousClock.now)
        if holdNext {
            holdNext = false
            return await withCheckedContinuation { heldReply = $0 }
        }
        return .applied
    }
    func snapshot() -> [Write] { writes }
    func times() -> [ContinuousClock.Instant] { receivedAt }
    func pauseNextReply() { holdNext = true }
    func releaseReply() {
        heldReply?.resume(returning: .applied)
        heldReply = nil
    }
}

@main
struct AppControllerRegression {
    @MainActor
    static func main() async throws {
        var checks = 0
        func expect(_ value: @autoclosure () -> Bool, _ reason: String) throws {
            checks += 1
            guard value() else {
                throw NSError(domain: "DALI.AppControllerRegression", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "FAIL: \(reason)"])
            }
        }
        func waitUntil(_ condition: @escaping () async -> Bool, _ reason: String) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !(await condition()), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let passed = await condition()
            try expect(passed, reason)
        }
        let suite = "DALI.AppControllerTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for version in ["v2", "v3", "v4", "v5", "v8", "v9", "v10", "volumeLimit20"] {
            defaults.set(true, forKey: "dali.migrated.\(version)")
        }
        defaults.set("Front fixture", forKey: "dali.frontName")
        defaults.set("Back fixture", forKey: "dali.backName")
        defaults.set(20.0, forKey: "dali.volumeLimit")
        defaults.set(80.0, forKey: "dali.vol.Front fixture")
        defaults.set(40.0, forKey: "dali.vol.Back fixture")
        defaults.set(1.0, forKey: "dali.gain.Front fixture")
        defaults.set(75.0, forKey: "dali.delayTrimMs")
        defaults.set("keep", forKey: "unrelated.preference")

        do {
            var answer: CheckedContinuation<[NowItem], Never>?
            var reads = 0
            let monitor = NowPlayingMonitor(queryPlayers: {
                reads += 1
                return await withCheckedContinuation { answer = $0 }
            })
            defer { monitor.setActive(false); answer?.resume(returning: []) }
            func track(_ name: String) -> [NowItem] {
                [NowItem(title: name, source: "Music", app: "Music", kind: .music, live: false, held: false)]
            }
            func reply(_ name: String) {
                let pending = answer; answer = nil
                pending?.resume(returning: track(name))
            }
            monitor.setActive(true)
            try await waitUntil({ answer != nil }, "initial track request")
            for _ in 0..<12 { monitor.playerDidChange() }
            reply("Old")
            try await waitUntil({ answer != nil || !monitor.apps.isEmpty }, "track query completed")
            try expect(monitor.apps.isEmpty && reads == 2, "a track change during lookup skips stale metadata and immediately refreshes once")
            reply("Current")
            try await waitUntil({ monitor.apps == track("Current") }, "second lookup supplies current metadata")
            monitor.playerDidChange()
            try await waitUntil({ answer != nil }, "track change interrupts polling delay")
            monitor.setActive(false)
            reply("Late")
            await Task.yield()
            try expect(monitor.apps.isEmpty, "a late lookup cannot restore a stopped session")
        }
        do {
            let requests = Mutex(0)
            let monitor = NowPlayingMonitor(queryPlayers: { [] }, fetchArtwork: { _ in
                let count = requests.withLock { n in n += 1; return n }
                if count == 1 { return nil } // One transient miss.
                let c = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                return c?.makeImage()
            })
            let keys = (0...12).map { URL(fileURLWithPath: "/fixture/cover-\($0)") }
            monitor.defersBackgroundWork = true
            monitor.requestArtwork(keys[0])
            await Task.yield()
            try expect(requests.withLock { $0 } == 0, "cover loading yields to audio")
            monitor.defersBackgroundWork = false
            for _ in 0..<4 { monitor.requestArtwork(keys[0]) }
            try await waitUntil({ monitor.artwork(keys[0]) != nil }, "retry a temporarily unavailable cover")
            try expect(requests.withLock { $0 } == 2, "one request and one retry serve all views")
            for url in keys.dropFirst().prefix(11) {
                monitor.requestArtwork(url)
                try await waitUntil({ monitor.artwork(url) != nil }, "cache cover")
            }
            monitor.requestArtwork(keys[0])
            monitor.requestArtwork(keys[12])
            try await waitUntil({ monitor.artwork(keys[12]) != nil }, "load thirteenth cover")
            try expect(monitor.art.count == 12 && monitor.artwork(keys[0]) != nil && monitor.artwork(keys[1]) == nil,
                       "evict the least recently used cover and retain the other eleven")
            monitor.browserReport(json: #"[{"t":"Song - YouTube","h":"youtube.com","k":1},{"t":"Song - YouTube","h":"youtube.com","k":1}]"#)
            try expect(monitor.items.count == 1 && monitor.items[0].title == "Song" && monitor.anyHeld,
                       "a held video appears once even with duplicate reports")
            monitor.browserReport(json: "[]")
            try expect(monitor.items.isEmpty && !monitor.anyHeld, "a stopped video releases the sync indicator")
        }

        // Exercise the production controller's restart budget with the real
        // CaptureController and fake hardware, including rebuild clock resets.
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dali-recovery-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let pipe = directory.appendingPathComponent("capture.pipe").path
            try expect(mkfifo(pipe, 0o600) == 0, "recovery fixture creates isolated FIFO")
            let reader = open(pipe, O_RDONLY | O_NONBLOCK)
            try expect(reader >= 0, "recovery fixture opens isolated FIFO")
            defer { close(reader) }
            let taps = Mutex<[RecoveryFixtureTap]>([])
            let sourceActivity = Mutex<Bool?>(nil)
            let capture = CaptureController(makeTap: {
                let tap = RecoveryFixtureTap(); taps.withLock { $0.append(tap) }; return tap
            }, observeWake: false, sourceActivity: { _ in sourceActivity.withLock { $0 } }, micInUse: { _ in false })
            let recoveryStore = DALIStore(defaults: defaults, backendEnabled: false, capture: capture)
            try await capture.startAsync(fifoPath: pipe)
            defer { capture.stop() }
            try expect(recoveryStore.claimCaptureRecoveryRestart(), "first capture outage can restart once")
            for _ in 0..<2 {
                try expect(!recoveryStore.acknowledgeCaptureRecovery(within: 1),
                           "seeded tap-start clocks cannot acknowledge recovery")
                try expect(!recoveryStore.claimCaptureRecoveryRestart(), "missing callbacks cannot restore restart budget")
                let rebuilt = await capture.rebuildAsync(fifoPath: pipe, muteLocal: true, source: .system,
                                                         expectedSession: capture.sessionID)
                try expect(rebuilt, "silent fixture tap rebuild succeeds")
            }
            taps.withLock { $0.first! }.emitSilence()
            try expect(!recoveryStore.acknowledgeCaptureRecovery(within: 2), "retired callback cannot restore budget")
            taps.withLock { $0.last! }.emitSilence()
            _ = capture.readMetrics()
            try expect(recoveryStore.acknowledgeCaptureRecovery(within: 2), "fresh silent PCM acknowledges recovery after metrics read")
            try expect(recoveryStore.claimCaptureRecoveryRestart(), "real recovery restores one restart for a later outage")
            try expect(!recoveryStore.claimCaptureRecoveryRestart(), "later outage still has only one restart")
            capture.stop()
            sourceActivity.withLock { $0 = false }
            try await capture.startAsync(fifoPath: pipe)
            try await Task.sleep(for: .milliseconds(600))
            try expect(capture.callbackExpectation.sourceIsInactive &&
                       capture.callbackExpectation.secondsMissingExpectedBuffer == 0,
                       "idle-source callback expectation cannot trigger room recovery")
            try expect(!recoveryStore.acknowledgeCaptureRecovery(within: 2) &&
                       !recoveryStore.claimCaptureRecoveryRestart(),
                       "idle keepalive neither proves recovery nor restores room restart budget")
            sourceActivity.withLock { $0 = nil }
            // A cut once confirmed by real silence must release when a
            // different source starts, without a browser resume request.
            recoveryStore.phase = .streaming
            recoveryStore.systemVolume = 0.5
            for _ in 0..<120 {
                taps.withLock { $0.last! }.emitSilence()
                try await Task.sleep(for: .milliseconds(10))
            }
            recoveryStore.setExtensionCut(true)
            recoveryStore.reviewCutCredibility()
            try expect(recoveryStore.roomVolumePlan.pcmGain == 0, "real silence confirms browser cut")
            try await Task.sleep(for: .milliseconds(450))
            taps.withLock { $0.last! }.emit(0.5)
            try await Task.sleep(for: .milliseconds(30))
            recoveryStore.reviewCutCredibility()
            try expect(recoveryStore.roomVolumePlan.pcmGain == 1, "new Mac sound releases an already believed cut")
            recoveryStore.setExtensionCut(false)
            recoveryStore.phase = .idle
        }

        // A ready snapshot must not rejoin a receiver still wearing its old
        // trouble badge while the second confirmation poll is pending.
        try expect(!DALIStore.shouldRejoinOutput(troubleReadings: 0, readyNow: true), "ready output cannot rejoin")
        try expect(!DALIStore.shouldRejoinOutput(troubleReadings: 1, readyNow: false), "one miss cannot rejoin")
        try expect(DALIStore.shouldRejoinOutput(troubleReadings: 2, readyNow: false), "two misses can rejoin")
        try expect(!DALIStore.shouldRejoinOutput(troubleReadings: 5, readyNow: true), "new ready reading beats old trouble")
        do {
            let room = DALIStore(defaults: defaults, backendEnabled: false)
            room.phase = .streaming
            let generation = room.streamGeneration
            func output(_ side: String, ready: Bool) -> Output {
                Output(id: side.lowercased(), name: "\(side) fixture", type: "AirPlay 2",
                       selected: true, connected: ready, streaming: ready, volume: 8)
            }
            let partial = [output("Front", ready: true), output("Back", ready: false)]
            let allDown = [output("Front", ready: false), output("Back", ready: false)]
            var outputs = partial, state = "play"
            func replay(_ change: () -> Void = {}) async -> Bool {
                await room.needsNetworkReplay(generation: generation, readOutputs: { outputs },
                                               readPlayer: { state }, settle: { change() })
            }
            room.sessionMembership.retain("Back fixture")
            defaults.set(false, forKey: "dali.on.Back fixture")
            var replayed = await replay()
            try expect(!replayed, "a disabled retained output cannot interrupt the front")
            defaults.removeObject(forKey: "dali.on.Back fixture")
            replayed = await replay()
            try expect(!replayed, "keep a healthy front playing and rejoin only the back")
            outputs = allDown
            replayed = await replay()
            try expect(replayed, "confirm a complete outage before replay")
            var playerReads = 0
            replayed = await room.needsNetworkReplay(generation: generation, readOutputs: { allDown }, readPlayer: {
                playerReads += 1
                if playerReads == 2 { room.applyDiscoveredSpeakers(partial) }
                return "play"
            }, settle: {})
            try expect(!replayed && room.readyOutputIDs.contains("front"), "a newer ready snapshot wins during the player query")
            replayed = await replay { outputs = partial }
            try expect(!replayed, "a speaker recovered while the network settled")
            state = "stop"
            replayed = await replay()
            try expect(replayed, "a stopped engine with current intent needs recovery")
            replayed = await replay { state = "play" }
            try expect(!replayed, "a player that already resumed must not restart")
            state = "stop"
            replayed = await replay { room.pathSatisfied = false }
            try expect(!replayed, "another path loss cancels recovery")
            room.pathSatisfied = true
            outputs = []
            replayed = await replay()
            try expect(!replayed, "no available speaker to replay to")
            outputs = allDown
            replayed = await room.needsNetworkReplay(generation: generation, readOutputs: { allDown },
                readPlayer: { throw CancellationError() }, settle: {})
            try expect(!replayed, "a failed read is not proof of a stopped player")
            replayed = await replay { room.streamGeneration += 1 }
            try expect(!replayed, "a stale probe must not touch the new session")
            room.phase = .idle
        }
        do {
            let ui = DALIStore(defaults: defaults, backendEnabled: false)
            ui.applyPreviewState()
            ui.phase = .starting
            try expect(ui.primaryVerb == "Cancel" && ui.toggleBlockReason(for: ui.front!) != nil,
                       "only cancellation is offered while connecting")
            ui.phase = .streaming
            ui.speakers[1].available = false
            ui.speakers[1].health = .trouble
            try expect(ui.statusText == "Back offline" && ui.isLit(ui.front) && !ui.isLit(ui.back),
                       "identify the unavailable pair while retaining its healthy peer")
            try expect(ui.toggleBlockReason(for: ui.front!) != nil && ui.toggleBlockReason(for: ui.back!) == nil,
                       "the last live pair is protected, the missing one may be deselected")
            ui.browserExtensionVersion = "1.2.11"
            try expect(!ui.videoInSync, "an idle browser connection cannot claim that video is in sync")
            ui.phase = .error("Unable to start")
            try expect(ui.primaryVerb == "Try again", "errors expose a retry action")
            let changed = Mutex(false)
            withObservationTracking {
                _ = ui.audioLevel; _ = ui.bassLevel; _ = ui.spectrum
            } onChange: { changed.withLock { $0 = true } }
            ui.audioLevel = 0.12; ui.bassLevel = 0.25; ui.spectrum = [0.7]
            try expect(!changed.withLock { $0 }, "meter samples do not redraw the view hierarchy between animation frames")
            for value in [0.0, 0.1, 23.74, 50.0, 74.4, 99.99, 100.0] {
                let center = DALISlider.position(value, width: 152, knob: 14) + 7
                let read = DALISlider.dragValue(at: center - 3, offset: 3, width: 152, knob: 14)
                try expect(abs((read ?? -1) - value) < 1e-8, "grabbing the knob off-centre cannot shift its value")
            }
            try expect(DALISlider.dragValue(at: -99, offset: 0, width: 152, knob: 14) == 0 &&
                       DALISlider.dragValue(at: 290, offset: 0, width: 152, knob: 14) == 100 &&
                       DALISlider.dragValue(at: .nan, offset: 0, width: 152, knob: 14) == nil &&
                       DALISlider.dragValue(at: 10, offset: 0, width: 0, knob: 14) == nil,
                       "sliders clamp at either edge and ignore invalid or collapsed geometry")
        }
        do {
            let wakeStore = DALIStore(defaults: defaults, backendEnabled: false)
            wakeStore.phase = .streaming
            wakeStore.handleSystemSleep()
            try expect(wakeStore.phase == .idle && wakeStore.hasPendingWake, "sleep remembers a stopped mirror session")
            wakeStore.handleSystemWake()
            wakeStore.stopStream()
            try expect(!wakeStore.hasPendingWake, "Stop synchronously cancels pending wake")
            try await Task.sleep(for: .milliseconds(1100))
            try expect(wakeStore.phase == .idle && !wakeStore.hasPendingWake, "cancelled wake cannot start the room later")
        }

        let transport = RecordedVolumes()
        let store = DALIStore(defaults: defaults, backendEnabled: false,
                              volumeWrite: { id, value in await transport.send(id: id, value: value) })
        try expect(store.phase == .idle, "isolated controller starts idle")
        try expect(store.surround, "Surround is on by default")
        func roomSpeaker(_ kind: RoomSpeaker.Kind, _ health: RoomSpeaker.Health, enabled: Bool = true) -> RoomSpeaker {
            RoomSpeaker(id: "\(kind)", name: "\(kind)", type: "AirPlay 2", kind: kind, enabled: enabled, relVolume: 100, health: health)
        }
        func plainSong(_ room: [RoomSpeaker], surround: Bool = true, streaming: Bool = true, testing: Bool = false) -> Bool {
            DALIStore.surroundPlaysPlainSong(speakers: room, surround: surround, streaming: streaming, testSound: testing)
        }
        let bothPairs = [roomSpeaker(.front, .live), roomSpeaker(.back, .live)]
        try expect(!plainSong(bothPairs), "two live pairs run Surround")
        try expect(plainSong(bothPairs, surround: false), "the switch turns Surround off")
        try expect(plainSong(bothPairs, testing: true), "the corner test plays the plain signal")
        try expect(plainSong([roomSpeaker(.front, .live)]), "a front pair alone gets the whole song")
        try expect(plainSong([roomSpeaker(.back, .live)]), "a back pair alone gets the whole song")
        try expect(plainSong([roomSpeaker(.front, .live), roomSpeaker(.back, .off)]), "a pair that dropped out hands the whole song to the other")
        try expect(plainSong([roomSpeaker(.front, .live), roomSpeaker(.back, .live, enabled: false)]), "a deselected pair hands the whole song to the other")
        try expect(!plainSong([roomSpeaker(.front, .live), roomSpeaker(.back, .trouble)]), "a pair in trouble still plays, so Surround stays on")
        try expect(!plainSong([roomSpeaker(.front, .off)], streaming: false), "nothing changes while not streaming")
        store.surround = false
        try expect(defaults.object(forKey: "dali.surround") as? Bool == false, "turning Surround off is saved")
        let surroundReload = DALIStore(defaults: defaults, backendEnabled: false,
                                       volumeWrite: { id, value in await transport.send(id: id, value: value) })
        try expect(!surroundReload.surround, "a restarted app keeps Surround off")
        store.surround = true
        try expect(defaults.object(forKey: "dali.surround") as? Bool == true, "turning Surround back on is saved")
        // The mix follows placement: swapping front and back changes both speakers'
        // mix (they need a restart); a move that leaves the back where it was does not.
        let names = ["A", "B", "C"]
        try expect(DALIStore.placementChangesMix(names: names,
                                                 before: ("A", "B"), after: ("B", "A")),
                   "swapping front and back changes the mix")
        try expect(DALIStore.placementChangesMix(names: names,
                                                 before: ("A", "B"), after: ("A", "C")),
                   "moving the back to another speaker changes the mix")
        try expect(DALIStore.placementChangesMix(names: names,
                                                 before: ("A", "B"), after: ("A", "")),
                   "clearing the back changes the mix")
        try expect(!DALIStore.placementChangesMix(names: names,
                                                  before: ("A", "B"), after: ("C", "B")),
                   "changing only the front leaves every mix alone")
        try expect(store.frontName == "Front fixture" && store.backName == "Back fixture",
               "controller reads injected speaker preferences")
        try expect(defaults.double(forKey: "dali.vol.Front fixture") == 80 &&
               defaults.double(forKey: "dali.gain.Front fixture") == 1,
               "V2 initialization preserves saved receiver reference values")
        try expect(store.delayTrimMs == 75, "controller reads injected timing trim")
        store.speakers = [
            RoomSpeaker(id: "front", name: "Front fixture", type: "AirPlay 2", kind: .front,
                        enabled: true, relVolume: 80, health: .live),
            RoomSpeaker(id: "back", name: "Back fixture", type: "AirPlay 2", kind: .back,
                        enabled: true, relVolume: 40, health: .live),
        ]
        let readyOutputs = try JSONDecoder().decode([Output].self, from: Data(#"[{"id":"front","name":"Front fixture","type":"AirPlay 2","selected":true,"connected":true,"streaming":true,"volume":16},{"id":"back","name":"Back fixture","type":"AirPlay 2","selected":true,"connected":true,"streaming":true,"volume":8}]"#.utf8))
        // Use production discovery/readiness application. A manually live UI
        // speaker alone is not proof of the private receiver readiness cache.
        store.applyDiscoveredSpeakers(readyOutputs)
        store.phase = .streaming
        let initialIntentAt = ContinuousClock.now
        store.systemVolume = 0.5
        try await waitUntil({ await transport.snapshot().count == 2 }, "initial receiver references are applied")
        try await Task.sleep(for: .milliseconds(150))
        let hardware = store.roomVolumePlan.hardware
        // Half Mac volume under the 20% room limit: slider x 0.5 x 0.20, linear master.
        try expect(hardware["front"] == 8 && hardware["back"] == 4,
                   "half Mac master gives the linear receiver command under the 20% limit")
        // Independent expected values from V1 effectiveVolume, not the V2 policy.
        for (master, front, back, pcm) in [(0.01, 0, 0, 1.0), (0.0625, 1, 1, 1.0),
                                         (0.125, 2, 1, 1.0), (0.5, 8, 4, 1.0), (1.0, 16, 8, 1.0)] {
            store.systemVolume = master
            try expect(store.roomVolumePlan.hardware == ["front": front, "back": back],
                       "Mac master changes receiver commands as V1 did")
            try expect(abs(store.captureMasterGain - pcm) < 1e-12,
                       "shared low-volume attenuation reaches capture while normal levels stay unity")
            try await waitUntil({
                let writes = await transport.snapshot()
                return writes.last(where: { $0.id == "front" })?.value == front &&
                    writes.last(where: { $0.id == "back" })?.value == back
            }, "Mac volume reaches both receivers through the production coordinator")
        }
        try expect(store.captureMasterGain == 1, "full Mac volume has unity PCM gain")

        // The faders move the real receiver commands, only ever down, and leave no trace.
        store.systemVolume = 1
        let savedBefore = NSDictionary(dictionary: defaults.dictionaryRepresentation())
        func reaches(_ front: Int, _ back: Int, _ what: String) async throws {
            try expect(store.roomVolumePlan.hardware == ["front": front, "back": back], "\(what): plan \(store.roomVolumePlan.hardware)")
            try await waitUntil({
                let writes = await transport.snapshot()
                return writes.last(where: { $0.id == "front" })?.value == front && writes.last(where: { $0.id == "back" })?.value == back
            }, "\(what) reaches both receivers")
        }
        store.startFaderTest()
        try expect(store.isFaderTesting && store.isTestSoundPlaying && !store.surroundActive, "the faders start on the plain test sound")
        try await reaches(16, 8, "faders in the middle")
        store.setFader(RoomFader(sound: .noise, frontBack: -1)); try await reaches(16, 0, "all the way to the front")
        store.setFader(RoomFader(sound: .noise, frontBack: 1)); try await reaches(0, 8, "all the way to the back")
        store.setFader(RoomFader(sound: .noise, frontBack: 0.5)); try await reaches(8, 8, "halfway to the back")
        store.setFader(RoomFader(sound: .noise, frontBack: -0.99)); try await reaches(16, 1, "almost at the front")
        store.setFader(RoomFader(sound: .noise, leftRight: 1)); try await reaches(16, 8, "right leaves front and back alone")
        // One speaker at a time: the other pair is muted, and it stays that way while the
        // sound for the new side is still travelling.
        store.setFader(RoomFader(sound: .noise))
        for (corner, front, back) in [(DALIStore.SpeakerCorner.frontRight, 16, 0), (.backLeft, 0, 8), (.backRight, 0, 8), (.frontLeft, 16, 0)] {
            let before = store.roomVolumePlan.hardware
            store.playOnly(corner)
            try expect(store.soloCorner == corner, "\(corner.title) shows at once")
            try await Task.sleep(for: .seconds(store.roomDelaySec * 0.6))
            try expect(store.roomVolumePlan.hardware == before, "no wrong speaker on the way to \(corner.title)")
            try await waitUntil({ store.nextCorner == nil }, "\(corner.title) arrives")
            try expect(store.roomFader?.leftRight == corner.leftRight, "\(corner.title) is on its side")
            try await reaches(front, back, "only \(corner.title)")
        }
        store.playOnly(.backRight)
        store.setFader(RoomFader(sound: .noise))
        try await Task.sleep(for: .seconds(store.roomDelaySec + 0.2))
        try expect(store.roomFader == RoomFader(sound: .noise), "moving a fader calls off a speaker on its way")
        store.checkSync()
        try expect(store.isFaderTesting && store.speakerTestTask == nil && store.syncCheck == .idle, "no other test starts over the faders")
        store.setFader(RoomFader(sound: .music, frontBack: 1))
        try expect(store.surroundActive, "with music the faders play Surround as you set it")
        store.surround = false
        try expect(store.isFaderTesting && !store.surroundActive, "Surround can be switched while the faders are up")
        store.surround = true
        store.stopFaderTest()
        try expect(!store.isSpeakerTesting, "the faders let go at once with music")
        try await reaches(16, 8, "after the faders")
        store.startFaderTest(); store.setFader(RoomFader(sound: .noise, frontBack: 1)); store.stopFaderTest()
        try expect(store.isFaderTesting, "the test sound plays out before the front comes back")
        try await waitUntil({ !store.isSpeakerTesting }, "the faders let go after the test sound")
        try await reaches(16, 8, "after the test sound")
        try expect(savedBefore.isEqual(to: defaults.dictionaryRepresentation()), "the faders save nothing")

        // Round the room: the engine moves the sound, so the speakers hold one volume.
        store.toggleCircleTest()
        try expect(store.isCircleTesting && !store.isFaderTesting, "the circle is its own test")
        try await waitUntil({ store.circleHeardAt != nil }, "the circle starts")
        let circleFrom = await transport.snapshot().count
        try expect(store.isTestSoundPlaying && store.roomFader == RoomFader(sound: .noise), "every speaker is open for the circle")
        try await Task.sleep(for: .seconds(2))
        let circleTo = await transport.snapshot().count
        try expect(circleTo == circleFrom, "going round never touches the volume")
        store.cancelSpeakerTest()
        try await waitUntil({ !store.isSpeakerTesting }, "Stop ends the circle")
        try await reaches(16, 8, "after the circle")

        // From the faders, the circle hands back to them; Stop ends the whole test.
        store.startFaderTest(.music); store.toggleCircleTest()
        try expect(store.isCircleTesting && store.isTestSoundPlaying, "the circle takes over the faders with the test sound")
        store.toggleCircleTest()
        try await waitUntil({ store.isFaderTesting }, "the circle hands back to the faders")
        try expect(store.roomFader == RoomFader(sound: .music), "with the sound that was chosen, in the middle")
        store.toggleCircleTest(); store.stopFaderTest()
        try await waitUntil({ !store.isSpeakerTesting }, "Stop during the circle ends the test")
        try await reaches(16, 8, "after stopping the circle")

        store.systemVolume = 1.0 / 16
        try await waitUntil({
            let writes = await transport.snapshot()
            return writes.last(where: { $0.id == "front" })?.value == 1 &&
                writes.last(where: { $0.id == "back" })?.value == 1
        }, "first step preserves both calibrated receiver commands")
        try expect(store.captureMasterGain == 1, "linear master keeps the captured room at unity on the first step")

        let beforeBurst = await transport.snapshot().count
        store.lastVolumePush = .now - .seconds(1)
        store.systemVolume = 4.0 / 16
        store.systemVolume = 3.0 / 16
        store.systemVolume = 1.0 / 16
        try expect(store.lastSentTargets == ["front": 1, "back": 1],
                   "rapid Mac reversals never publish the intermediate loud pair")
        try await waitUntil({ store.volumePushTask == nil }, "burst settles")
        let afterBurst = await transport.snapshot().count
        try expect(beforeBurst == afterBurst, "returning to the same level sends no receiver changes")

        // A rapid down/up across zero can fall wholly inside one slider interval.
        store.lastVolumePush = .now
        store.scheduleVolumePush()
        store.systemVolume = 0
        try expect(store.captureMasterGain == 0 && store.muteRecheck != nil,
                   "Mac mute immediately silences PCM while quiet receivers stay held")
        store.systemVolume = 1.0 / 16
        try expect(store.captureMasterGain == 1 && store.muteRecheck == nil,
                   "unmute releases PCM without waiting for a slider timer")
        store.systemVolume = 0
        store.cancelVolumePush()
        try expect(store.muteRecheck == nil && store.lastSentTargets.isEmpty,
                   "teardown cannot leave a mute timer or receiver targets for the next stream")
        store.systemVolume = 1.0 / 16
        store.finishVolumeEdit()
        try await waitUntil({ store.volumeController.applied == ["front": 1, "back": 1] },
                            "new session can restore both receivers after a held mute")
        let beforeMute = await transport.snapshot().count
        store.systemVolume = 0
        try await waitUntil({ await transport.snapshot().count == beforeMute + 2 }, "zero Mac volume explicitly mutes both receivers")
        let muteWrites = await transport.snapshot()
        try expect(muteWrites.suffix(2).allSatisfy { $0.value == 0 } && store.captureMasterGain == 0,
               "zero master mutes receiver commands and captured PCM")
        try expect(store.statusText == "Muted",
                   "zero master must not tell the user the room is playing")
        store.systemVolume = 1.0 / 16
        try await waitUntil({ await transport.snapshot().count == beforeMute + 4 }, "unmute restores V1 receiver commands for the current master")
        try expect(store.captureMasterGain == 1, "unmute restores unity PCM")
        store.systemVolume = 0.5
        try await waitUntil({
            let writes = await transport.snapshot()
            return writes.last(where: { $0.id == "front" })?.value == 8 &&
                writes.last(where: { $0.id == "back" })?.value == 4
        }, "normal volume restores unity and the original receiver response")
        let gainBeforeDisable = store.captureMasterGain
        let backBeforeDisable = store.effectiveVolume(store.back!)
        store.toggle(store.front!)
        try await waitUntil({ await transport.snapshot().last == RecordedVolumes.Write(id: "front", value: 0) },
                            "disabled front receives an explicit mute")
        try expect(store.effectiveVolume(store.back!) == backBeforeDisable &&
               store.captureMasterGain <= gainBeforeDisable + 1e-12,
               "disabling front cannot turn up the remaining back speaker")
        try expect(defaults.bool(forKey: "dali.on.Front fixture") == false, "speaker toggle uses injected preferences")
        store.toggle(store.front!)
        try await waitUntil({ await transport.snapshot().last == RecordedVolumes.Write(id: "front", value: 8) },
                            "re-enabled front restores its current master volume")

        let sliderIntentAt = ContinuousClock.now
        store.setRelVolume(65, for: store.back!)
        store.finishVolumeEdit()
        try expect(store.volumePushTask == nil, "releasing the slider flushes the pending position without a second timer")
        try await waitUntil({ await transport.snapshot().last == RecordedVolumes.Write(id: "back", value: 7) },
                            "speaker slider routes through the real volume coordinator")
        let sliderReceivedAt = await transport.times().last!
        try expect(defaults.double(forKey: "dali.vol.Back fixture") == 65, "speaker slider persists into the injected suite")
        let frontBeforeAdjustmentReset = store.effectiveVolume(store.front!)
        let masterBeforeAdjustmentReset = store.systemVolume
        store.setGain(0.84, for: store.back!)
        try await waitUntil({ await transport.snapshot().last(where: { $0.id == "back" })?.value == 5 },
                            "saved back attenuation reaches its actual receiver command")
        store.setGain(1, for: store.back!)
        try await waitUntil({ await transport.snapshot().last(where: { $0.id == "back" })?.value == 7 },
                            "reset back adjustment restores its unattenuated receiver command")
        try expect(store.back!.relVolume == 65 && store.back!.gain == 1 &&
                   defaults.double(forKey: "dali.gain.Back fixture") == 1,
                   "reset persists calibration without changing the speaker slider")
        try expect(store.effectiveVolume(store.front!) == frontBeforeAdjustmentReset &&
                   store.systemVolume == masterBeforeAdjustmentReset && store.captureMasterGain == 1,
                   "reset back adjustment leaves front, master and PCM unchanged")
        try expect(SpeakerPreferences(defaults: defaults).gain(name: "Back fixture") == 1,
                   "reset adjustment is retained when preferences are reloaded")
        store.setGain(1.5, for: store.back!)
        try expect(defaults.double(forKey: "dali.gain.Back fixture") == 1.5, "calibration persists into the injected suite")
        store.setRelVolume(.nan, for: store.back!)
        store.setGain(.infinity, for: store.back!)
        try expect(store.back!.relVolume == 65 && store.back!.gain == 1.5, "nonfinite input does not poison controller state")
        store.chooseSource(.app(pid: 1234, name: "Player fixture"))
        try await waitUntil({
            let writes = await transport.snapshot()
            return writes.last(where: { $0.id == "front" })?.value == 20 &&
                writes.last(where: { $0.id == "back" })?.value == 20
        }, "selected-app source immediately submits its receiver reference plan")
        try expect(store.captureMasterGain == 1, "selected-app source switches the shared PCM gain to unity")
        store.chooseSource(.system)
        try await waitUntil({ await transport.snapshot().last(where: { $0.id == "front" })?.value == 8 },
                            "system source immediately submits its receiver reference plan")
        try expect(store.captureMasterGain == 1, "system source restores hardware master control without double attenuation")
        store.volumeLimit = 150
        try expect(store.volumeLimit == 100 && defaults.double(forKey: "dali.volumeLimit") == 100,
               "ceiling bounds and storage agree")
        store.volumeLimit = .nan
        try expect(store.volumeLimit == 100, "nonfinite ceiling preserves the last valid bound")

        store.chooseSource(.app(pid: 1234, name: "Player fixture"))
        try expect(store.captureMasterGain == 1 && defaults.string(forKey: "dali.sourceApp") == "Player fixture",
               "selected-app source retains unity PCM and persists only the fixture name")
        store.chosenAppQuit()
        try expect(store.source == .system && defaults.string(forKey: "dali.sourceApp") == "Player fixture",
               "when the chosen app quits the room plays everything, but the choice is remembered")
        store.chooseSource(.system)
        try expect(store.captureMasterGain == 1 && defaults.string(forKey: "dali.sourceApp") == "",
               "system source restores V1 master control before capture starts")
        store.delayTrimMs = 900
        try expect(store.delayTrimMs == 400 && defaults.double(forKey: "dali.delayTrimMs") == 400,
               "timing trim bounds and injected storage agree")
        try expect(defaults.string(forKey: "unrelated.preference") == "keep", "controller preserves unrelated preferences")

        // Let the preceding edits settle before testing a reply from a stopped
        // session. The fixture delays only I/O, not the production control path.
        try await Task.sleep(for: .milliseconds(400))
        await transport.pauseNextReply()
        let countBeforeStop = await transport.snapshot().count
        // Choose a step that changes the integer receiver command at half master.
        store.setRelVolume(70, for: store.front!)
        try await waitUntil({ await transport.snapshot().count > countBeforeStop }, "delayed receiver command was sent")
        store.stopStream()
        try expect(store.phase == .idle, "actual store stop wins synchronously")
        await transport.releaseReply()
        try await Task.sleep(for: .milliseconds(250))
        let stoppedCount = await transport.snapshot().count
        store.systemVolume = 0.9
        try await Task.sleep(for: .milliseconds(150))
        let finalCount = await transport.snapshot().count
        try expect(store.phase == .idle && finalCount == stoppedCount,
               "late replies and further slider intent cannot restart stopped volume work")

        func sample(tick: Int) -> RoomTimingController.Sample {
            RoomTimingController.Sample(dt: 1, written: tick * 175_000, pending: 0,
                produced: 176_400, silence: 0, dropped: 0, discontinuity: false,
                converterChanged: false, maximumGapMs: 10, player: "play",
                progressMs: tick * 1_000, queryMs: 10, controlBusy: false)
        }
        for reason in ["unknown_progress", "slow_query", "backpressure", "capture_gap", "control_settle"] {
            var timing = RoomTimingController()
            for tick in 0..<120 {
                var input = sample(tick: tick)
                switch reason {
                case "unknown_progress": input.player = nil; input.progressMs = nil
                case "slow_query": input.queryMs = 500
                case "backpressure": input.pending = 88_200
                case "capture_gap": input.maximumGapMs = 150
                case "control_settle": input.controlBusy = true
                default: fatalError("unknown timing test")
                }
                let result = timing.update(input, target: 0.7)
                try expect(result.ratio == 1, "\(reason) cannot start refill from invalid observations")
            }
        }
        var timing = RoomTimingController()
        var tick = 0
        var ratio = 1.0
        while ratio == 1 && tick < 300 {
            ratio = timing.update(sample(tick: tick), target: 0.7).ratio
            tick += 1
        }
        try expect(ratio < 1, "sustained trusted deficit can arm bounded one-sided refill")
        for _ in 0..<8 {
            ratio = timing.update(sample(tick: tick), target: 0.7).ratio
            tick += 1
            try expect(ratio >= 1 - timing.refill.cfg.capEps && ratio <= 1,
                   "trusted refill never exceeds its one-sided authority")
        }
        let ratioBeforeInvalid = ratio
        var invalid = sample(tick: tick)
        invalid.player = nil; invalid.progressMs = nil
        let unknown = timing.update(invalid, target: 0.7)
        try expect(unknown.ratio >= ratioBeforeInvalid && unknown.hold == "unknown_progress",
               "unknown progress cannot increase active refill")
        var discontinuity = sample(tick: tick + 1)
        discontinuity.discontinuity = true
        let hard = timing.update(discontinuity, target: 0.7)
        try expect(hard.hold == "capture_reset" && hard.ratio > unknown.ratio && hard.ratio <= 1,
               "hard discontinuity clears the anchor and eases existing correction toward unity")
        for offset in 2..<14 {
            var input = sample(tick: tick + offset)
            input.progressMs = nil
            ratio = timing.update(input, target: 0.7).ratio
        }
        try expect(ratio == 1, "invalid post-reset observations finish easing to unity")
        let addedBeforeReset = timing.refill.sessionAdded
        try expect(addedBeforeReset > 0 && timing.refill.bucketUsed <= timing.refill.cfg.bucketSec,
               "hard measurement reset preserves correction accounting")
        timing.reset()
        let reset = timing.update(sample(tick: 0), target: 0.7)
        try expect(reset.ratio == 1 && timing.refill.sessionAdded == 0,
               "explicit new-session reset clears timing state at unity")

        // Per-master-step leveling of the DALI speaker, through the production store:
        // discovery attaches the curve, the plan uses it, saved settings stay untouched.
        do {
            let curveSuite = "DALI.AppControllerTest.curve.\(UUID().uuidString)"
            let curveDefaults = UserDefaults(suiteName: curveSuite)!
            defer { curveDefaults.removePersistentDomain(forName: curveSuite) }
            for version in ["v2", "v3", "v4", "v5", "v8", "v9", "v10", "volumeLimit20"] {
                curveDefaults.set(true, forKey: "dali.migrated.\(version)")
            }
            let saved: [String: Any] = [
                "dali.frontName": "MICHAEL D", "dali.backName": "MICHAEL S",
                "dali.vol.MICHAEL D": 100.0, "dali.vol.MICHAEL S": 100.0,
                "dali.gain.MICHAEL D": 1.343581627155172, "dali.gain.MICHAEL S": 1.0,
                "dali.volumeLimit": 100.0,
                "dali.curveOn.MICHAEL D": false,   // retired switch: must be ignored, never deleted
            ]
            for (key, value) in saved { curveDefaults.set(value, forKey: key) }
            let curveStore = DALIStore(defaults: curveDefaults, backendEnabled: false,
                                       volumeWrite: { _, _ in .applied })
            let outputs = try JSONDecoder().decode([Output].self, from: Data(#"[{"id":"d","name":"MICHAEL D","type":"AirPlay 2","selected":true,"connected":true,"streaming":true,"volume":10},{"id":"s","name":"MICHAEL S","type":"AirPlay 2","selected":true,"connected":true,"streaming":true,"volume":10}]"#.utf8))
            curveStore.applyDiscoveredSpeakers(outputs)
            curveStore.phase = .streaming
            let dali = curveStore.speakers.first { $0.name == "MICHAEL D" }!
            let other = curveStore.speakers.first { $0.name == "MICHAEL S" }!
            try expect(dali.levelCurve != nil && dali.balanceTrim == 0 && other.levelCurve == nil,
                       "discovery attaches the leveling curve (trim 0) to the DALI speaker only, whatever the retired switch says")
            let targets: [(step: Int, percent: Double, d: Int, s: Int)] = [
                (1, 250, 16, 6), (2, 205, 26, 13), (3, 182, 34, 19), (4, 156, 39, 25),
                (5, 143, 45, 31), (6, 136, 51, 38), (7, 136, 60, 44), (8, 136, 68, 50), (16, 136, 100, 100),
            ]
            for target in targets {
                curveStore.systemVolume = Double(target.step) / 16
                let plan = curveStore.roomVolumePlan.hardware
                try expect(plan["d"] == target.d && plan["s"] == target.s,
                           "Mac volume step \(target.step) sends the leveled receiver commands")
                try expect(abs(curveStore.effectiveGain(dali) * 100 - target.percent) < 1e-6 &&
                           curveStore.effectiveGain(other) == 1,
                           "effective adjustment shown for step \(target.step) is \(target.percent)%")
            }
            curveStore.systemVolume = 3.0 / 16
            let neutral = curveStore.roomVolumePlan.hardware
            curveStore.setBalanceTrim(10, for: dali)
            let boosted = curveStore.roomVolumePlan.hardware
            try expect(neutral["d"] == 34 && boosted["d"] == 38 && boosted["s"] == neutral["s"],
                       "Balance +10% raises only the DALI speaker, by 10% of its curve value (34 to 38)")
            try expect(abs(curveStore.effectiveGain(curveStore.speakers.first { $0.name == "MICHAEL D" }!) - 1.82 * 1.1) < 1e-9,
                       "effective adjustment includes the trim")
            curveStore.setBalanceTrim(500, for: dali)
            try expect(curveStore.speakers.first { $0.name == "MICHAEL D" }!.balanceTrim == 30 &&
                       curveDefaults.double(forKey: "dali.balance.MICHAEL D") == 30, "trim is limited to +30")
            curveStore.setBalanceTrim(0, for: dali)
            try expect(curveStore.roomVolumePlan.hardware == neutral, "Reset (trim 0) restores the measured curve")
            for (key, value) in saved {
                try expect((curveDefaults.object(forKey: key) as? NSObject) == (value as? NSObject), "saved \(key) is untouched")
            }
            try expect(curveDefaults.object(forKey: "dali.balance.MICHAEL D") as? Double == 0,
                       "the balance trim is the only setting this feature writes")
        }

        // The engine often answers before it has found the speakers. The window must
        // correct itself while idle, without anyone pressing Play.
        do {
            let lateSuite = "DALI.AppControllerTest.late.\(UUID().uuidString)"
            let lateDefaults = UserDefaults(suiteName: lateSuite)!
            defer { lateDefaults.removePersistentDomain(forName: lateSuite) }
            for version in ["v2", "v3", "v4", "v5", "v8", "v9", "v10", "volumeLimit20"] {
                lateDefaults.set(true, forKey: "dali.migrated.\(version)")
            }
            for (key, value) in ["dali.frontName": "Front fixture", "dali.backName": "Back fixture"] {
                lateDefaults.set(value, forKey: key)
            }
            for name in ["Front fixture", "Back fixture"] {
                lateDefaults.set(50.0, forKey: "dali.vol.\(name)")
                lateDefaults.set(true, forKey: "dali.on.\(name)")
            }
            func found(_ side: String) -> Output {
                Output(id: side.lowercased(), name: "\(side) fixture", type: "AirPlay 2",
                       selected: false, connected: false, streaming: false, volume: 8)
            }
            /// Launches with `first` listed; look number n after that sees `answer(n)`.
            func launch(_ first: [Output], _ answer: (Int) -> [Output],
                        duringPause: (DALIStore) -> Void = { _ in }) async -> (store: DALIStore, looks: Int) {
                let store = DALIStore(defaults: lateDefaults, backendEnabled: false)
                store.applyDiscoveredSpeakers(first)
                var looks = 0
                await store.waitForChosenSpeakers(refresh: {
                    looks += 1
                    store.applyDiscoveredSpeakers(answer(looks))
                }, pause: { duringPause(store) })
                return (store, looks)
            }
            func shown(_ store: DALIStore) -> [String] { store.speakers.filter(\.available).map(\.name) }
            let both = [found("Front"), found("Back")]

            let unseen = DALIStore(defaults: lateDefaults, backendEnabled: false)
            unseen.applyDiscoveredSpeakers([])
            try expect(unseen.speakers.count == 2 && shown(unseen).isEmpty,
                       "an engine without speakers yet shows both chosen speakers as unavailable")

            var run = await launch([]) { $0 < 3 ? [] : both }
            try expect(shown(run.store) == ["Front fixture", "Back fixture"] && !run.store.phase.isOn,
                       "speakers found late become available without pressing Play")
            try expect(run.looks == 3, "looking stops once both speakers are there")

            run = await launch([]) { $0 == 1 ? [both[0]] : both }
            try expect(run.looks == 2 && shown(run.store).count == 2, "one speaker does not end the search for the other")

            run = await launch(both) { _ in both }
            try expect(run.looks == 0, "speakers listed at once need no second look")

            run = await launch([]) { _ in [] }
            try expect(run.looks == 24 && shown(run.store).isEmpty, "a speaker that is really off stays unavailable and the search ends")

            run = await launch([], { _ in both }, duringPause: { $0.phase = .starting })
            try expect(run.looks == 0, "pressing Play takes over the search")
            run.store.phase = .idle

            lateDefaults.set(false, forKey: "dali.on.Back fixture")
            run = await launch([both[0]]) { _ in both }
            try expect(run.looks == 0, "a speaker that is switched off is not waited for")
        }

        // Grey-screen regression: a start that never reaches streaming must not
        // leave the room on "Connecting…" forever. The store bounds the
        // starting phase and surfaces a retryable error when it expires.
        do {
            let stuck = DALIStore(defaults: defaults, backendEnabled: false)
            stuck.startingDeadline = 0.2
            stuck.phase = .starting
            try await Task.sleep(for: .milliseconds(600))
            guard case .error(let message) = stuck.phase else {
                throw NSError(domain: "DALI.AppControllerRegression", code: 1,
                              userInfo: [NSLocalizedDescriptionKey:
                                 "FAIL: a start stuck in connecting past the deadline still shows \(stuck.phase)"])
            }
            try expect(message.contains("too long"), "the stuck-start error tells the user to retry")
            // Leaving .starting before the deadline disarms the watchdog.
            let recovered = DALIStore(defaults: defaults, backendEnabled: false)
            recovered.startingDeadline = 0.2
            recovered.phase = .starting
            recovered.phase = .streaming
            try await Task.sleep(for: .milliseconds(600))
            try expect(recovered.phase == .streaming,
                       "a start that reaches streaming is never cut off by the watchdog")
        }

        func milliseconds(_ elapsed: Duration) -> Double {
            let value = elapsed.components
            return Double(value.seconds) * 1_000 + Double(value.attoseconds) / 1e15
        }
        let initialReceivedAt = await transport.times().first!
        print(String(format: "Measured fixture submission: first receiver %.3f ms; slider receiver %.3f ms",
                     milliseconds(initialIntentAt.duration(to: initialReceivedAt)),
                     milliseconds(sliderIntentAt.duration(to: sliderReceivedAt))))
        print("Physical speaker command-to-sound latency was not measured")
        print("PASS: \(checks) actual app-controller regression checks with isolated preferences and I/O")
    }
}
