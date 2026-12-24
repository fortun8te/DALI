import AVFoundation
import CoreWLAN
import Foundation
import Network
import Observation
import SwiftUI
import SystemConfiguration

@MainActor
extension DALIStore {
    // MARK: speaker test

    enum SpeakerCorner: CaseIterable, Equatable {
        case frontLeft, frontRight, backLeft, backRight
        var frontBack: Double { self == .frontLeft || self == .frontRight ? -1 : 1 }
        var leftRight: Double { self == .frontLeft || self == .backLeft ? -1 : 1 }
        var title: String {
            switch self {
            case .frontLeft: "Front left"
            case .frontRight: "Front right"
            case .backLeft: "Back left"
            case .backRight: "Back right"
            }
        }
    }

    var isSpeakerTesting: Bool { speakerTestTask != nil || roomFader != nil }
    var isCircleTesting: Bool { circleRunning }
    var isFaderTesting: Bool { roomFader != nil && !circleRunning }
    var canTestSpeakers: Bool {
        phase == .streaming && !playerMode && source != .spotify
            && syncCheck != .listening
    }

    // MARK: lip-sync check

    enum SyncCheckState: Equatable {
        case idle, listening
        case done(pictureMs: Int, trimMs: Int, clamped: Bool)
        case failed(String)
    }
    var canCheckSync: Bool { canTestSpeakers && !isSpeakerTesting }

