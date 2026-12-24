
import Foundation
import AVFoundation
import SwiftUI
import CoreWLAN
import Observation
import Network
import SystemConfiguration

enum StreamPhase: Equatable {
    case idle
    case starting
    case streaming
    case error(String)

    var isOn: Bool { self == .starting || self == .streaming }
}

struct RoomSpeaker: Identifiable, Equatable {
    enum Kind: Equatable { case front, back, extra }
    enum Health: Equatable { case off, connecting, live, trouble }

    let id: String          // OwnTone output id (session-scoped)
    let name: String
    let type: String        // "AirPlay 2" etc
    var kind: Kind
    var enabled: Bool       // part of the stream set
    var relVolume: Double   // 0...100, the speaker's own slider
    var gain: Double = 1.0  // calibration multiplier (0.25...4): balances an
    var levelCurve: SpeakerLevelCurve? = nil  // measured gain by Mac volume step; when set it replaces `gain`
    var balanceTrim: Double = 0               // -30...30 %, shifts the whole curve
    var masterCurve: SpeakerLevelCurve? = nil
    var offsetMs: Int = 0   // sync trim (±ms, positive = plays later); engine-persisted
    var health: Health
    var available: Bool = true
}

@MainActor
@Observable
final class DALIStore {
    let preferences: UserDefaults
    let backendEnabled: Bool
    let injectedVolumeWrite: RoomVolumeCoordinator.Write?
    // MARK: published state
    var phase: StreamPhase = .idle {
        didSet {
            guard oldValue != phase else { return }
            if phase != .streaming {
                if backendEnabled { syncBeacon.publish(streaming: false, delaySeconds: nil) }
                cancelVolumePush()
            }
            if !phase.isOn {
                sessionMembership.reset()
                resetOffsetCache()
                if backendEnabled { enqueueSessionTeardown() }
            }
            if backendEnabled {
                NowPlayingMonitor.shared.setActive(phase == .streaming)
                if phase != .streaming { audioFirstUntil = .now }
            }
            if backendEnabled { setLatencyCritical(phase.isOn) }
            if phase == .starting {
                armStartingWatchdog()
            } else {
                startingWatchdog?.cancel()
                startingWatchdog = nil
            }
        }
    }

    var startingDeadline: TimeInterval = 30
    var startingWatchdog: Task<Void, Never>?

