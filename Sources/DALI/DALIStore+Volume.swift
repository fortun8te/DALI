import AVFoundation
import CoreWLAN
import Foundation
import Network
import Observation
import SwiftUI
import SystemConfiguration

@MainActor
extension DALIStore {
    // MARK: volume model

    func setRelVolume(_ v: Double, for speaker: RoomSpeaker) {
        guard let idx = speakers.firstIndex(where: { $0.id == speaker.id }) else { return }
        guard v.isFinite else { return }
        let clamped = min(max(v, 0), 100)
        guard speakers[idx].relVolume != clamped else { return }
        speakers[idx].relVolume = clamped
        preferences.set(clamped, forKey: "dali.vol.\(speaker.name)")
        scheduleVolumePush()
    }

    func setGain(_ g: Double, for speaker: RoomSpeaker) {
        guard let idx = speakers.firstIndex(where: { $0.id == speaker.id }) else { return }
        guard g.isFinite else { return }
        let clamped = min(max(g, 0.25), 4)
        speakers[idx].gain = clamped
        preferences.set(clamped, forKey: "dali.gain.\(speaker.name)")
        scheduleVolumePush()
    }

    func masterCurveValues(for speaker: RoomSpeaker) -> [Double] {
        (1...16).map { step in
            let model = RoomVolumeSpeaker(id: speaker.id, slider: speaker.relVolume, gain: speaker.gain,
                                          curve: speaker.levelCurve, trim: speaker.balanceTrim,
                                          masterCurve: speaker.masterCurve)
            return RoomVolumePolicy.effectiveGain(for: model, systemMaster: Double(step) / 16) * 100
        }
    }

    @discardableResult
    func setMasterCurve(_ values: [Double], for speaker: RoomSpeaker) -> Bool {
        guard values.count == 16, let curve = SpeakerLevelCurve(percentPerStep: values),
              let idx = speakers.firstIndex(where: { $0.id == speaker.id }) else { return false }
        var previous = 0.0
        for tick in 1...1024 {
            let master = Double(tick) / 1024
            let output = master * curve.gain(atMaster: master)
            guard output + 1e-9 >= previous else { return false }
            previous = output
        }
        speakers[idx].masterCurve = curve
        preferences.set(values, forKey: "dali.masterCurve.\(speaker.name)")
        scheduleVolumePush()
        return true
    }

    func resetMasterCurve(for speaker: RoomSpeaker) {
        guard let idx = speakers.firstIndex(where: { $0.id == speaker.id }) else { return }
        speakers[idx].masterCurve = nil
        preferences.removeObject(forKey: "dali.masterCurve.\(speaker.name)")
        scheduleVolumePush()
    }

    func setBalanceTrim(_ percent: Double, for speaker: RoomSpeaker) {
        guard let idx = speakers.firstIndex(where: { $0.id == speaker.id }), percent.isFinite else { return }
        let clamped = min(max(percent.rounded(), RoomVolumePolicy.trimRange.lowerBound), RoomVolumePolicy.trimRange.upperBound)
        speakers[idx].balanceTrim = clamped
        preferences.set(clamped, forKey: "dali.balance.\(speaker.name)")
        scheduleVolumePush()
    }




    func enforceZeroOffsets(force: Bool = false) {
        var changed = force
        for i in speakers.indices where speakers[i].available
            && sessionMembership.contains(name: speakers[i].name, enabled: speakers[i].enabled,
                                          primary: speakers[i].kind != .extra) {
            if speakers[i].offsetMs != 0 {
                speakers[i].offsetMs = 0
                changed = true
            }
        }
        guard changed else { return }
        dlog("offsets -> 0 ms on room speakers\(force ? " (forced after session change)" : "")")
        scheduleOffsetPush()
    }

    func scheduleOffsetPush() {
        guard backendEnabled, phase.isOn else { return }
        if offsetPushTask != nil { offsetPushAgain = true; return }
        let generation = streamGeneration
        let epoch = offsetPushEpoch
        offsetPushTask = Task {
            defer { if offsetPushEpoch == epoch { offsetPushTask = nil } }
            repeat {
                guard phase.isOn, generation == streamGeneration,
                      epoch == offsetPushEpoch, !Task.isCancelled else { return }
                offsetPushAgain = false
                let snapshot = sessionSpeakers().map { ($0.id, $0.offsetMs) }
                for (id, ms) in snapshot where lastSentOffset[id] != ms {
                    guard phase.isOn, generation == streamGeneration,
                          epoch == offsetPushEpoch, !Task.isCancelled else { return }
                    if let last = lastOffsetWriteAt[id], Date().timeIntervalSince(last) < 20,
                       phase == .streaming { continue }
                    lastOffsetWriteAt[id] = Date()
                    do {
                        try await api.setOffset(outputID: id, offsetMs: ms)
                        guard generation == streamGeneration, epoch == offsetPushEpoch,
                              !Task.isCancelled else { return }
                        lastSentOffset[id] = ms
                    } catch {
                        guard generation == streamGeneration, epoch == offsetPushEpoch else { return }
                        lastSentOffset[id] = nil
                    }
                }
            } while offsetPushAgain
        }
    }