    func checkSync() {
        guard canCheckSync else { return }
        syncCheck = .listening
        let generation = streamGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.runSyncCheck(generation: generation)
            self.syncCheck = outcome
        }
    }

    final class ProbeID: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int?
        func set(_ id: Int) { lock.withLock { value = id } }
        var id: Int? { lock.withLock { value } }
    }

    func runSyncCheck(generation: Int) async -> SyncCheckState {
        func live() -> Bool { streamGeneration == generation && phase == .streaming }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                return .failed("DALI needs the microphone to hear the room.")
            }
        default:
            return .failed("Allow DALI in System Settings › Privacy & Security › Microphone.")
        }
        guard live() else { return .failed("Start the room first.") }
        if let pending = lastFlight?.pending, Double(pending) / 176_400 > 0.05 {
            return .failed("The room is catching up. Try again in a moment.")
        }

        let kinds = Set(speakers.filter { $0.enabled && $0.available }.map(\.kind))
        let soloFront = kinds.contains(.front) && kinds.contains(.back)
        if soloFront {
            speakerTestPair = .front
            forceVolumeResync()
            await ensureChannelMix()
            try? await Task.sleep(for: .milliseconds(600))
        }
        defer {
            if soloFront {
                speakerTestPair = nil
                Task { await self.ensureChannelMix() }
                if phase == .streaming { forceVolumeResync() }
            }
        }
        guard live() else { return .failed("Playback stopped during the check.") }

        dlog("sync check started")
        let expected = roomDelaySec
        let probe = ProbeID()
        let capture = self.capture
        let captureSession = capture.sessionID
        let recording: MicRecorder.Recording
        do {
            recording = try await MicRecorder().record(seconds: SyncProbe.patternSec + expected + 0.9) {
                probe.set(capture.startSyncProbe(expectedSession: captureSession))
            }
        } catch {
            if let id = probe.id { capture.stopSyncProbe(id: id) }
            dlog("sync check: microphone failed: \(error)")
            return .failed("Couldn't use the microphone.")
        }
        let emission = probe.id.flatMap { capture.syncProbeEmission($0) }
        if let id = probe.id { capture.stopSyncProbe(id: id) }
        guard live() else { return .failed("Playback stopped during the check.") }
        guard let emission else { return .failed("No audio reached DALI. Try again.") }

        let emittedAt = MicRecorder.hostSeconds(emission)
        let upper = expected + 0.6
        let result = await Task.detached(priority: .userInitiated) {
            SyncProbe.measure(recording: recording.samples, sampleRate: recording.sampleRate,
                              recordingStart: recording.startSec, emittedAt: emittedAt,
                              search: 0.15...upper)
        }.value
        guard live() else { return .failed("Playback stopped during the check.") }
        guard let result else {
            dlog("sync check: chirps not heard clearly")
            return .failed("Couldn't hear the speakers. Turn the room up a little and try again.")
        }
        let output = DeviceLatency.defaultDevice(input: false).map(DeviceLatency.outputSeconds) ?? 0
        let pictureSec = result.delaySec - output
        let modelSec = RoomDelayPolicy.seconds(startBufferMs: config.startBufferMs, trimMs: 0)
        let wanted = ((pictureSec - modelSec) * 1_000).rounded()
        let trim = min(max(wanted, -400), 400)
        let previous = delayTrimMs
        delayTrimMs = trim
        dlog(String(format: "sync check: sound lands %.0f ms after capture, Mac output %.0f ms, picture delay %.0f ms (model %.0f ms) -> lip sync %+.0f ms (was %+.0f), %d chirps, spread %.1f ms",
                    result.delaySec * 1_000, output * 1_000, pictureSec * 1_000, modelSec * 1_000,
                    trim, previous, result.heard, result.spreadMs))
        return .done(pictureMs: Int((pictureSec * 1_000).rounded()), trimMs: Int(trim), clamped: trim != wanted)
    }

    /// Twice round the room. The engine moves the sound itself, sample by sample, so the
    /// speakers stay at one volume and nothing steps.
    func toggleCircleTest() {
        if isCircleTesting { cancelSpeakerTest(); return }
        guard speakerTestTask == nil, canTestSpeakers else { return }
        let generation = streamGeneration
        dlog("circle test started")
        cornerTask?.cancel(); cornerTask = nil; nextCorner = nil
        circleReturnsTo = roomFader?.sound
        circleRunning = true
        capture.setSpeakerTest(.silence)
        speakerTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func pause(_ seconds: Double) async -> Bool {
                do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return false }
                guard !Task.isCancelled else { return false }
                return self.streamGeneration == generation && self.phase == .streaming
            }
            // Let the room go quiet first, so moving the faders to the middle is not heard.
            if await pause(self.roomDelaySec) {
                self.roomFader = RoomFader(sound: .noise)
                self.capture.setSideFade(0)
                self.scheduleVolumePush()
                await self.ensureChannelMix()
                await self.setEngineCircle(true)
                self.capture.setSpeakerTest(.both)
                self.circleHeardAt = Date().addingTimeInterval(self.roomDelaySec)
                _ = await pause(2 * SpeakerTestSignal.circleSeconds)
            }
            await self.drainTestSound(generation: generation)
            self.circleHeardAt = nil
            await self.setEngineCircle(false)
            guard let sound = self.circleReturnsTo, self.streamGeneration == generation, self.canTestSpeakers else {
                self.finishSpeakerTest()
                return
            }
            // Started from the faders, so hand back to them.
            self.speakerTestTask = nil; self.circleRunning = false; self.roomFader = nil
            self.setFader(RoomFader(sound: sound))
        }
    }

    /// Remembers an off that did not arrive; ensureChannelMix repeats it before any music.
    func setEngineCircle(_ on: Bool) async {
        guard backendEnabled, on || engineCircle, let id = speakers.first(where: \.available)?.id else { return }
        engineCircle = true
        do { try await api.setTestCircle(on, outputID: id); engineCircle = on } catch { dlog("could not switch the circle: \(error)") }
    }

    // MARK: faders

    func startFaderTest(_ sound: RoomFader.Sound = .noise) {
        guard canTestSpeakers, !isSpeakerTesting else { return }
        dlog("fader test started")
        setFader(RoomFader(sound: sound))
    }

    /// The one way the faders move: speakers, left and right, and the test sound together.
    func setFader(_ next: RoomFader) {
        guard speakerTestTask == nil, canTestSpeakers else { return }
        cornerTask?.cancel(); cornerTask = nil; nextCorner = nil
        capture.setSideFade(next.leftRight)
        guard roomFader != next else { return }
        let soundChanged = roomFader?.sound != next.sound
        roomFader = next
        scheduleVolumePush()
        guard soundChanged else { return }
        capture.setSpeakerTest(next.sound == .noise ? .both : nil)
        Task { await ensureChannelMix() }
    }

    /// The one speaker being tested, or about to be.
    var soloCorner: SpeakerCorner? {
        guard isFaderTesting else { return nil }
        return nextCorner ?? SpeakerCorner.allCases.first { $0.frontBack == roomFader?.frontBack && $0.leftRight == roomFader?.leftRight }
    }

    /// One speaker and nothing else. Front and back change at once but left and right take
    /// the room delay to arrive, so both wait for it. Otherwise going from front right to
    /// back left would play back right for a second on the way.
    func playOnly(_ corner: SpeakerCorner) {
        guard isFaderTesting, speakerTestTask == nil, canTestSpeakers, let now = roomFader else { return }
        let next = RoomFader(sound: now.sound, frontBack: corner.frontBack, leftRight: corner.leftRight)
        guard nextCorner != nil || now.leftRight != next.leftRight else { setFader(next); return }
        cornerTask?.cancel()
        nextCorner = corner
        capture.setSideFade(corner.leftRight)
        let delay = roomDelaySec
        cornerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.setFader(next)
        }
    }

    func stopFaderTest() {
        if circleRunning { circleReturnsTo = nil; cancelSpeakerTest(); return }
        guard isFaderTesting, let fader = roomFader, speakerTestTask == nil else { return }
        cornerTask?.cancel(); cornerTask = nil; nextCorner = nil
        dlog(String(format: "fader test at front/back %+.2f, left/right %+.2f", fader.frontBack, fader.leftRight))
        guard fader.sound == .noise else { finishSpeakerTest(); return }
        // Let the test sound already on its way play out before the other speakers come back.
        capture.setSpeakerTest(.silence)
        let generation = streamGeneration
        speakerTestTask = Task { @MainActor [weak self] in
            await self?.drainTestSound(generation: generation)
            self?.finishSpeakerTest()
        }
    }

    /// Waits until the room has played everything sent, even when the test was cancelled.
    private func drainTestSound(generation: Int) async {
        guard streamGeneration == generation, phase == .streaming else { return }
        capture.setSpeakerTest(.silence)
        let delay = roomDelaySec
        await Task { try? await Task.sleep(for: .seconds(delay)) }.value
    }

    func cancelSpeakerTest() {
        guard let speakerTestTask else {
            if roomFader != nil { finishSpeakerTest() }
            return
        }
        capture.setSpeakerTest(.silence)
        speakerTestTask.cancel()
    }

    func finishSpeakerTest() {
        dlog("speaker test ended")
        speakerTestTask = nil
        speakerTestPair = nil
        circleRunning = false; circleReturnsTo = nil
        roomFader = nil
        cornerTask?.cancel(); cornerTask = nil; nextCorner = nil
        capture.setSpeakerTest(nil)
        capture.setSideFade(0)
        Task { await ensureChannelMix() }
        if phase == .streaming { forceVolumeResync() }
    }

    func restartForPlacement() {
        let reason = "placement changed"
        dlog("\(reason) -> restarting the stream")
        let player = playerMode
        let wasPlaying = isPlaying
        if player { stopPlayback() } else { stopStream() }
        let generation = streamGeneration
        Task { @MainActor in
            await teardownTask?.value
            await ensureChannelMix()
            guard streamGeneration == generation, phase == .idle, !engineReleased,
                  playerMode == player else { return }
            if player {
                playToRoom { api in
                    try await api.play()
                    if !wasPlaying { try await api.pause() }
                }
            } else { startStream(reason: reason) }
        }
    }

    nonisolated static func placementChangesMix(names: [String],
                                                before: (front: String, back: String),
                                                after: (front: String, back: String)) -> Bool {
        names.contains { name in
            (name == before.back) != (name == after.back)
        }
    }

    func rank(_ k: RoomSpeaker.Kind) -> Int { k == .front ? 0 : k == .back ? 1 : 2 }


    func hostName() -> String {
        if let c = hostNameCache, Date().timeIntervalSince(c.at) < 300 { return c.name }
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?)
            ?? Host.current().localizedName ?? ""
        hostNameCache = (name, Date())
        return name
    }

}

/// Where the speaker test puts the sound: -1 is front or left, 1 is back or right.
/// The middle is the room exactly as you set it.
struct RoomFader: Equatable {
    enum Sound: CaseIterable { case noise, music }
    var sound = Sound.noise
    var frontBack = 0.0
    var leftRight = 0.0

    /// Speakers in other rooms stay quiet, so only the room under test is heard.
    func level(of kind: RoomSpeaker.Kind) -> Double {
        let levels = StereoFader.levels(frontBack)
        switch kind {
        case .front: return levels.first
        case .back: return levels.second
        case .extra: return 0
        }
    }
}
