import CoreAudio
import Foundation
#if canImport(BeamCapture)
import BeamCapture
#endif

/// Watches for a call and moves the Mac's sound off the late room stream while it lasts.
@MainActor
final class CallRouter {
    static let shared = CallRouter()
    static let enabledKey = "dali.callsDirect", ownsWireKey = "dali.callsDirect.ownsWire", ampKey = "dali.callsDirect.ampVolume"
    private var route = CallRoute(), presence = CallPresence()
    private var loop: Task<Void, Never>?, switching: Task<Void, Never>?
    private var amp: AmpInput?
    var defaults = UserDefaults.standard
    private var usualOutput: String?, listener: AudioObjectPropertyListenerBlock?
    struct Scan: Sendable { var live: String?, stillPlays = false }
    /// Real lookups; the test script swaps them.
    var scan: @Sendable (String?) -> Scan = { known in
        guard known != nil || CallAudio.anyMicrophoneRuns() else { return Scan() }
        let all = CallAudio.currentProcesses()
        return Scan(live: CallAudio.liveCall(in: all, ownPID: getpid()),
                    stillPlays: known.map { k in all.contains { $0.isRunningOutput && CallAudio.appID($0.bundleID) == k } } ?? false)
    }
    var hardware = VideoModeState.Hardware.live
    var personalOutput: () -> Bool = { CallAudio.defaultOutputIsPersonal() }
    var ampName: String?

    func start(_ store: DALIStore) {
        guard loop == nil else { return }
        if defaults.bool(forKey: Self.ownsWireKey) {           // closed in the middle of a call last time
            defaults.set(false, forKey: Self.ownsWireKey)
            store.exitVideoMode()
        }
        Task { await settleAmp() }
        let l: AudioObjectPropertyListenerBlock = { [weak self, weak store] _, _ in
            MainActor.assumeIsolated { if let self, let store { self.keepUsualOutput(store) } }
        }
        listener = l
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main, l)
        keepUsualOutput(store)
        loop = Task { [weak self, weak store] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let store else { return }
                await self.tick(store)
            }
        }
    }

    /// macOS may pick the amp as its output when the cable goes in. While the room plays that would hand the
    /// room volume to the amp's USB level, so the usual output goes straight back.
    func keepUsualOutput(_ store: DALIStore) {
        guard !store.isVideoMode, switching == nil, let now = hardware.defaultOutput() else { return }
        guard let wired = hardware.firstMatching(), wired.uid == now.uid else { usualOutput = now.uid; return }
        guard store.phase.isOn, let back = usualOutput.flatMap(hardware.device) ?? hardware.device("BuiltInSpeakerDevice") else { return }
        store.dlog("call: macOS picked \(now.name), back to \(back.name): \(hardware.setDefaultOutput(back.id))")
    }

    func tick(_ store: DALIStore) async {
        guard switching == nil, store.mode == .mirror || route.current != .room else { return }
        let on = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let was = presence.app, look = scan
        keepUsualOutput(store)
        let seen = await Task.detached(priority: .utility) { on ? look(was) : Scan() }.value
        presence.update(live: seen.live, appStillPlays: { _ in seen.stillPlays }, now: CFAbsoluteTimeGetCurrent())
        if presence.app != was { store.dlog(presence.app.map { "call: \($0) is in a call" } ?? "call: ended") }
        guard presence.inCall || route.current != .room || route.declined else { return }
        if store.phase == .starting, route.current == .room { return }      // let a start finish before moving it
        let wired = hardware.firstMatching(), onWire = wired != nil && hardware.defaultOutput()?.uid == wired?.uid
        let choice: CallRoute.Output = store.isVideoMode || onWire ? .wired : personalOutput() ? .personal : wired != nil ? .wired : .room
        perform(route.step(inCall: presence.inCall, roomOn: store.phase.isOn, wiredActive: store.isVideoMode, choice: choice), store)
        await settleAmp()
    }

    /// Whatever ended the wired part (cable out, AirPods, play pressed, a restart), the amp gets its own volume back.
    private func settleAmp() async {
        guard route.current != .wired, switching == nil else { return }
        if defaults.bool(forKey: Self.ownsWireKey) { defaults.set(false, forKey: Self.ownsWireKey) }
        guard let v = defaults.object(forKey: Self.ampKey) as? Int else { return }
        defaults.removeObject(forKey: Self.ampKey)
        if amp == nil { amp = await AmpInput.find(only: ampName) }
        await amp?.restore(volume: v)
    }

    private func perform(_ actions: [CallRoute.Action], _ store: DALIStore) {
        for a in actions {
            store.dlog("call: \(a)")
            switch a {
            case .pauseRoom: store.stopStream()
            case .startRoom:
                guard store.mode == .mirror else { continue }
                switching = Task { [weak self, weak store] in               // after sleep the network needs a moment
                    await store?.awaitNetwork()
                    if store?.phase.isOn == false { store?.startStream(reason: "call ended") }
                    self?.switching = nil
                }
            case .leaveWired:
                store.exitVideoMode()
            case .enterWired:
                switching = Task { [weak self, weak store] in
                    guard let self, let store else { return }
                    let ok = await self.takeWire(store)
                    self.switching = nil
                    if !ok { store.dlog("call: the front speakers did not take the cable, staying in the room")
                        self.perform(self.route.wiredFailed(roomOn: store.phase.isOn, wiredActive: store.isVideoMode), store) }
                }
            }
        }
    }

    /// The amp has to answer before anything moves, so a call never ends up silent.
    private func takeWire(_ store: DALIStore) async -> Bool {
        var status: AmpInput.Status?
        if let amp { status = await amp.status() }
        if status == nil { amp = await AmpInput.find(only: ampName); status = await amp?.status() }
        guard let amp, let status, let device = hardware.firstMatching() else { return false }
        guard store.enterVideoMode() else { return false }
        defaults.set(true, forKey: Self.ownsWireKey)
        let wanted: @MainActor @Sendable () -> Bool = { !store.phase.isOn && store.isVideoMode }   // he pressed play, or the cable went
        guard await amp.takeUSB(while: wanted), wanted() else { return false }
        if let v = status.volume { defaults.set(v, forKey: Self.ampKey); await amp.matchLoudness(to: v, device: device.id) }
        store.dlog("call: playing over the cable, about 14 ms late instead of \(Int(store.roomDelaySec * 1000))")
        return true
    }
}