    func resetOffsetCache() {
        offsetPushEpoch += 1
        offsetPushTask?.cancel(); offsetPushTask = nil; offsetPushAgain = false
        lastSentOffset.removeAll(); lastOffsetWriteAt.removeAll()
    }


    static let cutHoldSec: UInt64 = 4


    static let cutCooldownSec: TimeInterval = 0.6
    static let cutCredibilityMarginSec = 1.0
    // A browser cut is only believed after this much continuous digital
    // silence. Word gaps in speech exceed 150 ms routinely; believing the
    // cut during one muted the room mid-sentence (speakers "cutting out").
    static let cutSilenceConfirmSec = 1.0

    func resetCutState() {
        cutExpiry?.cancel()
        cutExpiry = nil
        applyRoomDelay()
        extensionCut = false
        silenceCut = false
        audioCut = false
        cutArmedAt = nil
        cutOverridden = false
        lastCutReleasedAt = nil
        roomMutedByCut = false
    }

    func setExtensionCut(_ cut: Bool) {
        if cut, !audioCut, let released = lastCutReleasedAt,
           Date().timeIntervalSince(released) < Self.cutCooldownSec {
            dlog("browser cut held off — the room only just came back")
            return
        }
        extensionCut = cut
        setAudioCut(extensionCut || silenceCut, renewTimer: cut)
    }

    func setSilenceCut(_ cut: Bool) {
        guard silenceCut != cut else { return }
        silenceCut = cut
        setAudioCut(extensionCut || silenceCut, renewTimer: false)
    }

