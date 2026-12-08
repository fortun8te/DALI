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
        var kind: RoomSpeaker.Kind { self == .frontLeft || self == .frontRight ? .front : .back }
        var output: SpeakerTestSignal.Output { self == .frontLeft || self == .backLeft ? .left : .right }
        var title: String {
            switch self {
            case .frontLeft: "Front left"
            case .frontRight: "Front right"
            case .backLeft: "Back left"
            case .backRight: "Back right"
            }
        }
    }

    static let speakerTestToneSec = 1.6
    static let speakerTestGapSec = 0.5

    var isSpeakerTesting: Bool { speakerTestTask != nil }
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
        let recording: MicRecorder.Recording
        do {
            recording = try await MicRecorder().record(seconds: SyncProbe.patternSec + expected + 0.9) {
                probe.set(capture.startSyncProbe())
            }
        } catch {
            capture.stopSyncProbe()
            dlog("sync check: microphone failed: \(error)")
            return .failed("Couldn't use the microphone.")
        }
        let emission = probe.id.flatMap { capture.syncProbeEmission($0) }
        capture.stopSyncProbe()
        guard live() else { return .failed("Playback stopped during the check.") }
        guard let emission else { return .failed("No audio reached DALI. Try again.") }

        let emittedAt = MicRecorder.hostSeconds(emission)
        let upper = expected + 0.6
        let result = await Task.detached(priority: .userInitiated) {
            SyncProbe.measure(recording: recording.samples, sampleRate: recording.sampleRate,
                              recordingStart: recording.startSec, emittedAt: emittedAt,
                              search: 0.15...upper)
        }.value
        guard let result else {
            dlog("sync check: chirps not heard clearly")
            return .failed("Couldn't hear the speakers. Turn the room up a little and try again.")
        }
        let output = DeviceLatency.defaultDevice(input: false).map(DeviceLatency.outputSeconds) ?? 0
        let pictureSec = result.delaySec - output
        let decoderSec = engineRearDirect == true ? 0 : 512.0 / 44100.0
        let modelSec = RoomDelayPolicy.seconds(startBufferMs: config.startBufferMs, trimMs: 0) + decoderSec
        let wanted = ((pictureSec - modelSec) * 1_000).rounded()
        let trim = min(max(wanted, -400), 400)
        let previous = delayTrimMs
        delayTrimMs = trim
        dlog(String(format: "sync check: sound lands %.0f ms after capture, Mac output %.0f ms, picture delay %.0f ms (model %.0f ms) -> lip sync %+.0f ms (was %+.0f), %d chirps, spread %.1f ms",
                    result.delaySec * 1_000, output * 1_000, pictureSec * 1_000, modelSec * 1_000,
                    trim, previous, result.heard, result.spreadMs))
        return .done(pictureMs: Int((pictureSec * 1_000).rounded()), trimMs: Int(trim), clamped: trim != wanted)
    }

    func toggleSpeakerTest() {
        if isSpeakerTesting { cancelSpeakerTest() } else { startSpeakerTest() }
    }

    func startSpeakerTest() {
        guard canTestSpeakers, speakerTestTask == nil else { return }
        let generation = streamGeneration
        let corners = SpeakerCorner.allCases.filter { corner in
            speakers.contains { $0.kind == corner.kind && $0.enabled && $0.available }
        }
        guard !corners.isEmpty else { return }
        dlog("speaker test started")
        capture.setSpeakerTest(.silence)
        speakerTestPair = corners[0].kind
        forceVolumeResync()
        speakerTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func pause(_ seconds: Double) async -> Bool {
                do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return false }
                guard !Task.isCancelled else { return false }
                return self.streamGeneration == generation && self.phase == .streaming
            }
            var lastWriteAt = Date()
            var lastWasNoise = false
            @MainActor func put(_ output: SpeakerTestSignal.Output) {
                self.capture.setSpeakerTest(output)
                lastWriteAt = Date(); lastWasNoise = output != .silence
            }
            @MainActor func run() async {
            await self.ensureChannelMix()
            guard await pause(self.roomDelaySec + 0.2) else { return }
            for corner in corners {
                if self.speakerTestPair != corner.kind {
                    self.speakerTestPair = corner.kind
                    self.forceVolumeResync()
                    guard await pause(Self.speakerTestGapSec) else { return }
                }
                let delay = self.roomDelaySec, tone = Self.speakerTestToneSec
                put(corner.output)
                if delay < tone {
                    guard await pause(delay) else { return }
                    self.speakerTestCorner = corner
                    guard await pause(tone - delay) else { return }
                    put(.silence)
                    guard await pause(delay) else { return }
                } else {
                    guard await pause(tone) else { return }
                    put(.silence)
                    guard await pause(delay - tone) else { return }
                    self.speakerTestCorner = corner
                    guard await pause(tone) else { return }
                }
                self.speakerTestCorner = nil
                guard await pause(Self.speakerTestGapSec) else { return }
            }
            }
            await run()
            if self.streamGeneration == generation, self.phase == .streaming {
                if lastWasNoise { put(.silence) }
                let remaining = self.roomDelaySec - Date().timeIntervalSince(lastWriteAt)
                if remaining > 0 { await Task { try? await Task.sleep(for: .seconds(remaining)) }.value }
            }
            self.finishSpeakerTest()
        }
    }

    func toggleCircleTest() {
        if isSpeakerTesting { cancelSpeakerTest(); return }
        guard canTestSpeakers else { return }
        let generation = streamGeneration
        dlog("circle test started")
        capture.setSpeakerTest(.silence)
        speakerTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func pause(_ seconds: Double) async -> Bool {
                do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return false }
                guard !Task.isCancelled else { return false }
                return self.streamGeneration == generation && self.phase == .streaming
            }
            defer {
                self.circleStartedAt = nil
                self.finishSpeakerTest()
            }
            self.circleStartedAt = .distantFuture
            await self.ensureChannelMix()
            guard await pause(self.roomDelaySec + 0.2) else { return }
            self.capture.setSpeakerTest(.circle)
            self.circleStartedAt = Date().addingTimeInterval(self.roomDelaySec)
            guard await pause(2 * SpeakerTestSignal.circleSeconds) else { return }
            self.capture.setSpeakerTest(.silence)
            guard await pause(self.roomDelaySec) else { return }
        }
    }

    func cancelSpeakerTest() {
        speakerTestTask?.cancel()
    }

    func finishSpeakerTest() {
        dlog("speaker test ended")
        speakerTestTask = nil
        speakerTestCorner = nil
        speakerTestPair = nil
        capture.setSpeakerTest(nil)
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