    func armStartingWatchdog() {
        startingWatchdog?.cancel()
        let generation = streamGeneration
        let deadline = startingDeadline
        startingWatchdog = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            guard !Task.isCancelled, self.phase == .starting,
                  self.streamGeneration == generation else { return }
            self.abortWithError("The room is taking too long to connect.",
                                event: "start_timeout")
        }
    }
    var latencyActivity: NSObjectProtocol?
    func setLatencyCritical(_ on: Bool) {
        if on, latencyActivity == nil {
            latencyActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
                reason: "Streaming audio to the speakers")
        } else if !on, let token = latencyActivity {
            ProcessInfo.processInfo.endActivity(token)
            latencyActivity = nil
        }
    }
    var speakers: [RoomSpeaker] = []
    var browserExtensionVersion: String?
    /// Other rooms that turned DALI away. Cleared when they are tried again.
    var refusedRooms: Set<String> = []


    enum AudioSource: Equatable {
        case system
        case app(pid: pid_t, name: String)
        case spotify  // Spotify Connect receiver — appears as native device in Spotify app

        var label: String {
            switch self {
            case .system: return "All audio"
            case .app(_, let name): return name
            case .spotify: return "Spotify Connect"
            }
        }
        var tapSource: ProcessTap.Source {
            switch self {
            case .system: return .system
            case .app(let pid, _): return .process(pid)
            case .spotify:
                if let spotifyApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.spotify.client" }) {
                    return .process(spotifyApp.processIdentifier)
                }
                return .system
            }
        }
    }
    var source: AudioSource = .system {
        didSet {
            guard oldValue != source else { return }
            switch source {
            case .system: preferences.set("", forKey: "dali.sourceApp")
            case .app(_, let name): preferences.set(name, forKey: "dali.sourceApp")
            case .spotify: preferences.set("Spotify", forKey: "dali.sourceApp")
            }
            scheduleVolumePush()
            guard backendEnabled else { return }
            if phase.isOn, !playerMode {
                stopStream()
                startStream(reason: "source changed")
            }
        }
    }

    func resolveSavedSource() {
        guard case .system = source,
              let saved = preferences.string(forKey: "dali.sourceApp"),
              !saved.isEmpty,
              let app = NSWorkspace.shared.runningApplications.first(where: {
                  $0.activationPolicy == .regular && $0.localizedName == saved
              })
        else { return }
        source = .app(pid: app.processIdentifier, name: saved)
    }

    var systemVolume: Double = 0.5 {
        didSet { scheduleVolumePush(masterChanged: oldValue != systemVolume) }
    }

    // The two canvases sample these on their own display timelines. Publishing
    // each band to SwiftUI as well would invalidate views between frames.
    @ObservationIgnored var audioLevel: Double = 0
    @ObservationIgnored var bassLevel: Double = 0
    @ObservationIgnored var trebleLevel: Double = 0
    @ObservationIgnored var midLevel: Double = 0
    @ObservationIgnored var spectrum: [Float] = []
    var roomCanvasVisible = true {
        didSet { capture.setVisualizationEnabled(visualsVisible) }
    }
    /// The menu bar panel is open. It shows the same living glow, so the
    /// level path has to run for it even when the main window is closed.
    var menuPanelVisible = false {
        didSet { capture.setVisualizationEnabled(visualsVisible) }
    }
    var visualsVisible: Bool { roomCanvasVisible || menuPanelVisible }
    /// Nothing has been audible for a while: the visuals settle and stop drawing.
    var roomIsQuiet = false
    var beatCount: Int = 0
    var beatPlayedAt: Date?

    var roomDelaySec: Double = 0.9

    var delayTrimMs: Double = 0 {
        didSet {
            let clamped = min(max(delayTrimMs, -400), 400)
            if clamped != delayTrimMs { delayTrimMs = clamped }
            guard clamped != oldValue else { return }
            preferences.set(clamped, forKey: "dali.delayTrimMs")
            applyRoomDelay()
            if backendEnabled { syncBeacon.publish(streaming: phase == .streaming, delaySeconds: roomDelaySec) }
        }
    }

    var levelDelayLine = RoomLevelTimeline()
    var levelTask: Task<Void, Never>?

    var lastStatsLogAt = Date()
    var lastDropped = 0
    func logCaptureStats() {
        let now = Date()
        guard now.timeIntervalSince(lastStatsLogAt) >= 30 else { return }
        lastStatsLogAt = now
        let st = capture.stats
        let dropDelta = st.dropped - lastDropped
        lastDropped = st.dropped
        let spk = speakers.filter { $0.kind != .extra || $0.enabled }.map {
            let state: String
            switch $0.health {
            case .off: state = "off"; case .connecting: state = "connecting"
            case .live: state = "live"; case .trouble: state = "trouble"
            }
            let role = $0.kind == .front ? "front" : $0.kind == .back ? "back" : "extra"
            return "\(role):state=\(state),vol=\($0.enabled ? "\(effectiveVolume($0))" : "off"),name=\($0.name)"
        }.joined(separator: "|")
        var anomaly = lastFlightFlags
        let weak = speakers.filter { $0.enabled && $0.health != .live }
        if !weak.isEmpty {
            let tag = weak.contains(where: { $0.health == .trouble }) ? "speakerDEAD" : "speakerWEAK"
            anomaly = anomaly.isEmpty ? tag : "\(anomaly) \(tag)"
        }
        let fields: [String: Any] = [
            "phase": phaseLabel,
            "source": source.label,
            "speakers": spk,
            "chrome": roomChrome.pillLabel.isEmpty ? phaseLabel : roomChrome.pillLabel.lowercased(),
            "mac_volume": systemVolume.isFinite ? Int(systemVolume * 100) : 0,
            "software_gain": captureMasterGain,
            "room_muted": roomVolumePlan.pcmGain == 0 || roomVolumePlan.hardware.values.allSatisfy { $0 == 0 },
            "signal_samples": lastFlight?.signalSamples ?? 0,
            "source_dbfs": (lastFlight.flatMap { $0.signalSamples > 0 ? $0.sourceRMSDBFS : nil } as Any?) ?? NSNull(),
            "output_dbfs": (lastFlight.flatMap { $0.signalSamples > 0 ? $0.outputRMSDBFS : nil } as Any?) ?? NSNull(),
            "backlog_ms": Int(Double(st.pending ?? 0) / 176.4),
            "rate_ppm": Int(-refill.eps * 1_000_000),
            "rate_hold": driftFreeze.isEmpty ? "none" : driftFreeze,
            "dropped_30s": dropDelta,
            "clock_anchored": capture.isClockAnchored,
            "anomalies": anomaly.isEmpty ? "none" : anomaly,
        ]
        aiHealth(fields)
        if dropDelta > 0 {
            dlog("capture dropping: +\(dropDelta) frames/30s")
        }
    }

    var phaseLabel: String {
        switch phase {
        case .idle: return "idle"; case .starting: return "starting"
        case .streaming: return "streaming"; case .error: return "error"
        }
    }

    enum RoomChrome: Equatable {
        case idle
        case starting
        case live
        case paused
        case catchingUp
        case muted
        case speakerOut
        case error(String)

        var pillLabel: String {
            switch self {
            case .live: return "LIVE"
            case .paused: return "PAUSED"
            case .muted: return "MUTED"
            case .catchingUp: return "CATCHING UP"
            case .speakerOut: return "SPEAKER OUT"
            case .error: return "NEEDS YOU"
            case .idle, .starting: return ""
            }
        }

        var menuLabel: String {
            switch self {
            case .live: return "Playing in the room"
            case .paused: return "Playback paused"
            case .muted: return "Room muted"
            case .catchingUp: return "Getting a speaker back…"
            case .speakerOut: return "A speaker dropped out"
            case .starting: return "Connecting…"
            case .error(let m): return m
            case .idle: return "Idle"
            }
        }

        var isBreathing: Bool { self == .live }
        var isAlert: Bool {
            switch self {
            case .speakerOut, .error: return true
            default: return false
            }
        }
    }

    var ptpDegraded = false

    var roomChrome: RoomChrome {
        switch phase {
        case .idle: return .idle
        case .starting: return .starting
        case .error(let m): return .error(m)
        case .streaming:
            if ptpDegraded, speakers.filter(\.enabled).count > 1 {
                return .error("PTP unavailable — sync degraded")
            }
            let enabled = speakers.filter(\.enabled)
            if enabled.isEmpty { return .error("Choose a speaker in Room settings") }
            if playerMode && !isPlaying { return .paused }
            let volume = roomVolumePlan
            if volume.pcmGain == 0 || volume.hardware.values.allSatisfy({ $0 == 0 }) { return .muted }
            if enabled.contains(where: { !$0.available }) { return .speakerOut }
            if enabled.contains(where: { $0.health == .trouble }) { return .speakerOut }
            if enabled.contains(where: { $0.health != .live }) { return .catchingUp }
            return .live
        }
    }


    // MARK: extension-shared state
    var flightTask: Task<Void, Never>?
    var lastFlight: CaptureController.Flight?
    var lastFlightFlags = ""
    var aiSessionID = String(UUID().uuidString.prefix(8)).lowercased()
    var timingController = RoomTimingController()
    var backlogMonitor = LatencyBacklogMonitor()
    var flightApiBackoffUntil = Date.distantPast
    var captureRebuildGeneration: Int?
    var frontName: String
    var backName: String
    var sessionMembership = SpeakerSessionMembership()
    var readyOutputIDs: Set<String> = []
    var discoveryMessage: String?
    var isDiscovering = false
    var streamGeneration = 0
    var lastTeardownAt = Date.distantPast
    var lastEngineStartAt = Date.distantPast
    var teardownTask: Task<Void, Never>?
    var library: [LibraryAlbum] = []
    var hasQueue = false
    var isPlaying = false
    var nowTitle = ""
    var nowArtist = ""
    var nowProgress: Double = 0          // 0...1 through the current track
    var nowTask: Task<Void, Never>?
    var playerCommandGeneration = 0
    var startingPlayback = false
    var sleepResume: SleepResume?
    var wakeTask: Task<Void, Never>?
    var wakeTaskID: UUID?
    var pathMonitor: NWPathMonitor?
    var pathSatisfied = true
    let syncBeacon = SyncBeacon()
    var lastNetworkChangeAt = Date.distantPast
    var networkSettleTask: Task<Void, Never>?
    var lastSentOffset: [String: Int] = [:]
    var circleRunning = false
    /// When the first sound of the circle reaches the room.
    var circleHeardAt: Date?
    @ObservationIgnored var circleReturnsTo: RoomFader.Sound?
    /// Speaker test faders. Nil means the room plays as you set it; never saved.
    var roomFader: RoomFader?
    /// The single speaker on its way, while the sound for it is still travelling.
    var nextCorner: SpeakerCorner?
    @ObservationIgnored var cornerTask: Task<Void, Never>?
    var speakerTestPair: RoomSpeaker.Kind?
    var speakerTestTask: Task<Void, Never>?
    var engineChannelMix: [String: Int] = [:]
    var channelMixTask: Task<Void, Never>?
    var offsetPushTask: Task<Void, Never>?
    var offsetPushAgain = false
    var offsetPushEpoch = 0
    var audioCut = false
    var cutExpiry: Task<Void, Never>?
    var extensionCut = false
    var silenceCut = false
    var cutArmedAt: Date?
    var cutOverridden = false
    var cutDisbeliefLogged = false
    var lastCutReleasedAt: Date?
    var roomMutedByCut = false
    var captureMasterGain = 1.0
    var healthPollDeferrals = 0
    var lastWriteReportAt = Date()
    var lastWriteReportTotal = 0
    var lastOffsetWriteAt: [String: Date] = [:]
    var engineWritesPerMin: Double = 0
    var troubleStrikes: [String: Int] = [:]
    var resumeFailStreak = 0
    var resumeCooldownUntil = Date.distantPast
    var respawnTimes: [Date] = []
    var speakerRecoveryInFlight: Set<String> = []
    var captureWatchdogInFlight = false
    var rememberedNamesCache: Set<String> = []
    var rememberedNamesAt = Date.distantPast
    var captureStallRestartUsed = false
    var recoveryCooldownUntil: [String: Date] = [:]
    var recoveryFailCounts: [String: Int] = [:]
    var notPlayStrikes = 0
    var apiDeadStrikes = 0      // consecutive health polls where OwnTone's API didn't answer (wedge detector)
    var apiDeadSince: Date?      // first failed poll of the current dead-API run
    var lastRecoveryActivityAt = Date.distantPast
    var lastProgressMs: Int?     // OwnTone playback clock at the previous health poll
    var progressStallStrikes = 0 // consecutive polls where the clock did NOT advance while we intend to play
    var readyStrikes: [String: Int] = [:]
    @ObservationIgnored var volumePushDeadline = ContinuousClock.now
    var volumePushTask: Task<Void, Never>?
    var lastVolumePush = ContinuousClock.now - .seconds(1)
    var fading = false
    var resumeInFlight = false
    var syncCheck: SyncCheckState = .idle
    var hostNameCache: (name: String, at: Date)?

    @ObservationIgnored var audioFirstUntil = ContinuousClock.now
    @ObservationIgnored var engineRearDirect: Bool?
    @ObservationIgnored var engineCircle = false
    @ObservationIgnored lazy var volumeController = RoomVolumeCoordinator(write: injectedVolumeWrite ?? { [api] id, value in
        switch await api.setVolumeConfirmed(outputID: id, volume: value) {
        case .applied: return .applied
        case .superseded: return .superseded
        case .unknown: return .unknown
        }
    })
    @ObservationIgnored var floorSyncTask: Task<Void, Never>?
    @ObservationIgnored var lastSentTargets: [String: Int] = [:]
    @ObservationIgnored var lastSentPcmGain = 1.0
    @ObservationIgnored var muteHold = MuteHold()
    @ObservationIgnored var muteRecheck: Task<Void, Never>?

    var mode: RoomMode = .mirror {
        didSet {
            guard oldValue != mode else { return }
            preferences.set(mode.rawValue, forKey: "dali.mode")
            if phase.isOn { oldValue == .player ? stopPlayback() : stopStream() }
        }
    }
    var surround: Bool {
        didSet {
            guard surround != oldValue else { return }
            // The faders stay up: hearing Surround go on and off at the back is what they are for.
            if !isFaderTesting { cancelSpeakerTest() }
            preferences.set(surround, forKey: "dali.surround")
            guard backendEnabled else { return }
            Task { await ensureChannelMix() }
        }
    }
    var volumeLimit: Double {
        didSet {
            let clamped = volumeLimit.isFinite ? min(max(volumeLimit, 1), 100) : oldValue
            if clamped != volumeLimit { volumeLimit = clamped }
            guard clamped != oldValue else { return }
            preferences.set(volumeLimit, forKey: "dali.volumeLimit")
            scheduleVolumePush()
        }
    }

    // MARK: engine plumbing (supervisor MUST be retained here)
    var config: OwnToneConfig
    let supervisor: EngineSupervisor
    let spotifySupervisor: SpotifySupervisor
    let api = BeamAPI()
    let capture: CaptureController
    let roomSession = RoomSessionController()
    var healthTask: Task<Void, Never>?

    // MARK: debug log
    nonisolated static let debugLogURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DALI/dali-debug.log")
    nonisolated static let logQueue = DispatchQueue(label: "dali.log", qos: .utility)

    nonisolated static func appendLog(_ line: String, to url: URL, maxBytes: UInt64) {
        if isPreview { return }   // the UI harness must never write into the live room's logs
        logQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? UInt64), size > maxBytes {
                let prev = URL(fileURLWithPath: url.path + ".1")
                try? fm.removeItem(at: prev)
                try? fm.moveItem(at: url, to: prev)
            }
            if let data = line.data(using: .utf8) {
                if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: data) }
                else if let fh = try? FileHandle(forWritingTo: url) { _ = try? fh.seekToEnd(); try? fh.write(contentsOf: data); try? fh.close() }
            }
        }
    }

    nonisolated static let aiLogURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DALI/dali-ai.jsonl")
    nonisolated static let aiHealthURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DALI/dali-health.json")

    /// Health snapshot for tools and agents: one line appended to dali-ai.jsonl,
    /// and dali-health.json overwritten so "what is happening now?" needs no history.
    func aiHealth(_ fields: [String: Any]) {
        guard backendEnabled, !Self.isPreview else { return }
        var payload = fields
        payload["session"] = aiSessionID
        payload["schema"] = 1
        payload["ts_ms"] = Int(Date().timeIntervalSince1970 * 1000)
        payload["event"] = "health"
        payload["level"] = "info"
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        Self.appendLog(line + "\n", to: Self.aiLogURL, maxBytes: 2 * 1024 * 1024)
        let url = Self.aiHealthURL
        Self.logQueue.async { try? data.write(to: url, options: .atomic) }
    }

    nonisolated static func dlog(_ msg: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n"
        appendLog(line, to: debugLogURL, maxBytes: 8 * 1024 * 1024)
    }
    func dlog(_ msg: String) { if backendEnabled { Self.dlog(msg) } }

    static func savedStartBufferMs() -> Int {
        let wifi = CWWiFiClient.shared().interface()
        let rssi = wifi?.rssiValue()
        let is24 = wifi?.wlanChannel()?.channelBand == .band2GHz
        let until = UserDefaults.standard.double(forKey: lossBufferKey)
        return BufferPolicy.startBufferMs(rssi: rssi, is24GHz: is24,
                                          lossRaisedUntil: until > 0 ? Date(timeIntervalSince1970: until) : nil)
    }

    static let lossBufferKey = "dali.lossBufferUntil"
    var packetLoss = PacketLossMonitor()
    var lossLogOffset: UInt64?
    var lossLogGeneration = -1
    var lastLossCheckAt = Date.distantPast

    func checkPacketLoss() {
        let now = Date()
        guard now.timeIntervalSince(lastLossCheckAt) >= 15 else { return }   // the engine reports every 30 s
        lastLossCheckAt = now
        guard let handle = try? FileHandle(forReadingFrom: config.logFile) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        if lossLogGeneration != streamGeneration || lossLogOffset == nil {
            lossLogGeneration = streamGeneration; lossLogOffset = size; packetLoss.reset()
            return
        }
        var offset = lossLogOffset ?? size
        if size < offset { offset = 0 }                                      // the engine's log was rotated
        lossLogOffset = size
        let from = max(offset, size > 65_536 ? size - 65_536 : 0)
        guard size > from, (try? handle.seek(toOffset: from)) != nil,
              let data = try? handle.read(upToCount: Int(size - from)) else { return }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let report = DeliveryReport.parse(String(line)) else { continue }
            if packetLoss.record(report, at: now) {
                packetLoss.reset()
                let until = now.addingTimeInterval(BufferPolicy.lossMemorySeconds)
                UserDefaults.standard.set(until.timeIntervalSince1970, forKey: Self.lossBufferKey)
                let next = Self.savedStartBufferMs()
                dlog("packet loss to \(report.device) (\(report.resendRequests) resends asked, \(report.resendSuppressed) too late): the next start uses a \(next) ms buffer")
            }
        }
    }

    var currentStartBufferMs: Int { config.startBufferMs }

    init(defaults: UserDefaults = .standard, backendEnabled: Bool = true,
         volumeWrite: RoomVolumeCoordinator.Write? = nil,
         capture: CaptureController = CaptureController()) {
        self.capture = capture
        self.preferences = defaults
        self.backendEnabled = backendEnabled
        self.injectedVolumeWrite = volumeWrite
        if !defaults.bool(forKey: "dali.migrated.v2") {
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("dali.vol.") {
                defaults.removeObject(forKey: key)
            }
            defaults.removeObject(forKey: "dali.balance")
            defaults.set(25.0, forKey: "dali.master")
            defaults.set(true, forKey: "dali.migrated.v2")
        }
        if !defaults.bool(forKey: "dali.migrated.v5") {
            if let v = defaults.object(forKey: "dali.startBufferMs") as? Double, v > 1600 {
                defaults.set(1200.0, forKey: "dali.startBufferMs")
            }
            defaults.set(true, forKey: "dali.migrated.v5")
        }
        if !defaults.bool(forKey: "dali.migrated.v8") {
            if let v = defaults.object(forKey: "dali.startBufferMs") as? Double, v < 1500 {
                defaults.set(2000.0, forKey: "dali.startBufferMs")
            }
            defaults.set(true, forKey: "dali.migrated.v8")
        }
        if !defaults.bool(forKey: "dali.migrated.v9") {
            if let v = defaults.object(forKey: "dali.startBufferMs") as? Double, v < 3000 {
                defaults.set(3000.0, forKey: "dali.startBufferMs")
            }
            defaults.set(true, forKey: "dali.migrated.v9")
        }
        if !defaults.bool(forKey: "dali.migrated.v10") {
            if let v = defaults.object(forKey: "dali.startBufferMs") as? Double, v > 1500 {
                defaults.set(700.0, forKey: "dali.startBufferMs")
            }
            defaults.set(true, forKey: "dali.migrated.v10")
        }
        if !defaults.bool(forKey: "dali.migrated.v3") {
            let oldMaster = defaults.object(forKey: "dali.master") as? Double ?? 25
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("dali.vol.") {
                if let v = defaults.object(forKey: key) as? Double {
                    defaults.set((v * oldMaster / 100).rounded(), forKey: key)
                }
            }
            defaults.removeObject(forKey: "dali.master")
            defaults.set(true, forKey: "dali.migrated.v3")
        }
        if !defaults.bool(forKey: "dali.migrated.v4") {
            for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix("dali.gain.") || key.hasPrefix("dali.vol.") {
                defaults.removeObject(forKey: key)
            }
            defaults.set(true, forKey: "dali.migrated.v4")
        }
        if !defaults.bool(forKey: "dali.migrated.volumeLimit20") {
            if let saved = defaults.object(forKey: "dali.volumeLimit") as? Double, saved > 20 {
                defaults.set(20.0, forKey: "dali.volumeLimit")
            }
            defaults.set(true, forKey: "dali.migrated.volumeLimit20")
        }
        let preferences = SpeakerPreferences(defaults: defaults)
        volumeLimit = preferences.volumeLimit
        surround = defaults.object(forKey: "dali.surround") as? Bool ?? true
        frontName = preferences.frontName
        backName = preferences.backName

        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DALI/engine")
        let cfg = OwnToneConfig(rootDir: root, startBufferMs: Self.savedStartBufferMs())
        config = cfg

        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/owntone/owntone")
        let override = ProcessInfo.processInfo.environment["DALI_ENGINE_BINARY"]
        let binary = override.map { URL(fileURLWithPath: $0) } ?? bundled
        supervisor = EngineSupervisor(binary: binary, config: cfg)
        let spotifyCache = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DALI/spotify-cache")
        spotifySupervisor = SpotifySupervisor(
            deviceName: "DALI",
            pipePath: cfg.pipePath,
            cacheDir: spotifyCache
        )
        delayTrimMs = defaults.double(forKey: "dali.delayTrimMs")
        mode = RoomMode(rawValue: defaults.string(forKey: "dali.mode") ?? "") ?? .mirror
        applyRoomDelay()
        applyMasterGain()
        if !backendEnabled { return }

        if Self.isPreview {
            applyPreviewState()
            return
        }

        logLaunch()
        Task { await bootEngine() }
        reapEngineOnQuit(confPath: cfg.confFile.path)
        startIdleGuard()
        observeSleepWake()
        observeNetwork()
        syncBeacon.onCut = { [weak self] cut in self?.setExtensionCut(cut) }
        syncBeacon.onNow = { NowPlayingMonitor.shared.browserReport(json: $0) }
        syncBeacon.onExtensionSeen = { [weak self] v in self?.browserExtensionVersion = v }
        capture.onEvent = { [weak self] msg in
            Task { @MainActor in
                self?.dlog("capture: \(msg)")
            }
        }
        capture.onSourceSilenceChanged = { [weak self] silent in
            self?.dlog("source digital silence \(silent ? "began" : "ended") — keepalive only; speaker volume unchanged")
        }
        syncBeacon.start()
        CallRouter.shared.start(self)
        systemVolume = 0
        desiredSystemVolume = 0
        volumeObserver.start(onChange: { @Sendable [weak self] new, prev in
            Task { @MainActor in
                guard let self, new.isFinite, prev.isFinite else { return }
                self.desiredSystemVolume = min(max(new, 0), 1)
                if new < prev - 0.001 {
                    self.systemVolume = self.desiredSystemVolume
                } else {
                    self.startSysVolRamp()
                }
            }
        })
    }

    nonisolated static let isPreview: Bool = ProcessInfo.processInfo.environment["DALI_PREVIEW"] == "1"

    /// UI harness only (`DALI_PREVIEW=1`): fake speakers and levels for screenshots.
    func applyPreviewState() {
        let env = ProcessInfo.processInfo.environment
        speakers = [
            RoomSpeaker(id: "preview-front", name: "MICHAEL D", type: "AirPlay 2",
                        kind: .front, enabled: true, relVolume: 100, health: .live),
            RoomSpeaker(id: "preview-back", name: "MICHAEL S", type: "AirPlay 2",
                        kind: .back, enabled: true, relVolume: 100, health: .live),
        ]
        audioLevel = 0.62; bassLevel = 0.5; trebleLevel = 0.4; midLevel = 0.55
        switch env["DALI_PREVIEW_PHASE"] {
        case "idle": break
        case "starting": phase = .starting
        default: phase = .streaming
        }
        // Preview only: a made-up music signal so the animation can be screenshotted.
        if env["DALI_PREVIEW_ANIMATE"] == "1" {
            Task { @MainActor [weak self] in
                var t = 0.0, lastBeat = 0.0
                while let self, !Task.isCancelled {
                    t += 0.033
                    self.audioLevel = min(1, max(0, 0.45 + 0.30 * sin(t * 1.9) * sin(t * 0.55) + 0.12 * sin(t * 7.3)))
                    self.bassLevel = min(1, max(0, 0.5 + 0.45 * sin(t * 3.1)))
                    self.trebleLevel = min(1, max(0, 0.4 + 0.4 * sin(t * 5.3 + 1)))
                    self.midLevel = min(1, max(0, 0.45 + 0.4 * sin(t * 2.3 + 2) * sin(t * 0.9)))
                    // A made-up spectrum shaped like music: strong low end, falling away, each band with its own pulse.
                    self.spectrum = (0..<32).map { k in
                        let x = Double(k) / 31
                        let body = 0.62 * exp(-x * 1.6) + 0.12
                        let pulse = 0.5 + 0.5 * sin(t * (1.3 + 0.37 * Double(k % 7)) + Double(k) * 1.9)
                        let hit = max(0, sin(t * 6.0 - x * 4)) * (1 - x) * 0.25
                        return Float(min(1, max(0, body * (0.55 + 0.6 * pulse) + hit)))
                    }
                    if t - lastBeat > 0.52 { lastBeat = t; self.beatPlayedAt = Date(); self.beatCount += 1 }
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }
        }
    }

    @ObservationIgnored private lazy var volumeObserver = SystemVolumeObserver()
    var desiredSystemVolume: Double = 0.5

    func startSysVolRamp() {
        systemVolume = desiredSystemVolume
    }

    /// Menu bar volume slider: writes the Mac output volume, which is the
    /// room master in mirror mode. The observer callback then confirms the
    /// value back into `desiredSystemVolume`/`systemVolume`.
    func setSystemVolume(_ v: Double) {
        guard v.isFinite else { return }
        let clamped = min(max(v, 0), 1)
        desiredSystemVolume = clamped
        volumeObserver.setVolume(clamped)
        scheduleVolumePush()
    }

    // MARK: engine lifecycle

    func logLaunch() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let pid = getpid()
        dlog("launch \(ISO8601DateFormatter().string(from: Date())) v\(version) build \(build) pid \(pid)")
    }

    var launchToReadyMs: Int? {
        StartupTiming.processStart().map { StartupTiming.milliseconds(from: $0) }
    }

    func bootEngine() async {
        do {
            try await supervisor.start()
            lastEngineStartAt = Date()
            let engineMs = launchToReadyMs
            ptpDegraded = await supervisor.ptpAvailable == false
            if ptpDegraded { dlog("PTP degraded — front/back sync may drift (NTP-only)") }
            await refreshSpeakers()
            let found = speakers.filter { $0.available }.count
            if let engineMs, let total = launchToReadyMs {
                dlog("ready: engine answering \(StartupTiming.label(milliseconds: engineMs)) after launch, \(found) speaker(s) listed after \(StartupTiming.label(milliseconds: total))")
            }
            await reconcileEngineState()
            await loadLibrary()
        } catch {
            dlog("engine failed to start \(launchToReadyMs.map { StartupTiming.label(milliseconds: $0) } ?? "?") after launch: \(error)")
            guard !phase.isOn else { return }
            phase = .error("The audio engine could not start.\n\(error)")
        }
    }

    func reconcileEngineState() async {
        guard !phase.isOn else { return }
        let generation = streamGeneration
        if let st = try? await api.playerState(), st.state == "play" {
            guard !phase.isOn, generation == streamGeneration else { return }
            try? await api.stop()
        }
    }

    // MARK: engine release for the Apple AirPlay sender

    var engineReleased = false

    func shutdown() async {
        guard backendEnabled else { return }
        stopStream()
        await teardownTask?.value
        await supervisor.stop()
    }

    var engineRestartInFlight = false

    func restartEngine() {
        guard backendEnabled else { return }
        guard !engineReleased else {
            dlog("engine restart ignored: the engine is released to the Apple AirPlay sender")
            return
        }
        guard !engineRestartInFlight else {
            dlog("engine restart ignored: one already in flight")
            return
        }
        guard phase != .starting else {
            dlog("engine restart ignored: a start is in progress")
            return
        }
        dlog("engine restart requested (phase \(phase == .streaming ? "streaming" : "idle/error"))")
        lastTeardownAt = Date()
        engineRestartInFlight = true
        let resumeMirror = phase == .streaming && !playerMode
        streamGeneration += 1
        let generation = streamGeneration
        healthTask?.cancel(); healthTask = nil
        levelTask?.cancel(); levelTask = nil
        flightTask?.cancel(); flightTask = nil
        nowTask?.cancel(); nowTask = nil
        fading = false
        captureWatchdogInFlight = false
        captureStallRestartUsed = false
        if playerMode { hasQueue = false; isPlaying = false }
        for i in speakers.indices { speakers[i].health = .off }
        phase = .starting
        let sessionCleanup = roomSession.invalidateAndStop()
        Task { @MainActor in
            defer { engineRestartInFlight = false }
            await sessionCleanup.value
            await teardownTask?.value
            await stopSpotify()
            guard generation == streamGeneration else { return }
            await stopCaptureOffMain()
            config = OwnToneConfig(rootDir: config.rootDir,
                                   startBufferMs: Self.savedStartBufferMs())
            await supervisor.updateConfig(config)
            await supervisor.setResumePlayback(false)
            try? await api.stop()
            guard generation == streamGeneration else { return }
            do {
                try await supervisor.restart()
                lastEngineStartAt = Date()
                guard generation == streamGeneration else { return }
                await refreshSpeakers()
                guard generation == streamGeneration else { return }
                phase = .idle
                engineRestartInFlight = false
                if resumeMirror { startStream(reason: "engine restart") }
            } catch {
                guard generation == streamGeneration else { return }
                phase = .error("The audio engine could not restart.\n\(error)")
            }
        }
    }

    // MARK: discovery

    var discoveryTask: Task<Void, Never>?

    func refreshSpeakers() async {
        guard backendEnabled, !Self.isPreview, !engineReleased else { return }
        if let inFlight = discoveryTask { await inFlight.value; return }
        isDiscovering = true
        let task = Task { @MainActor in
            defer { isDiscovering = false; discoveryTask = nil }
            do {
                let outputs = try await api.outputs()
                discoveryMessage = nil
                applyDiscoveredSpeakers(outputs)
            } catch {
                discoveryMessage = "Speakers could not be refreshed. Try again in a moment."
            }
        }
        discoveryTask = task
        await task.value
    }

    func applyDiscoveredSpeakers(_ outputs: [Output]) {
        let preferences = SpeakerPreferences(defaults: preferences)
        var list: [RoomSpeaker] = []
        let host = hostName()
        let discovered = outputs.filter { $0.name != host && $0.type.localizedCaseInsensitiveContains("AirPlay") }
        readyOutputIDs = Set(discovered.filter(\.isSessionReady).map(\.id))
        for o in discovered {
            let kind: RoomSpeaker.Kind =
                o.name == frontName ? .front :
                o.name == backName ? .back : .extra
            let wasEnabled = preferences.enabled(name: o.name, primary: kind != .extra)
            let existing = speakers.first { $0.name == o.name }
            list.append(RoomSpeaker(
                id: o.id, name: o.name, type: o.type, kind: kind,
                enabled: wasEnabled,
                relVolume: preferences.volume(name: o.name),
                gain: preferences.gain(name: o.name),
                levelCurve: preferences.levelCurve(name: o.name),
                balanceTrim: preferences.balanceTrim(name: o.name),
                masterCurve: preferences.masterCurve(name: o.name),
                offsetMs: o.offset_ms ?? 0,   // engine persists this in its own DB
                health: existing?.health ?? .off))
        }
        if Date().timeIntervalSince(rememberedNamesAt) > 30 {
            rememberedNamesCache = preferences.rememberedNames
            rememberedNamesAt = Date()
        }
        let remembered = rememberedNamesCache.union(speakers.filter { $0.enabled }.map(\.name))
        let presentNames = Set(list.map(\.name))
        for name in remembered.subtracting(presentNames) {
            let kind: RoomSpeaker.Kind = name == frontName ? .front : name == backName ? .back : .extra
            let enabled = preferences.enabled(name: name, primary: kind != .extra)
            list.append(RoomSpeaker(
                id: "unavailable:\(name)", name: name, type: "AirPlay", kind: kind,
                enabled: enabled, relVolume: preferences.volume(name: name),
                gain: preferences.gain(name: name),
                levelCurve: preferences.levelCurve(name: name),
                balanceTrim: preferences.balanceTrim(name: name),
                masterCurve: preferences.masterCurve(name: name),
                health: enabled && phase.isOn ? .trouble : .off,
                available: engineReleased))
        }
        let sorted = list.sorted {
            rank($0.kind) == rank($1.kind) ? $0.name < $1.name : rank($0.kind) < rank($1.kind)
        }
        if sorted != speakers { speakers = sorted }
        for o in outputs {
            if let ms = o.offset_ms { lastSentOffset[o.id] = ms }
        }
        enforceZeroOffsets()
        for o in outputs { engineChannelMix[o.id] = o.channel_mix ?? 0 }
        if let reported = outputs.first?.rear_direct { engineRearDirect = reported }
        if backendEnabled { Task { await ensureChannelMix() } }
    }

    static func surroundPlaysPlainSong(speakers: [RoomSpeaker], surround: Bool, streaming: Bool,
                                       testSound: Bool) -> Bool {
        if !surround || testSound { return true }
        guard streaming else { return false }
        func playing(_ kind: RoomSpeaker.Kind) -> Bool {
            speakers.contains { $0.kind == kind && $0.enabled && ($0.health == .live || $0.health == .trouble) }
        }
        return !(playing(.front) && playing(.back))
    }

    func wantedChannelMix(_ speaker: RoomSpeaker) -> Int {
        switch speaker.kind {
        case .back: 1
        case .front: 2
        case .extra: 0
        }
    }

    func ensureChannelMix() async {
        guard backendEnabled, !engineReleased else { return }
        while let running = channelMixTask { await running.value }
        let task = Task { @MainActor in
            defer { channelMixTask = nil }
            for speaker in speakers where speaker.available {
                let wanted = wantedChannelMix(speaker)
                guard (engineChannelMix[speaker.id] ?? 0) != wanted else { continue }
                do {
                    try await api.setChannelMix(outputID: speaker.id, mix: wanted)
                    engineChannelMix[speaker.id] = wanted
                } catch {
                    dlog("could not set surround mix for \(speaker.name): \(error)")
                }
            }
            let direct = Self.surroundPlaysPlainSong(speakers: speakers, surround: surround,
                                                     streaming: phase == .streaming,
                                                     testSound: isTestSoundPlaying)
            if engineCircle, !circleRunning { await setEngineCircle(false) }
            if engineRearDirect != direct, let id = speakers.first(where: \.available)?.id {
                do {
                    try await api.setRearDirect(direct, outputID: id)
                    engineRearDirect = direct
                } catch {
                    dlog("could not switch surround: \(error)")
                }
            }
        }
        channelMixTask = task
        await task.value
    }


    // MARK: speaker toggles

    func toggleBlockReason(for speaker: RoomSpeaker) -> String? {
        if phase == .starting { return "Wait for the room to connect" }
        if !speaker.available && !speaker.enabled { return "\(speaker.name) is unavailable" }
        if phase.isOn && speaker.available && speaker.enabled &&
            !speakers.contains(where: { $0.id != speaker.id && $0.enabled && $0.available }) {
            return "Stop the room to switch off the last speaker"
        }
        return nil
    }

    func toggle(_ requested: RoomSpeaker) {
        guard let idx = speakers.firstIndex(where: { $0.id == requested.id }) else { return }
        let speaker = speakers[idx]
        guard toggleBlockReason(for: speaker) == nil else { return }
        let enabling = !speaker.enabled
        refusedRooms.remove(speaker.name)
        let alreadyJoined = sessionMembership.contains(name: speaker.name, enabled: false,
                                                       primary: speaker.kind != .extra)
        speakers[idx].enabled = enabling
        preferences.set(enabling, forKey: "dali.on.\(speaker.name)")
        guard phase == .streaming else { return }
        let sp = speakers[idx]
        if enabling && !alreadyJoined {
            guard backendEnabled else {
                speakers[idx].health = .connecting
                scheduleVolumePush()
                return
            }
            sessionMembership.retain(sp.name)
            speakers[idx].health = .connecting
            let generation = streamGeneration
            speakerRecoveryInFlight.insert(sp.id)
            Task { @MainActor in
                defer {
                    if generation == streamGeneration {
                        speakerRecoveryInFlight.remove(sp.id)
                        volumeController.releaseHold(sp.id, session: generation)
                        scheduleVolumePush()
                    }
                }
                do {
                    try await silenceOutput(sp.id)
                    guard streamIsCurrent(generation) else { return }
                    try await api.setSelected(outputID: sp.id, selected: true)
                    guard streamIsCurrent(generation) else { return }
                    let missing = await awaitOutputsReady(ids: [sp.id], timeoutMs: 8_000)
                    guard streamIsCurrent(generation),
                          let current = speakers.firstIndex(where: { $0.id == sp.id }) else { return }
                    if missing.isEmpty { readyOutputIDs.insert(sp.id) }
                    speakers[current].health = !speakers[current].enabled ? .off
                        : missing.isEmpty ? .live : .trouble
                    speakerRecoveryInFlight.remove(sp.id)
                    enforceZeroOffsets(force: true)
                    forceVolumeResync(ids: [sp.id])
                } catch {
                    guard streamIsCurrent(generation),
                          let current = speakers.firstIndex(where: { $0.id == sp.id }) else { return }
                    dlog("Could not join \(sp.name): \(error)")
                    if sp.kind == .extra, error is BeamAPIError {
                        // It answered no, and will again. Say so instead of retrying forever.
                        refusedRooms.insert(sp.name)
                        speakers[current].enabled = false
                        speakers[current].health = .off
                        preferences.set(false, forKey: "dali.on.\(sp.name)")
                    } else { speakers[current].health = speakers[current].enabled ? .trouble : .off }
                }
            }
        } else {
            if !enabling { sessionMembership.retain(sp.name) }
            let ready = readyOutputIDs.contains(sp.id)
            speakers[idx].health = enabling ? (ready ? .live : .connecting) : .off
            if enabling {
                readyStrikes[sp.id] = ready ? 2 : 0
                troubleStrikes[sp.id] = 0
                if !ready {
                    recoveryCooldownUntil[sp.id] = nil
                    recoveryFailCounts[sp.id] = 0
                    if backendEnabled {
                        let generation = streamGeneration
                        Task { @MainActor in
                            while resumeInFlight {
                                guard streamIsCurrent(generation),
                                      speakers.contains(where: { $0.id == sp.id && $0.enabled }) else { return }
                                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                            }
                            guard streamIsCurrent(generation),
                                  let current = speakers.first(where: { $0.id == sp.id }),
                                  current.enabled, current.available, current.health != .live else { return }
                            recoveryCooldownUntil[sp.id] = nil
                            recoveryFailCounts[sp.id] = 0
                            await recoverSpeaker(current)
                        }
                    }
                }
            }
            scheduleVolumePush()
        }
    }

    func sessionSpeakers() -> [RoomSpeaker] {
        speakers.filter {
            $0.available && sessionMembership.contains(name: $0.name, enabled: $0.enabled,
                                                       primary: $0.kind != .extra)
        }
    }

}