    func setAudioCut(_ cut: Bool, renewTimer: Bool = true) {
        if !cut {
            cutExpiry?.cancel()
            cutExpiry = nil
        } else if renewTimer {
            cutExpiry?.cancel()
            cutExpiry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.cutHoldSec * 1_000_000_000)
                guard !Task.isCancelled, let self, self.audioCut else { return }
                self.dlog("audio cut expired (no refresh from the browser) — dropping the browser's request")
                self.setExtensionCut(false)
            }
        }
        if audioCut != cut {
            audioCut = cut
            if !cut { lastCutReleasedAt = Date() }
            cutArmedAt = cut ? Date() : nil
            cutOverridden = cut && extensionCut && !silenceCut
            cutDisbeliefLogged = false
            dlog("audio \(cut ? "CUT" : "restored") (browser=\(extensionCut) silence=\(silenceCut))\(cutOverridden ? " — waiting for the tap to agree" : "")")
        }
        applyCutMute()
    }

    func applyCutMute() {
        let muted = audioCut && !cutOverridden
        guard muted != roomMutedByCut else { return }
        roomMutedByCut = muted
        guard phase == .streaming else { return }
        scheduleVolumePush()
    }

    func reviewCutCredibility() {
        guard audioCut, phase == .streaming else { return }
        if capture.digitalSilenceSeconds >= Self.cutSilenceConfirmSec {
            if cutOverridden {
                cutOverridden = false
                cutDisbeliefLogged = false
                dlog("audio cut believed again — the source really did go silent")
                applyCutMute()
            }
            return
        }
        guard let armed = cutArmedAt else { return }
        let age = Date().timeIntervalSince(armed)
        guard age > 0.1 else { return }
        if !cutOverridden {
            cutOverridden = true
            applyCutMute()
        }
        guard !cutDisbeliefLogged else { return }
        cutDisbeliefLogged = true
        dlog(String(format: "audio cut IGNORED: the Mac is still making sound %.1fs after the browser's cut — something else is playing", age))
    }

    var roomVolumePlan: RoomVolumePlan {
        RoomVolumePolicy.plan(speakers: speakers.filter {
            $0.kind != .extra || $0.enabled
                || sessionMembership.contains(name: $0.name, enabled: false, primary: false)
        }.map {
            RoomVolumeSpeaker(id: $0.id, slider: $0.relVolume, gain: $0.gain, enabled: $0.enabled,
                              curve: $0.levelCurve, trim: $0.balanceTrim, masterCurve: $0.masterCurve,
                              fade: roomFader?.level(of: $0.kind) ?? 1)
        }, ceiling: volumeLimit, systemMaster: roomMaster, muted: roomMutedByCut && !isTestSoundPlaying)
    }

    var roomMaster: Double? { !playerMode && source == .system ? systemVolume : nil }

    func effectiveGain(_ speaker: RoomSpeaker) -> Double {
        RoomVolumePolicy.effectiveGain(
            for: RoomVolumeSpeaker(id: speaker.id, slider: speaker.relVolume, gain: speaker.gain,
                                   enabled: speaker.enabled,
                                   curve: speaker.levelCurve, trim: speaker.balanceTrim, masterCurve: speaker.masterCurve),
            systemMaster: roomMaster)
    }

    func effectiveVolume(_ speaker: RoomSpeaker) -> Int { roomVolumePlan.hardware[speaker.id] ?? 0 }
    var pushInFlight: Bool { volumeController.isWriting }
    var lastVolumeWriteAt: Date { volumeController.lastCompletionAt }

    func applyMasterGain() {
        let gain = roomVolumePlan.pcmGain
        captureMasterGain = gain
        if backendEnabled { capture.setMasterGain(gain) }
    }


    func updateVolumeIntent(force: Set<String> = []) {
        applyMasterGain()
        guard backendEnabled || injectedVolumeWrite != nil else { return }
        let members = sessionSpeakers()
        let plan = roomVolumePlan
        var targets = Dictionary(members.map { ($0.id, plan.hardware[$0.id] ?? 0) },
                                 uniquingKeysWith: { a, _ in a })
        if phase == .streaming {
            let resolved = muteHold.resolve(targets: targets, master: roomMaster,
                                            mutedByOther: roomMutedByCut, now: Date())
            targets = resolved.targets
            muteRecheck?.cancel(); muteRecheck = nil
            if let after = resolved.recheckAfter {
                muteRecheck = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(after))
                    guard !Task.isCancelled else { return }
                    self?.updateVolumeIntent()
                }
            }
            let silencing = plan.pcmGain == 0 || roomMutedByCut
            if !force.isEmpty || silencing {
                floorSyncTask?.cancel(); floorSyncTask = nil
                lastSentPcmGain = plan.pcmGain
            } else if floorSyncTask == nil,
                      FloorSync.shouldHold(previousGain: lastSentPcmGain, newGain: plan.pcmGain) {
                floorSyncTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(FloorSync.holdSeconds(roomDelaySeconds: self?.roomDelaySec ?? 1)))
                    guard !Task.isCancelled, let self else { return }
                    self.floorSyncTask = nil
                    self.lastSentPcmGain = self.roomVolumePlan.pcmGain
                    self.updateVolumeIntent()
                }
            }
            if floorSyncTask != nil {
                for id in targets.keys { if let sent = lastSentTargets[id] { targets[id] = sent } }
            } else {
                lastSentPcmGain = plan.pcmGain
            }
        } else {
            floorSyncTask?.cancel(); floorSyncTask = nil
            lastSentPcmGain = plan.pcmGain
            muteHold.reset()
            lastSentTargets = [:]
        }
        let eligible = Set(members.filter {
            phase == .streaming && (!$0.enabled || $0.health == .live)
                && !speakerRecoveryInFlight.contains($0.id)
        }.map(\.id))
        if let pair = speakerTestPair {
            for speaker in members where speaker.kind != pair { targets[speaker.id] = 0 }
        }
        if phase == .streaming { lastSentTargets = targets }
        volumeController.update(session: streamGeneration, active: phase.isOn,
                                targets: targets, eligible: eligible,
                                urgent: targets.values.contains(0), force: force)
    }

    func silenceOutput(_ id: String) async throws {
        let generation = streamGeneration
        updateVolumeIntent()
        guard await volumeController.silence(id, session: generation) else {
            throw BeamAPIError(what: "Speaker silence was not accepted by the engine")
        }
    }

    func restoreOutput(_ id: String) async throws {
        let generation = streamGeneration
        updateVolumeIntent()
        guard await volumeController.restore(id, session: generation) else {
            throw BeamAPIError(what: "Speaker volume was not accepted by the engine")
        }
    }

    func reportEngineWrites() {
        let now = Date()
        guard now.timeIntervalSince(lastWriteReportAt) >= 60 else { return }
        let total = api.totalWrites
        let count = total - lastWriteReportTotal
        engineWritesPerMin = Double(count) / max(now.timeIntervalSince(lastWriteReportAt) / 60, 0.001)
        lastWriteReportTotal = total; lastWriteReportAt = now
    }



    @discardableResult
    func acknowledgeCaptureRecovery(within seconds: Double) -> Bool {
        guard capture.publicationProgress.isRecent(within: seconds) else { return false }
        captureStallRestartUsed = false
        return true
    }

    func claimCaptureRecoveryRestart() -> Bool {
        guard !captureStallRestartUsed else { return false }
        captureStallRestartUsed = true
        return true
    }

    func outputIsReady(_ output: Output?) -> Bool {
        output?.isSessionReady ?? false
    }

    func awaitOutputsReady(ids: Set<String>, timeoutMs: Int, failFast: Bool = false) async -> Set<String> {
        let client = api
        return await OutputReadiness.missing(ids: ids, timeout: .milliseconds(timeoutMs),
                                             failFastAfter: failFast ? .milliseconds(1_500) : nil) {
            try await client.outputs()
        }
    }

    func streamIsCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled && phase == .streaming && generation == streamGeneration
    }

    func recoverSpeaker(_ sp: RoomSpeaker) async {
        let generation = streamGeneration
        func stillWanted() -> Bool {
            streamIsCurrent(generation)
                && speakers.contains { $0.id == sp.id && $0.available && $0.enabled }
        }
        guard stillWanted(), !speakerRecoveryInFlight.contains(sp.id) else { return }
        if let until = recoveryCooldownUntil[sp.id], until > Date() { return }
        let fails = recoveryFailCounts[sp.id] ?? 0
        speakerRecoveryInFlight.insert(sp.id)
        lastRecoveryActivityAt = Date()
        defer {
            lastRecoveryActivityAt = Date()
            if generation == streamGeneration {
                speakerRecoveryInFlight.remove(sp.id)
                volumeController.releaseHold(sp.id, session: generation)
                scheduleVolumePush()
            }
        }
        speakers.indices.filter { speakers[$0].id == sp.id }.forEach { speakers[$0].health = .connecting }
        try? await silenceOutput(sp.id)
        guard stillWanted() else { return }
        await ensureChannelMix()
        guard stillWanted() else { return }
        if fails < 2 {
            try? await api.setOutputs(ids: sessionSpeakers().map(\.id))
        } else {
            dlog("\(sp.name) gentle re-assert failed \(fails)x -> per-member rejoin")
            try? await api.setSelected(outputID: sp.id, selected: false)
            guard stillWanted() else { return }
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard stillWanted() else { return }
            try? await api.setOutputs(ids: sessionSpeakers().map(\.id))
        }
        // An extra that has never played this session may simply not let us in.
        // The room-wide write above cannot say which speaker refused, so ask it alone.
        if fails >= 1, sp.kind == .extra, !readyOutputIDs.contains(sp.id) {
            do { try await api.setSelected(outputID: sp.id, selected: true) } catch {
                guard stillWanted() else { return }
                if let refusal = error as? BeamAPIError, refusal.what.hasSuffix("-> 400"),
                   let i = speakers.firstIndex(where: { $0.id == sp.id }) {
                    dlog("\(sp.name) refused the connection; switched off")
                    refusedRooms.insert(sp.name)
                    speakers[i].enabled = false
                    speakers[i].health = .off
                    preferences.set(false, forKey: "dali.on.\(sp.name)")
                    return
                }
            }
        }
        guard stillWanted() else { return }
        let missing = await awaitOutputsReady(ids: Set([sp.id]), timeoutMs: 8_000)
        guard stillWanted() else { return }
        guard missing.isEmpty else {
            speakers.indices.filter { speakers[$0].id == sp.id }.forEach { speakers[$0].health = .trouble }
            let nextFails = fails + 1
            recoveryFailCounts[sp.id] = nextFails
            let cooldown: TimeInterval = nextFails >= 5 ? 300 : nextFails >= 3 ? 60 : nextFails == 1 ? 10 : 20
            recoveryCooldownUntil[sp.id] = Date().addingTimeInterval(cooldown)
            dlog("\(sp.name) rejoin failed (x\(nextFails)); cooldown \(Int(cooldown))s")
            return
        }
        try? await silenceOutput(sp.id)
        guard stillWanted() else { return }
        try? await Task.sleep(nanoseconds: 180_000_000)
        guard stillWanted(),
              let current = speakers.first(where: { $0.id == sp.id }) else { return }
        let target = min(effectiveVolume(current), Int(volumeLimit.rounded()))
        do {
            try await restoreOutput(sp.id)
            guard stillWanted() else { return }
        } catch {
            guard stillWanted() else { return }
            dlog("\(sp.name) setVolume(\(target)) failed after rejoin: \(error)")
        }
        troubleStrikes[sp.id] = 0
        readyStrikes[sp.id] = 2
        recoveryFailCounts[sp.id] = 0
        recoveryCooldownUntil[sp.id] = nil
        speakers.indices.filter { speakers[$0].id == sp.id }.forEach {
            speakers[$0].health = speakers[$0].enabled ? .live : .off
        }
        dlog("\(sp.name) rejoin succeeded")
        speakerRecoveryInFlight.remove(sp.id)
        guard let latest = speakers.first(where: { $0.id == sp.id }) else { return }
        _ = latest
        scheduleVolumePush()
    }

    func forceVolumeResync(ids: [String]? = nil) {
        updateVolumeIntent(force: Set(ids ?? sessionSpeakers().map(\.id)))
    }

    func cancelVolumePush() {
        volumePushTask?.cancel(); volumePushTask = nil
        muteRecheck?.cancel(); muteRecheck = nil
        floorSyncTask?.cancel(); floorSyncTask = nil
        muteHold.reset()
        lastSentTargets.removeAll()
        lastSentPcmGain = 1
        volumeController.stop(session: streamGeneration)
    }
    func scheduleVolumePush(masterChanged: Bool = false) {
        // Slider coalescing must never stretch a brief mute into the next
        // word. Keep the receiver's quiet-end hold in updateVolumeIntent.
        if phase == .streaming, (roomVolumePlan.pcmGain == 0) != (captureMasterGain == 0) {
            volumePushTask?.cancel(); volumePushTask = nil
            lastVolumePush = .now
            updateVolumeIntent()
            return
        }
        // Collect a burst of Mac keys into one room plan. Keep a fixed
        // deadline so holding a key cannot postpone delivery indefinitely.
        let groupMaster = masterChanged && phase == .streaming && roomMaster != nil
        let now = ContinuousClock.now
        let deadline = groupMaster ? now.advanced(by: .milliseconds(60))
            : lastVolumePush.advanced(by: .milliseconds(200))
        if volumePushTask != nil {
            guard groupMaster, deadline < volumePushDeadline else { return }
            volumePushTask?.cancel()
            volumePushTask = nil
        }
        volumePushDeadline = deadline
        let wait = now.duration(to: deadline)
        if wait <= .zero {
            lastVolumePush = .now
            updateVolumeIntent()
            return
        }
        volumePushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.volumePushTask = nil
            self.lastVolumePush = .now
            self.updateVolumeIntent()
        }
    }


    /// Flush the last slider position once. The receiver coordinator still
    /// serializes and spaces writes, including the final one.
    func finishVolumeEdit() {
        guard let pending = volumePushTask else { return }
        pending.cancel()
        volumePushTask = nil
        lastVolumePush = .now
        updateVolumeIntent()
    }

    func fadeIn() async {
        let generation = streamGeneration
        fading = true
        defer {
            if generation == streamGeneration {
                for id in sessionSpeakers().map(\.id) where !speakerRecoveryInFlight.contains(id) {
                    volumeController.releaseHold(id, session: generation)
                }
                fading = false; scheduleVolumePush()
            }
        }
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        for id in sessionSpeakers().map(\.id) {
            guard streamIsCurrent(generation) else { return }
            guard speakers.first(where: { $0.id == id })?.health != .trouble else { continue }
            try? await restoreOutput(id)
        }
    }


    func resumePlaybackOnce(reason: String) async {
        guard !resumeInFlight else {
            dlog("resume (\(reason)) skipped: one already in flight")
            return
        }
        resumeInFlight = true
        lastRecoveryActivityAt = Date()
        defer { resumeInFlight = false; lastRecoveryActivityAt = Date() }
        await resumePlayback()
    }

    func resumePlayback() async {
        let generation = streamGeneration
        let command = playerCommandGeneration
        func current() -> Bool {
            streamIsCurrent(generation) && (!playerMode || (isPlaying && command == playerCommandGeneration))
        }
        guard current() else { return }
        let ids = sessionSpeakers().map(\.id)
        guard !ids.isEmpty else { return }
        func requiredIDs() -> Set<String> {
            Set(speakers.filter { ids.contains($0.id) && $0.enabled && $0.available }.map(\.id))
        }
        defer {
            if generation == streamGeneration {
                for id in ids where !speakerRecoveryInFlight.contains(id) {
                    volumeController.releaseHold(id, session: generation)
                }
                scheduleVolumePush()
            }
        }
        resetDriftAnchors()
        markHealth(of: Array(requiredIDs()), .connecting)
        await ensureChannelMix()
        guard current() else { return }
        try? await api.setOutputs(ids: ids)
        guard current() else { return }
        if playerMode {
            try? await api.play()
        } else {
            var uri = (try? await api.pipeTrackURI(named: "beam.pipe")) ?? nil
            if uri == nil {
                guard current() else { return }
                try? await api.rescan()
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard current() else { return }
                    if let u = (try? await api.pipeTrackURI(named: "beam.pipe")) ?? nil { uri = u; break }
                }
            }
            guard current() else { return }
            if let uri {
                let dropped = capture.discardQueuedAudio()
                if dropped > 0 {
                    dlog(String(format: "dropped %.2fs of stale queued audio before replaying the pipe",
                                Double(dropped) / LatencyBacklogMonitor.bytesPerSecond))
                }
                try? await api.playPipe(uri: uri)
            }
        }
        guard current() else { return }
        for id in ids {
            guard current() else { return }
            try? await silenceOutput(id)
        }
        guard current() else { return }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard current() else { return }
        var checkedIDs = requiredIDs()
        var missing = await awaitOutputsReady(ids: checkedIDs, timeoutMs: 8_000)
        guard current() else { return }
        missing = requiredIDs().subtracting(checkedIDs.subtracting(missing))
        if !missing.isEmpty {
            for sp in sessionSpeakers() where sp.enabled && missing.contains(sp.id) {
                await recoverSpeaker(sp)
                guard current() else { return }
            }
            checkedIDs = requiredIDs()
            missing = await awaitOutputsReady(ids: checkedIDs, timeoutMs: 3_000)
        }
        guard current() else { return }
        missing = requiredIDs().subtracting(checkedIDs.subtracting(missing))
        let confirmedReadyIDs = checkedIDs.subtracting(missing)
        guard missing.isEmpty else {
            let names = sessionSpeakers().filter { missing.contains($0.id) }.map(\.name).joined(separator: ", ")
            dlog("resume incomplete; not all speakers streaming: \(names)")
            markHealth(of: Array(missing), .trouble)
            for id in missing { readyStrikes[id] = 0 }
            markHealth(of: Array(requiredIDs().intersection(confirmedReadyIDs)), .live)
            await fadeIn()
            guard current() else { return }
            let enginePlaying = (try? await api.playerState())?.state == "play"
            guard current() else { return }
            noteResumeOutcome(ok: enginePlaying)
            return
        }
        await fadeIn()
        guard current() else { return }
        let st = try? await api.playerState()
        guard current() else { return }
        if st?.state == "play" {
            let ready = requiredIDs().intersection(confirmedReadyIDs)
            markHealth(of: Array(ready), .live)
            for id in ready { readyStrikes[id] = 2; troubleStrikes[id] = 0 }
            dlog("resume succeeded, volumes faded in")
            noteResumeOutcome(ok: true)
        } else {
            dlog("resume did NOT reach play state")
            markHealth(of: Array(requiredIDs()), .connecting)
            noteResumeOutcome(ok: false)
        }
    }

    func noteResumeOutcome(ok: Bool) {
        if ok {
            resumeFailStreak = 0
            resumeCooldownUntil = .distantPast
            return
        }
        resumeFailStreak += 1
        let cooldown = min(Double(resumeFailStreak) * 10, 60)
        resumeCooldownUntil = Date().addingTimeInterval(cooldown)
        dlog("resume failed x\(resumeFailStreak); next automatic attempt in \(Int(cooldown))s")
        if resumeFailStreak >= 5 {
            abortWithError("The room stopped playing and could not be restored.",
                           event: "resume_gave_up")
        }
    }

    func abortWithError(_ message: String, event: String) {
        dlog("giving up: \(message)")
        if playerMode { stopPlayback() } else { stopStream() }
        phase = .error(message)
    }

}
