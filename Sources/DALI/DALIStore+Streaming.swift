import AVFoundation
import CoreWLAN
import Foundation
import Network
import Observation
import SwiftUI
import SystemConfiguration

@MainActor
extension DALIStore {
    // MARK: flight recorder
    var refill: RefillController { timingController.refill }
    var driftFreeze: String { timingController.hold }

    nonisolated static let flightLogURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DALI/dali-flight.log")

    /// One line per second while streaming, so an audio glitch can be traced afterwards.
    nonisolated static func flog(_ s: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(s)\n"
        appendLog(line, to: flightLogURL, maxBytes: 16 * 1024 * 1024)
    }

    func startFlightRecorder() {
        guard backendEnabled else { return }
        flightTask?.cancel()
        lastFlight = nil; lastFlightFlags = ""
        aiSessionID = String(UUID().uuidString.prefix(8)).lowercased()
        lastStatsLogAt = Date(); lastDropped = capture.stats.dropped
        flightApiBackoffUntil = .distantPast
        resetDriftAnchors()
        backlogMonitor = LatencyBacklogMonitor()
        let generation = streamGeneration
        flightTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.streamIsCurrent(generation) else { return }
                await self.recordFlight()
            }
        }
    }

    func sessionSpeakerSummary() -> String {
        speakers.filter { $0.enabled }.map { "\($0.name)" }.joined(separator: "+")
    }

    func recordFlight() async {
        let generation = streamGeneration
        let f = capture.readMetrics()
        let previous = lastFlight
        lastFlight = f
        let controlBusy = resumeInFlight || !speakerRecoveryInFlight.isEmpty || pushInFlight
        let busy = controlBusy || Date() < flightApiBackoffUntil
        let began = ContinuousClock.now
        let ps = busy ? nil : try? await api.playerState()
        let elapsed = began.duration(to: .now).components
        let queryMs = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        guard streamIsCurrent(generation) else { return }
        if !busy, ps == nil { flightApiBackoffUntil = Date().addingTimeInterval(6) }
        let written = f.written + max(0, capture.totalWritten - f.written) / 2
        let sample = RoomTimingController.Sample(
            dt: f.intervalSec, written: written, pending: f.pending,
            produced: f.outBytes + f.silenceBytes, silence: f.silenceBytes,
            dropped: max(0, f.dropped - (previous?.dropped ?? f.dropped)),
            discontinuity: f.tapRebuilds > 0 || f.recoveries > 0 || f.tapOverruns > 0,
            converterChanged: f.convRebuilds > 0, maximumGapMs: f.maxGapMs,
            player: ps?.state, progressMs: ps?.item_progress_ms, queryMs: queryMs,
            controlBusy: controlBusy || Date().timeIntervalSince(lastVolumeWriteAt) < 15)
        let target = Double(config.startBufferMs) / 1_000
        let result = timingController.update(sample, target: target)
        capture.setTargetRatio(result.ratio)
        let lowBuffer = result.fill.map { $0 < min(0.5, target * 0.6) } ?? false
        if lowBuffer || (!busy && (ps == nil || queryMs > 250)) {
            audioFirstUntil = .now.advanced(by: .seconds(6))
        }
        let deferBackgroundWork = ContinuousClock.now < audioFirstUntil
        let nowPlaying = NowPlayingMonitor.shared
        if nowPlaying.defersBackgroundWork != deferBackgroundWork {
            nowPlaying.defersBackgroundWork = deferBackgroundWork
        }
        if !playerMode, !resumeInFlight,
           backlogMonitor.update(dt: f.intervalSec, pendingBytes: f.pending,
                                 playing: busy ? nil : ps.map { $0.state == "play" }) {
            let queued = String(format: "%.2f", Double(f.pending) / LatencyBacklogMonitor.bytesPerSecond)
            dlog("room stuck behind the Mac: \(queued)s queued behind a full engine buffer -> replaying the pipe")
            Task { [weak self] in
                guard let self, self.streamIsCurrent(generation) else { return }
                await self.resumePlaybackOnce(reason: "latency backlog")
            }
        }
        let flags = [sample.dropped > 0 ? "DROP" : nil,
                     sample.discontinuity ? "CAPTURE_RESET" : nil,
                     f.maxGapMs > 120 ? "CAPTURE_GAP" : nil,
                     !busy && ps == nil ? "APIHANG" : nil,
                     speakers.contains { $0.enabled && $0.health == .trouble } ? "SPEAKER_OUT" : nil]
            .compactMap { $0 }.joined(separator: " ")
        if flags != lastFlightFlags {
            lastFlightFlags = flags
        }
        let macMaster = roomMaster.map { String(format: "%.4f", $0) } ?? "independent"
        let muteSource = roomMaster == 0 ? "mac" : roomMutedByCut && !isTestSoundPlaying ? "cut" : "none"
        let links = speakers.filter(\.enabled).map {
            let accepted = volumeController.applied[$0.id].map(String.init) ?? "unknown"
            return "\($0.name)[\($0.health) ref=\(effectiveVolume($0)) accepted=\(accepted)]"
        }.joined(separator: " ")
        let fill = result.fill.map { String(format: "%.3f", $0) } ?? "unknown"
        Self.flog("v2 fill_estimate=\(fill)s hold=\(result.hold) refill=\(refill.label) ratio=\(result.ratio) gain=\(captureMasterGain) master=\(macMaster) mute=\(muteSource) source_dbfs=\(f.signalSamples > 0 ? String(format: "%.1f", f.sourceRMSDBFS) : "unknown") output_dbfs=\(f.signalSamples > 0 ? String(format: "%.1f", f.outputRMSDBFS) : "unknown") signal_samples=\(f.signalSamples) pending=\(f.pending) dropped=\(f.dropped) maxgap=\(Int(f.maxGapMs))ms api=\(queryMs)ms \(links) \(flags)")
        applyRoomDelay()
        syncBeacon.publish(streaming: true, delaySeconds: roomDelaySec)
        checkPacketLoss()
    }

    func applyRoomDelay() {
        // The engine makes up for its Surround analysis window itself, so the
        // delay is the same with Surround on or off.
        let next = RoomDelayPolicy.seconds(startBufferMs: config.startBufferMs, trimMs: delayTrimMs)
        guard next != roomDelaySec else { return }
        roomDelaySec = next
        if phase == .streaming { syncBeacon.publish(streaming: true, delaySeconds: next) }
    }

    static let visualLeadSec = 0.05

    func startLevelLoop() {
        levelTask?.cancel()
        let generation = streamGeneration
        levelTask = Task {
            var tick = 0
            var lastSample: Date?
            var audibleAt = Date()
            while streamIsCurrent(generation) {
                tick += 1
                guard visualsVisible else {
                    if lastSample != nil { levelDelayLine.clear(); lastSample = nil }
                    reviewCutCredibility()
                    logCaptureStats()
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let now = Date()
                let r = capture.readLevels()
                if let capturedAt = r.at, capturedAt != lastSample {
                    lastSample = capturedAt
                    levelDelayLine.append(RoomLevelSample(at: capturedAt, level: r.level,
                                                           bass: r.bass, treble: r.treble, mid: r.mid,
                                                           spectrum: r.spectrum, beats: r.beats, beatAt: r.beatAt))
                }
                let newest = levelDelayLine.latestDue(at: now, delay: max(0, roomDelaySec - Self.visualLeadSec))
                if let s = newest, ContinuousClock.now >= audioFirstUntil || tick.isMultiple(of: 3) {
                    if audioLevel != s.level { audioLevel = s.level }
                    if bassLevel != s.bass { bassLevel = s.bass }
                    if trebleLevel != s.treble { trebleLevel = s.treble }
                    if midLevel != s.mid { midLevel = s.mid }
                    if spectrum != s.spectrum { spectrum = s.spectrum }
                    if s.beats != beatCount {
                        beatPlayedAt = s.beatAt?.addingTimeInterval(max(0, roomDelaySec - Self.visualLeadSec))
                        beatCount = s.beats
                    }
                }
                if audioLevel > 0.02 || (spectrum.max() ?? 0) > 0.02 { audibleAt = now }
                let quiet = now.timeIntervalSince(audibleAt) > 2
                if roomIsQuiet != quiet { roomIsQuiet = quiet }
                if tick.isMultiple(of: 2) { reviewCutCredibility() }
                logCaptureStats()
                // The room plays most of a second behind, so a slower look
                // through silence still catches the first note in time.
                try? await Task.sleep(for: .milliseconds(quiet ? 100 : 32))
            }
            guard generation == streamGeneration || phase != .streaming else { return }
            roomIsQuiet = false
            audioLevel = 0
            bassLevel = 0
            trebleLevel = 0
            midLevel = 0
            spectrum = []
            beatPlayedAt = nil
            levelDelayLine.clear()
        }
    }


    func rebuildTapSerialized(generation: Int) async -> Bool? {
        while captureRebuildGeneration == generation {
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard phase == .streaming, streamGeneration == generation else { return nil }
        }
        guard phase == .streaming, streamGeneration == generation else { return nil }
        captureRebuildGeneration = generation
        defer { if captureRebuildGeneration == generation { captureRebuildGeneration = nil } }
        let fifo = config.pipePath.path
        let src = source.tapSource
        let cap = capture
        let captureSession = cap.sessionID
        guard cap.isRunning else { return false }
        return await cap.rebuildAsync(fifoPath: fifo, muteLocal: true, source: src,
                                      expectedSession: captureSession)
    }

    func rebuildStarvedCapture(expectedGeneration: Int) {
        guard phase == .streaming,
              streamGeneration == expectedGeneration,
              capture.callbackExpectation.secondsMissingExpectedBuffer > 10,
              !captureWatchdogInFlight else { return }
        captureWatchdogInFlight = true
        let cap = capture

        Task { @MainActor [weak self] in
            guard let self,
                  let rebuilt = await self.rebuildTapSerialized(generation: expectedGeneration),
                  self.streamGeneration == expectedGeneration,
                  self.phase == .streaming else { return }

            guard rebuilt else {
                await self.failCaptureRecovery(expectedGeneration: expectedGeneration,
                                               reason: "tap rebuild failed")
                return
            }

            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard self.streamGeneration == expectedGeneration,
                  self.phase == .streaming else { return }

            let silenceAfterRebuild = cap.secondsSinceLastBuffer
            if self.acknowledgeCaptureRecovery(within: 2) {
                self.captureWatchdogInFlight = false
                self.dlog("tap callbacks recovered after rebuild")
                return
            }

            let expectation = cap.callbackExpectation
            if expectation.sourceIsInactive || expectation.secondsMissingExpectedBuffer <= 2 {
                self.captureWatchdogInFlight = false
                self.dlog("tap waiting for source audio before callback recovery")
                return
            }

            self.dlog(String(format: "tap still has no callbacks %.0fs after rebuild", silenceAfterRebuild))
            if self.claimCaptureRecoveryRestart() {
                await self.restartStreamForCaptureRecovery(expectedGeneration: expectedGeneration)
            } else {
                await self.failCaptureRecovery(expectedGeneration: expectedGeneration,
                                               reason: "capture stayed silent after restart")
            }
        }
    }

    func stopCaptureOffMain() async {
        capture.stop()
    }

    func restartStreamForCaptureRecovery(expectedGeneration: Int) async {
        guard phase == .streaming, streamGeneration == expectedGeneration,
              captureWatchdogInFlight else { return }
        dlog("capture stayed silent after tap rebuild -> restarting room stream")
        stopStream()
        captureStallRestartUsed = true
        startStream(reason: "capture recovery")
    }

    func failCaptureRecovery(expectedGeneration: Int, reason: String) async {
        guard phase == .streaming, streamGeneration == expectedGeneration else { return }
        dlog("capture recovery gave up: \(reason)")
        stopStream()
        phase = .error("Mac audio capture stopped.")
    }


    var front: RoomSpeaker? { speakers.first { $0.kind == .front } }
    var back: RoomSpeaker?  { speakers.first { $0.kind == .back } }
    var extras: [RoomSpeaker] { speakers.filter { $0.kind == .extra } }
    var liveCount: Int { speakers.filter { $0.enabled }.count }

    func setPlacement(_ kind: RoomSpeaker.Kind, for speaker: RoomSpeaker?) {
        guard kind != .extra else { return }
        let name = speaker?.name ?? ""
        let (oldFront, oldBack) = (frontName, backName)
        for current in speakers {
            preferences.set(current.enabled, forKey: "dali.on.\(current.name)")
        }
        if kind == .front {
            frontName = name
            if !name.isEmpty, backName == name { backName = "" }
        } else {
            backName = name
            if !name.isEmpty, frontName == name { frontName = "" }
        }
        preferences.set(frontName, forKey: "dali.frontName")
        preferences.set(backName, forKey: "dali.backName")
        for i in speakers.indices {
            speakers[i].kind = speakers[i].name == frontName ? .front
                : speakers[i].name == backName ? .back : .extra
        }
        if backendEnabled, phase.isOn,
           Self.placementChangesMix(names: speakers.map(\.name),
                                    before: (oldFront, oldBack), after: (frontName, backName)) {
            restartForPlacement()
        }
    }


    // MARK: the big switch



    func settleAfterTeardown(gen: Int) async {
        let minSettle = 2.5, maxWait = 6.0
        let sinceTeardown = Date().timeIntervalSince(lastTeardownAt)
        let sinceEngine = Date().timeIntervalSince(lastEngineStartAt)
        let floor = max(sinceTeardown < 30 ? minSettle - sinceTeardown : 0,
                        sinceEngine < 30 ? 3.0 - sinceEngine : 0)
        if floor > 0 { try? await Task.sleep(nanoseconds: UInt64(floor * 1_000_000_000)) }
        guard sinceTeardown < 30 else { return }
        let names = Set(sessionSpeakers().map(\.name))
        let deadline = Date().addingTimeInterval(maxWait)
        while Date() < deadline, phase == .starting, gen == streamGeneration {
            guard let outs = try? await api.outputs() else { break }
            let busy = outs.filter { names.contains($0.name) && ($0.streaming == true || $0.connected == true) }
            if busy.isEmpty { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if phase == .starting, gen == streamGeneration {
            dlog("start settle: previous session still reported after \(Int(maxWait)) s; proceeding")
        }
    }

    func toggleStream() {
        phase.isOn ? stopStream() : startStream()
    }

    func retryAfterError() {
        guard case .error = phase else { return }
        phase = .idle
        dlog("retry after error")
        switch mode {
        case .mirror: startStream(reason: "retry after error")
        case .player: shuffleAll()
        }
    }

    func startStream(reason: String = "user") {
        guard backendEnabled else { return }
        guard !engineReleased else {
            dlog("start ignored (\(reason)): the engine is released to the Apple AirPlay sender")
            return
        }
        guard !phase.isOn else {
            dlog("start ignored (\(reason)): already \(phase == .streaming ? "streaming" : "starting")")
            return
        }
        resolveSavedSource()
        let sessionSource = source
        let precedingTeardown = teardownTask
        let requestedAt = Date()
        dlog("start requested (\(reason))")
        sessionMembership.reset()
        streamGeneration += 1
        let gen = streamGeneration
        phase = .starting
        resetCutState()
        speakerRecoveryInFlight.removeAll()
        recoveryCooldownUntil.removeAll()
        recoveryFailCounts.removeAll()
        networkSettleTask?.cancel(); networkSettleTask = nil
        let dependencies = RoomSessionController.Dependencies(
            prepare: { context in
                while self.engineRestartInFlight {
                    try context.check()
                    try await Task.sleep(for: .milliseconds(250))
                }
                let wanted = Self.savedStartBufferMs()
                if wanted > self.config.startBufferMs, !self.engineReleased {
                    self.dlog("raising the buffer \(self.config.startBufferMs) -> \(wanted) ms: restarting the engine first")
                    self.config = OwnToneConfig(rootDir: self.config.rootDir, startBufferMs: wanted)
                    await self.supervisor.updateConfig(self.config)
                    await self.supervisor.setResumePlayback(false)
                    try? await self.api.stop()
                    try? await self.supervisor.restart()
                    self.lastEngineStartAt = Date()
                    self.applyRoomDelay()
                    try context.check()
                }
                if await !self.api.isUp() {
                    try await self.supervisor.start()
                    self.lastEngineStartAt = Date()
                }
                try context.check()
                let ptpAvailable = await self.supervisor.ptpAvailable
                try context.check()
                self.ptpDegraded = !ptpAvailable
                await precedingTeardown?.value
                try context.check()
                await self.refreshSpeakers()
                try context.check()
                if Date().timeIntervalSince(self.lastEngineStartAt) < 30 {
                    for _ in 0..<8 {
                        guard self.speakers.contains(where: { $0.enabled && !$0.available }) else { break }
                        try await Task.sleep(for: .milliseconds(750))
                        try context.check()
                        await self.refreshSpeakers()
                        try context.check()
                    }
                }
                await self.ensureChannelMix()
                try context.check()
                let chosen = self.sessionSpeakers()
                guard chosen.contains(where: \.enabled) else {
                    throw BeamAPIError(what: self.speakers.contains(where: \.enabled)
                        ? "Your selected speakers are unavailable. Check their power and Wi-Fi."
                        : "Choose at least one speaker in Room settings.")
                }
                for speaker in chosen { self.sessionMembership.retain(speaker.name) }
                self.markHealth(of: chosen.map(\.id), .connecting)
                self.updateVolumeIntent()
                return RoomSessionController.Plan(speakers: chosen.map {
                    RoomSessionController.Speaker(id: $0.id, name: $0.name)
                }, allowsCaptureReset: sessionSource != .spotify)
            },
            isCurrent: { self.phase == .starting && self.streamGeneration == gen },
            settle: { context in
                await self.settleAfterTeardown(gen: gen)
                try context.check()
            },
            setOutputs: { try await self.api.setOutputs(ids: $0) },
            setSelected: { try await self.api.setSelected(outputID: $0, selected: $1) },
            outputs: { try await self.api.outputs() },
            silenceOutputs: { ids in
                for id in ids { try await self.silenceOutput(id) }
            },
            startCapture: { context in
                guard await self.stopSpotify() else {
                    throw BeamAPIError(what: "The previous Spotify audio producer did not exit. Retry after it has stopped.")
                }
                try context.check()
                if sessionSource == .spotify {
                    try await self.startSpotifyIfNeeded(context: context)
                    try context.check()
                    let direct = await self.spotifySupervisor.isLibrespotAvailable
                    try context.check()
                    if direct { return }
                }
                self.applyMasterGain()
                try context.check()
                try await self.capture.startAsync(fifoPath: self.config.pipePath.path,
                                                  muteLocal: true, source: sessionSource.tapSource)
                try context.check()
            },
            stopCapture: { self.capture.stop() },
            stopPlayback: { try await self.api.stop() },
            setResumePlayback: { await self.supervisor.setResumePlayback($0) },
            isPlaying: { try await self.api.playerState().state == "play" },
            rescan: { try await self.api.rescan() },
            pipeTrackURI: { try await self.api.pipeTrackURI(named: "beam.pipe") },
            playPipe: { try await self.api.playPipe(uri: $0) },
            didTearDown: { self.lastTeardownAt = Date() },
            event: { self.noteStartupRecovery($0) }
        )
        Task { @MainActor in
            guard phase == .starting, gen == streamGeneration else { return }
            do {
                guard let result = try await roomSession.start(using: dependencies),
                      phase == .starting, gen == streamGeneration else { return }
                readyOutputIDs = result.readyIDs
                markHealth(of: result.plan.ids, .live)
                markHealth(of: Array(result.missing), .trouble)
                if !result.missing.isEmpty {
                    dlog("room started with \(result.missing.count) speaker(s) waiting to reconnect")
                }
                resetOffsetCache()
                enforceZeroOffsets(force: true)
                phase = .streaming
                startHealthLoop(); startLevelLoop(); startFlightRecorder()
                let readyMs = StartupTiming.milliseconds(from: requestedAt)
                dlog("stream live \(StartupTiming.label(milliseconds: readyMs)) after start (\(reason)); \(result.readyIDs.count) of \(result.plan.ids.count) speaker(s) up")
                await fadeIn()
            } catch let error as ProcessTap.TapError {
                guard gen == streamGeneration else { return }
                noteStartFailure(error, after: requestedAt, reason: reason)
                markHealth(of: sessionSpeakers().map(\.id), .off)
                phase = .error(Self.captureFailureMessage(stage: error.stage, status: error.status))
            } catch {
                guard gen == streamGeneration else { return }
                noteStartFailure(error, after: requestedAt, reason: reason)
                markHealth(of: sessionSpeakers().map(\.id), .off)
                phase = .error("Could not start the stream.\n\(error.localizedDescription)")
            }
        }
    }

    static func captureFailureMessage(stage: String, status: OSStatus) -> String {
        if stage == "create tap" || status == kAudioDevicePermissionsError {
            return "Couldn’t capture Mac audio. Check DALI’s System Audio Recording permission."
        }
        if stage.hasPrefix("translate pid") || stage == "own process not an audio client" {
            return "The selected app isn’t sending audio. Start it or choose All audio."
        }
        if stage == "unsupported tap format" || stage == "read tap format" {
            return "DALI couldn’t read this audio format. Check the Mac’s sound output."
        }
        return "The audio device didn’t start. Check the Mac’s sound output and try again."
    }

    func noteStartFailure(_ error: Error, after requestedAt: Date, reason: String) {
        let ms = StartupTiming.milliseconds(from: requestedAt)
        dlog("start failed after \(StartupTiming.label(milliseconds: ms)) (\(reason)): \(error.localizedDescription)")
    }

    func noteStartupRecovery(_ event: RoomSessionController.Event) {
        let names = event.missingIDs.map { id in speakers.first { $0.id == id }?.name ?? id }
        dlog("startup recovery \(event.step): not ready yet: \(names.joined(separator: ", "))")
    }


    func enqueueSessionTeardown() {
        lastTeardownAt = Date()
        capture.stop()
        let sessionCleanup = roomSession.invalidateAndStop()
        let previousTeardown = teardownTask
        teardownTask = Task {
            await previousTeardown?.value
            await sessionCleanup.value
            await stopSpotify()
            try? await api.stop()
            try? await api.setOutputs(ids: [])
            await supervisor.setResumePlayback(false)
        }
    }

    func stopStream() {
        cancelPendingWake()
        cancelSpeakerTest()
        guard backendEnabled else { phase = .idle; return }
        lastTeardownAt = Date()
        streamGeneration += 1
        _ = api.invalidateSession()
        captureWatchdogInFlight = false
        captureStallRestartUsed = false
        healthTask?.cancel()
        levelTask?.cancel()
        flightTask?.cancel()
        speakerRecoveryInFlight.removeAll()
        recoveryCooldownUntil.removeAll()
        recoveryFailCounts.removeAll()
        fading = false
        audioLevel = 0
        resetCutState()
        networkSettleTask?.cancel(); networkSettleTask = nil
        capture.stop()
        for i in speakers.indices { speakers[i].health = .off }
        dlog("stream stopped by user")
        phase = .idle
        aiHealth(["phase": "idle", "status": "stopped"])
    }

    // MARK: Spotify Connect
    func startSpotifyIfNeeded(context: RoomSessionController.Context) async throws {
        try context.check()
        dlog("Spotify Connect starting")
        try await spotifySupervisor.start()
        try context.check()
        if await spotifySupervisor.state == .running {
            try context.check()
            dlog("Spotify Connect ready")
        }
    }

    @discardableResult
    func stopSpotify() async -> Bool {
        let stopped = await spotifySupervisor.stopConfirmed()
        dlog(stopped ? "Spotify Connect stopped" : "Spotify producer shutdown not confirmed")
        return stopped
    }

    func markHealth(of ids: [String], _ h: RoomSpeaker.Health) {
        for i in speakers.indices where ids.contains(speakers[i].id) {
            speakers[i].health = h
        }
    }

    // MARK: player model (sourced audio -> both rooms, no capture)

    enum RoomMode: String, Hashable { case mirror, player }
    var playerMode: Bool { mode == .player }

    func loadLibrary() async {
        guard backendEnabled else { return }
        guard !Self.isPreview else { return }
        guard await api.isUp() else { return }
        library = (try? await api.albums()) ?? []
    }

    func bigButtonTapped() {
        switch mode {
        case .mirror:
            toggleStream()   // capture system audio (Chrome and everything)
        case .player:
            switch phase {
            case .idle:      shuffleAll()
            case .streaming: togglePlayPause()
            case .starting: stopPlayback()
            case .error: break
            }
        }
    }

    func shuffleAll() {
        playToRoom { try await $0.playExpression("media_kind is music", shuffle: true) }
    }

    func play(_ album: LibraryAlbum) {
        playToRoom { try await $0.playUris(album.uri) }
    }

    func prepareRoom(current: @MainActor () -> Bool) async -> Bool {
        guard current() else { return false }
        if await !api.isUp() {
            guard current() else { return false }
            try? await supervisor.start()
        }
        guard current() else { return false }
        await refreshSpeakers()
        guard current() else { return false }
        await ensureChannelMix()
        guard current() else { return false }
        let chosen = sessionSpeakers()
        guard chosen.contains(where: \.enabled) else {
            phase = .error("Choose an available speaker in Settings → Room.")
            return false
        }
        for speaker in chosen { sessionMembership.retain(speaker.name) }
        markHealth(of: chosen.map(\.id), .connecting)
        updateVolumeIntent()
        return current()
    }

    func playToRoom(_ start: @escaping (BeamAPI) async throws -> Void) {
        guard backendEnabled, playerMode else { return }
        guard !startingPlayback else { return }
        streamGeneration += 1
        playerCommandGeneration += 1
        let command = playerCommandGeneration
        let stream = streamGeneration
        let precedingTeardown = teardownTask
        startingPlayback = true
        phase = .starting
        Task {
            defer { if command == playerCommandGeneration { startingPlayback = false } }
            @MainActor func current() -> Bool {
                playerMode && command == playerCommandGeneration && stream == streamGeneration && phase == .starting
            }
            guard current() else { return }
            await precedingTeardown?.value
            guard current() else { return }
            let producerStopped = await stopSpotify()
            guard current() else { return }
            guard producerStopped else {
                phase = .error("The previous Spotify audio producer did not exit. Retry after it has stopped.")
                return
            }
            guard await prepareRoom(current: current), current() else { return }
            await settleAfterTeardown(gen: stream)
            guard current() else { return }
            do {
                let ids = sessionSpeakers().map(\.id)
                try await api.setOutputs(ids: ids)
                guard current() else { return }
                for id in ids {
                    try await silenceOutput(id)
                    guard current() else { return }
                }
                try await start(api)
            }
            catch {
                guard current() else { return }
                markHealth(of: sessionSpeakers().map(\.id), .off)
                phase = .error("Could not start playback.\n\(error)")
                return
            }
            guard current() else { return }
            do { try await api.setOutputs(ids: sessionSpeakers().map(\.id)) }
            catch {
                guard current() else { return }
                phase = .error("Could not select the room speakers.\n\(error.localizedDescription)")
                return
            }
            guard current() else { return }
            let ids = Set(sessionSpeakers().map(\.id))
            let missing = await awaitOutputsReady(ids: ids, timeoutMs: 8_000)
            guard current() else { return }
            guard missing.count < ids.count else {
                markHealth(of: Array(missing), .trouble)
                phase = .error("The room's speakers did not connect.")
                return
            }
            hasQueue = true
            isPlaying = true
            phase = .streaming
            markHealth(of: Array(ids.subtracting(missing)), .live)
            markHealth(of: Array(missing), .trouble)
            dlog("player: started -> \(sessionSpeakers().map(\.name).joined(separator: ", "))")
            startHealthLoop()
            startNowPlayingLoop()
            await fadeIn()
        }
    }

    func togglePlayPause() {
        if !hasQueue { shuffleAll(); return }
        issuePlayerPlaybackCommand(shouldPlay: !isPlaying)
    }

    func issuePlayerPlaybackCommand(shouldPlay: Bool) {
        playerCommandGeneration += 1
        let command = playerCommandGeneration
        let previous = isPlaying
        let stream = streamGeneration
        nowTask?.cancel(); nowTask = nil
        isPlaying = shouldPlay
        if !shouldPlay {
            audioLevel = 0; bassLevel = 0; trebleLevel = 0; midLevel = 0; spectrum = []
        }
        Task { @MainActor in
            guard playerMode, command == playerCommandGeneration,
                  stream == streamGeneration, phase == .streaming else { return }
            do {
                if shouldPlay { try await api.play() }
                else { try await api.pause() }
                guard command == playerCommandGeneration,
                      stream == streamGeneration,
                      phase == .streaming else { return }
                if shouldPlay { startNowPlayingLoop() }
            } catch {
                guard command == playerCommandGeneration,
                      stream == streamGeneration,
                      phase == .streaming else { return }
                isPlaying = previous
                startNowPlayingLoop()
                dlog("player \(shouldPlay ? "resume" : "pause") failed: \(error)")
            }
        }
    }

    func next()     { Task { try? await api.next() } }
    func previous() { Task { try? await api.previous() } }

    func stopPlayback() {
        cancelPendingWake()
        guard backendEnabled else { phase = .idle; return }
        streamGeneration += 1
        playerCommandGeneration += 1
        _ = api.invalidateSession()
        startingPlayback = false
        nowTask?.cancel(); nowTask = nil
        healthTask?.cancel()
        networkSettleTask?.cancel(); networkSettleTask = nil
        fading = false
        resetCutState()
        isPlaying = false; hasQueue = false; phase = .idle
        nowTitle = ""; nowArtist = ""; nowProgress = 0; audioLevel = 0
        for i in speakers.indices { speakers[i].health = .off }
        dlog("player: stopped by user")
        aiHealth(["phase": "idle", "status": "stopped", "mode": "player"])
    }

    func startNowPlayingLoop() {
        nowTask?.cancel()
        nowTask = Task {
            var metaItemID: Int?
            var metaLengthMs: Int?
            while !Task.isCancelled && phase == .streaming {
                if let ps = try? await api.playerState(), !Task.isCancelled {
                    let playing = (ps.state == "play")
                    if isPlaying != playing { isPlaying = playing }
                    if let itemID = ps.item_id, itemID != metaItemID,
                       let items = try? await api.queue(), !Task.isCancelled,
                       let cur = items.first(where: { $0.id == itemID }) {
                        metaItemID = itemID
                        metaLengthMs = cur.length_ms
                        nowTitle = cur.title ?? ""
                        nowArtist = cur.artist ?? ""
                    }
                    if let len = ps.item_length_ms ?? metaLengthMs, len > 0,
                       let p = ps.item_progress_ms {
                        let progress = min(1, max(0, Double(p) / Double(len)))
                        if progress != nowProgress { nowProgress = progress }
                    }
                }
                let a = isPlaying ? 0.5 : 0, b = isPlaying ? 0.4 : 0, t = isPlaying ? 0.3 : 0
                if audioLevel != a { audioLevel = a }
                if bassLevel != b { bassLevel = b }
                if trebleLevel != t { trebleLevel = t }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            audioLevel = 0; bassLevel = 0; trebleLevel = 0; midLevel = 0; spectrum = []
        }
    }


    // MARK: wedge recovery

    func resetDriftAnchors() {
        timingController.reset()
        capture.setTargetRatio(1)
    }

    func forceRespawn(_ reason: String) async {
        let now = Date()
        respawnTimes = respawnTimes.filter { now.timeIntervalSince($0) < 600 }
        guard respawnTimes.count < 4 else {
            abortWithError("The audio engine keeps freezing.",
                           event: "engine_respawn_gave_up")
            return
        }
        respawnTimes.append(now)
        dlog("force respawn: \(reason)")
        apiDeadStrikes = 0; apiDeadSince = nil; notPlayStrikes = 0
        progressStallStrikes = 0; lastProgressMs = nil
        resetDriftAnchors()
        markHealth(of: speakers.filter(\.enabled).map(\.id), .connecting)
        let generation = streamGeneration
        let resumeFlag = await supervisor.resumePlaybackOnRestart
        guard streamIsCurrent(generation) else { return }
        await supervisor.setResumePlayback(false)
        defer {
            Task { @MainActor [weak self] in
                guard let self, generation == self.streamGeneration else { return }
                await self.supervisor.setResumePlayback(resumeFlag)
            }
        }
        guard streamIsCurrent(generation) else { return }
        await supervisor.killForRespawn()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let deadline = Date().addingTimeInterval(30)
        var engineBack = false
        while Date() < deadline, streamIsCurrent(generation) {
            let s = await supervisor.state
            if s == .running, await api.isUp() { engineBack = true; break }
            if case .failed = s {
                guard streamIsCurrent(generation) else { return }
                try? await supervisor.restart(resettingBudgets: false)
                guard streamIsCurrent(generation) else { return }
                engineBack = await supervisor.state == .running
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard engineBack, streamIsCurrent(generation) else { return }
        dlog("engine back after respawn -> resuming session")
        await refreshSpeakers()
        guard streamIsCurrent(generation) else { return }
        resetOffsetCache()
        enforceZeroOffsets(force: true)
        resumeFailStreak = 0; resumeCooldownUntil = .distantPast
        await resumePlaybackOnce(reason: "engine respawned")
    }

    static func shouldRejoinOutput(troubleReadings: Int, readyNow: Bool) -> Bool {
        troubleReadings >= 2 && !readyNow
    }

    // MARK: health loop (websocket-lite: poll while streaming)

    func noteEngineAPIFailure(_ endpoint: String) async {
        apiDeadStrikes += 1
        dlog("\(endpoint) query failed (\(apiDeadStrikes)) -> engine unreachable")
        if apiDeadStrikes == 1 {
        }
        markHealth(of: speakers.filter(\.enabled).map(\.id), .connecting)
        let now = Date()
        if apiDeadSince == nil { apiDeadSince = now }
        let deadFor = now.timeIntervalSince(apiDeadSince ?? now)
        let settling = now.timeIntervalSince(lastNetworkChangeAt) < 20
            || now.timeIntervalSince(lastRecoveryActivityAt) < 20
            || resumeInFlight || !speakerRecoveryInFlight.isEmpty
        let needStrikes = settling ? 4 : 3
        let needDeadSec: TimeInterval = settling ? 60 : 45
        if apiDeadStrikes >= needStrikes, deadFor >= needDeadSec {
            await forceRespawn(String(format: "HTTP API dead x%d over %.0fs (last: %@) while process alive",
                                      apiDeadStrikes, deadFor, endpoint))
        }
    }

    func startHealthLoop() {
        healthTask?.cancel()
        apiDeadStrikes = 0; apiDeadSince = nil; notPlayStrikes = 0
        progressStallStrikes = 0; lastProgressMs = nil
        readyStrikes.removeAll()
        troubleStrikes.removeAll()
        speakerRecoveryInFlight.removeAll()
        recoveryCooldownUntil.removeAll()
        recoveryFailCounts.removeAll()
        healthPollDeferrals = 0
        lastWriteReportAt = Date(); lastWriteReportTotal = api.totalWrites
        resumeFailStreak = 0; resumeCooldownUntil = .distantPast
        healthTask = Task {
            while !Task.isCancelled && phase == .streaming {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled, phase == .streaming else { break }
                if case .app(let pid, _) = source, kill(pid, 0) != 0 {
                    dlog("source app pid \(pid) gone -> All audio")
                    source = .system
                }

                let starvedSec = capture.callbackExpectation.secondsMissingExpectedBuffer
                acknowledgeCaptureRecovery(within: 1)
                if capture.isRunning && starvedSec > 10 && !captureWatchdogInFlight {
                    dlog(String(format: "tap: no buffers for %.0fs -> rebuilding tap", starvedSec))
                    rebuildStarvedCapture(expectedGeneration: streamGeneration)
                }

                if resumeInFlight { continue }
                reportEngineWrites()
                if (pushInFlight || Date().timeIntervalSince(lastVolumeWriteAt) < 2),
                   healthPollDeferrals < 2 {
                    healthPollDeferrals += 1
                    continue
                }
                healthPollDeferrals = 0
                let volumeToken = volumeController.observationToken
                guard let st = try? await api.playerState() else {
                    guard !Task.isCancelled else { break }
                    await noteEngineAPIFailure("player")
                    continue
                }
                let intendPlaying = !playerMode || isPlaying
                if st.state != "play" && intendPlaying {
                    notPlayStrikes += 1
                    progressStallStrikes = 0; lastProgressMs = nil
                    if notPlayStrikes >= 2, Date() >= resumeCooldownUntil {
                        notPlayStrikes = 0
                        dlog("player '\(st.state)' x2 while streaming -> resuming")
                        await resumePlaybackOnce(reason: "player not playing")
                        continue
                    }
                } else {
                    notPlayStrikes = 0
                    if intendPlaying, st.state == "play", let p = st.item_progress_ms {
                        if let last = lastProgressMs, p <= last {
                            progressStallStrikes += 1
                        } else {
                            progressStallStrikes = 0
                        }
                        lastProgressMs = p
                        if progressStallStrikes >= 4 {
                            await forceRespawn("playback clock frozen at \(p)ms (no advance x4 ~12s) while playing")
                            continue
                        }
                    } else {
                        progressStallStrikes = 0; lastProgressMs = nil
                    }
                }
                guard let outs = try? await api.outputs() else {
                    guard !Task.isCancelled else { break }
                    await noteEngineAPIFailure("outputs")
                    continue
                }
                guard !Task.isCancelled, phase == .streaming else { break }
                apiDeadStrikes = 0; apiDeadSince = nil
                applyDiscoveredSpeakers(outs)

                for i in speakers.indices where speakers[i].enabled {
                    guard speakers[i].available else { continue }
                    let id = speakers[i].id
                    let ok = outputIsReady(outs.first(where: { $0.id == id }))
                    if ok {
                        troubleStrikes[id] = 0
                        let ready = (readyStrikes[id] ?? 0) + 1
                        readyStrikes[id] = ready
                        let wasDown = speakers[i].health == .trouble
                            || speakers[i].health == .connecting
                        if wasDown {
                            if ready >= 2 {
                                speakers[i].health = .live
                                forceVolumeResync(ids: [id])
                            }
                        } else if speakers[i].health != .live {
                            speakers[i].health = .live
                        }
                    } else {
                        readyStrikes[id] = 0
                        let strikes = (troubleStrikes[id] ?? 0) + 1
                        troubleStrikes[id] = strikes
                        if strikes >= 2 {
                            if speakers[i].health != .trouble {
                                let others = speakers.filter { $0.id != id && $0.enabled && $0.health != .live }.map(\.name)
                                let netAge = Int(Date().timeIntervalSince(lastNetworkChangeAt))
                                dlog("\(speakers[i].name) dropped (2 strikes, ~6 s) -> rejoining gently [also down: \(others.isEmpty ? "none" : others.joined(separator: ",")); path ok=\(pathSatisfied) last change \(netAge)s ago]")
                            }
                            speakers[i].health = .trouble
                        }
                    }
                }
                for sp in speakers where sp.enabled && sp.health == .trouble && !resumeInFlight
                    && (troubleStrikes[sp.id] ?? 0) >= 2 {
                    guard !Task.isCancelled, phase == .streaming,
                          speakers.first(where: { $0.id == sp.id })?.health == .trouble,
                          Self.shouldRejoinOutput(troubleReadings: troubleStrikes[sp.id] ?? 0,
                              readyNow: outputIsReady(outs.first(where: { $0.id == sp.id }))) else { continue }
                    await recoverSpeaker(sp)
                }
                updateVolumeIntent()
                volumeController.observe(Dictionary(outs.map { ($0.id, $0.volume) },
                                                    uniquingKeysWith: { a, _ in a }), token: volumeToken)

            }
        }
    }

    func startIdleGuard() {
        Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self else { return }
                guard !self.phase.isOn else { continue }
                guard let st = try? await self.api.playerState(), st.state == "play",
                      !self.phase.isOn, !self.startingPlayback else { continue }
                self.dlog("idle guard: engine is playing while DALI is idle -> stopping it")
                try? await self.api.stop()
            }
        }
    }

    // MARK: sleep/wake

    func reapEngineOnQuit(confPath: String) {
        let api = self.api
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: nil) { _ in
            api.releaseOutputsForQuit()
            EngineSupervisor.reapEngines(matchingConfig: confPath, graceSeconds: 3.0)
        }
    }

    struct SleepResume {
        let generation: Int
        let mode: RoomMode
        let hadQueue: Bool
        let wasPlaying: Bool
    }
    var hasPendingWake: Bool { sleepResume != nil || wakeTask != nil }

    func cancelPendingWake() {
        wakeTask?.cancel(); wakeTask = nil; wakeTaskID = nil
        sleepResume = nil
    }

    func handleSystemSleep() {
        guard phase.isOn else {
            wakeTask?.cancel(); wakeTask = nil; wakeTaskID = nil
            return
        }
        let savedMode = mode, queued = hasQueue, playing = isPlaying
        if playerMode { stopPlayback() } else { stopStream() }
        sleepResume = SleepResume(generation: streamGeneration, mode: savedMode,
                                  hadQueue: queued, wasPlaying: playing)
    }

    func handleSystemWake() {
        guard let resume = sleepResume, wakeTask == nil else { return }
        let token = UUID()
        wakeTaskID = token
        wakeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.wakeTaskID == token {
                    self.sleepResume = nil; self.wakeTask = nil; self.wakeTaskID = nil
                }
            }
            await self.awaitNetwork()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled, self.pathSatisfied, self.phase == .idle,
                  self.streamGeneration == resume.generation, self.mode == resume.mode else { return }
            if resume.mode == .player {
                self.hasQueue = resume.hadQueue
                if resume.hadQueue && resume.wasPlaying {
                    self.playToRoom { try await $0.play() }
                }
            } else {
                self.startStream(reason: "wake")
            }
        }
    }

    func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemSleep() }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake() }
        }
    }

    // MARK: network resilience



    func observeNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = (path.status == .satisfied)
            Task { @MainActor in
                guard let self else { return }
                let wasSatisfied = self.pathSatisfied
                self.pathSatisfied = satisfied
                guard satisfied != wasSatisfied else { return }
                self.lastNetworkChangeAt = Date()
                guard self.phase == .streaming else { return }

                if !satisfied {
                    if !self.resumeInFlight { self.networkSettleTask?.cancel() }
                    self.dlog("network path lost while streaming")
                } else {
                    self.dlog("network path restored; settling before any recovery")
                    self.scheduleNetworkRecovery()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "dali.network", qos: .utility))
        pathMonitor = monitor
    }

    func scheduleNetworkRecovery() {
        guard !resumeInFlight else {
            dlog("network restored; a resume is already running")
            return
        }
        networkSettleTask?.cancel()
        let generation = streamGeneration
        networkSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self else { return }
            let api = self.api
            guard await self.needsNetworkReplay(generation: generation,
                readOutputs: { try await api.outputs() },
                readPlayer: { try await api.playerState().state },
                settle: { try? await Task.sleep(for: .seconds(2)) }) else { return }
            self.dlog("network settled; confirmed room outage, resuming")
            await self.resumePlaybackOnce(reason: "network restored")
        }
    }

    /// Full replay mutes every output and discards buffered audio. If even one
    /// wanted pair is playing, the health loop can repair its missing peer.
    func needsNetworkReplay(generation: Int, readOutputs: () async throws -> [Output],
                            readPlayer: () async throws -> String, settle: () async -> Void) async -> Bool {
        let command = playerCommandGeneration
        let recovery = lastRecoveryActivityAt
        func current() -> Bool {
            streamIsCurrent(generation) && pathSatisfied && !resumeInFlight && speakerRecoveryInFlight.isEmpty
                && command == playerCommandGeneration && (!playerMode || isPlaying)
                && recovery == lastRecoveryActivityAt && Date() >= resumeCooldownUntil
        }
        for sample in 0...1 {
            if sample == 1 { await settle() }
            guard current(), let outputs = try? await readOutputs(), current() else { return false }
            applyDiscoveredSpeakers(outputs)
            // The health loop may publish newer readiness while this query is in flight.
            guard let state = try? await readPlayer(), current() else { return false }
            let wanted = speakers.filter { $0.enabled && $0.available }
            guard !wanted.isEmpty else { return false }
            if state == "play", wanted.contains(where: { readyOutputIDs.contains($0.id) }) { return false }
            if playerMode && state == "pause" { return false }
        }
        return true
    }

    func awaitNetwork(timeoutMs: Int = 15_000) async {
        var waited = 0
        while !Task.isCancelled && !pathSatisfied && waited < timeoutMs {
            try? await Task.sleep(nanoseconds: 250_000_000)
            waited += 250
        }
    }
}
