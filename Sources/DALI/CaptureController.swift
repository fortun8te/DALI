import AppKit
import AVFoundation
import Foundation
import Synchronization

protocol CaptureTap: AnyObject, Sendable {
    var clockAnchored: Bool { get }
    var overrunCount: Int { get }
    var onBuffer: ((AVAudioPCMBuffer) -> Void)? { get set }
    var onInvalidated: ((String) -> Void)? { get set }
    func start(muteLocal: Bool, source: ProcessTap.Source) throws
    func stop()
}
extension ProcessTap: CaptureTap {}

final class CaptureController: @unchecked Sendable {
    static let driftRail = 0.005
    static let driftDeadzone = 0.0002
    static let driftSlewPerSec = 0.0005
    private static let bytesPerSecond = 44_100 * 2 * 2
    private static let activityPollInterval = 0.5
    private static let activityFreshness = 1.5
    private static let silenceCutDelaySec = 0.20
    /// Callbacks that stop this soon after real sound was flowing count as a mid-stream stall.
    private static let midStreamWindow = 0.5

    struct CallbackExpectation: Sendable {
        let sourceIsInactive: Bool
        let secondsMissingExpectedBuffer: Double
    }

    struct PublicationProgress: Sendable {
        let generation: Int
        let publishedBuffers: UInt64
        let secondsSinceLastPublication: Double?
        func isRecent(within seconds: Double) -> Bool {
            guard publishedBuffers > 0, let age = secondsSinceLastPublication else { return false }
            return age >= 0 && age <= seconds
        }
    }

    struct Flight {
        var written = 0, dropped = 0, pending = 0, eagain = 0
        var bufCount = 0, maxGapMs = 0.0, convRebuilds = 0, inFrames = 0, outBytes = 0
        var inRate = 0.0, ratio = 1.0
        var sourceRMSDBFS = -120.0, outputRMSDBFS = -120.0, signalSamples = 0
        var intervalSec = 1.0, silenceBytes = 0, tapRebuilds = 0, appliedCorr = 0.0
        var tapOverruns = 0, recoveries = 0
    }

    private struct ActiveSyncProbe {
        let id: Int
        var writer = SyncProbe.Writer()
        var emittedHost: UInt64?
    }

    private struct MetricsState {
        var bufCount = 0, convRebuilds = 0, inFrames = 0, outBytes = 0
        var maxGapMs = 0.0, converterInputRate = 0.0, lastTapNs: UInt64 = 0
        var staleConversions = 0, overrunsSeen = 0, recoveriesAcc = 0
        var corrByteSum = 0.0, corrByteTot = 0.0, silenceBytesAcc = 0, tapRebuildAcc = 0
        var sourceSquaresAcc = 0.0, outputSquaresAcc = 0.0, signalSamplesAcc = 0
        var lastMetricsMono = CaptureController.monoNow()
    }

    private struct VisualState {
        var level = 0.0, bass = 0.0, treble = 0.0, mid = 0.0
        var spectrum = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
        var peakSpectrum = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
        var refDb: (level: Double, bass: Double, treble: Double, mid: Double) = (-45, -45, -45, -45)
        var slowDb: (level: Double, bass: Double, treble: Double, mid: Double) = (-45, -45, -45, -45)
        var peakSinceRead: (level: Double, bass: Double, treble: Double, mid: Double) = (0, 0, 0, 0)
        var levelPrimed = false, beatCount = 0
        var lastLevelAt: Date?, lastBeatWallAt: Date?
        var audioClock = 0.0, lastBeatAt = -1.0, lpSlow = 0.0, lpMid = 0.0
    }

    private let lock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "dali.capture.lifecycle")
    private let recoveryQueue = DispatchQueue(label: "dali.capture.recovery")
    private let activityQueue = DispatchQueue(label: "dali.capture.source-activity", qos: .utility)
    private let analysisQueue = DispatchQueue(label: "dali.analysis", qos: .userInitiated)
    private let makeTap: @Sendable () -> any CaptureTap
    private let observeWake: Bool
    private let beforePublish: (@Sendable () -> Void)?
    private let sourceActivity: @Sendable (ProcessTap.Source) -> Bool?
    private let micInUse: @Sendable (ProcessTap.Source) -> Bool
    private let callPollInterval: Double
    private let stallRebuildAfter: Double
    private let midStreamStallAfter: Double

    private var tap: (any CaptureTap)?
    private var fifo: FIFOWriter?
    private var fifoPathInUse: String?
    private typealias StartParams = (fifoPath: String, muteLocal: Bool, source: ProcessTap.Source)
    private var startParams: StartParams?
    private var wakeObserver: NSObjectProtocol?
    private var silenceTimer: DispatchSourceTimer?
    private var callTimer: DispatchSourceTimer?
    private var callDuck = CallDuck()
    private var desiredMasterGain = 1.0
    private var speakerTest: SpeakerTestSignal.Output?
    private var testSignal = SpeakerTestSignal()
    private var sideFade = 0.0
    private var sideFader = StereoFader()
    private var syncProbe: ActiveSyncProbe?
    private var nextSyncProbeID = 0
    private var sessionGeneration = 0
    private var activeToken = 0
    private var _isRunning = false
    private enum Recovery {
        case wake, stall(String), required(String)
        var reason: String {
            switch self {
            case .wake: "wake"
            case .stall(let message), .required(let message): message
            }
        }
    }
    private var pendingRecovery: Recovery?
    private var recoveryFailures = 0
    private var lastRecoveryMono = -1000.0
    private var stallAttempts = 0
    private var lastBufferMono = 0.0
    private var lastAudibleTapMono = 0.0
    private var publishedBuffers: UInt64 = 0
    private var lastPublicationMono = 0.0
    private var tapLiveMono = 0.0
    private var activityPollPending = false
    private var activityPollMono = -1000.0
    private var sourceActive: Bool?
    private var activityObservedMono = 0.0
    private var sourceExpectedSinceMono = 0.0
    private var lastFillMono = 0.0
    private var feedingSilence = false
    private var targetRatio = 1.0
    private var appliedRatio = 1.0
    private var lastRatio = 1.0
    private var bytesWritten = 0
    private var zeroBufferRun = 0
    private var silentSec = 0.0
    private var sourceSilent = false
    private var heardAudioSinceBuild = false
    private var metrics = MetricsState()
    private var visual = VisualState()
    private let spectrumAnalyzer = SpectrumAnalyzer()
    private let analysisBacklog = Atomic<Int>(0)
    private let visualizationEnabled = Atomic<Bool>(true)

    var onEvent: ((String) -> Void)?
    var onSourceSilenceChanged: ((Bool) -> Void)?

    init(makeTap: @escaping @Sendable () -> any CaptureTap = { ProcessTap() },
         observeWake: Bool = true, beforePublish: (@Sendable () -> Void)? = nil,
         stallRebuildAfter: Double = 4.0, midStreamStallAfter: Double = 2.0,
         sourceActivity: @escaping @Sendable (ProcessTap.Source) -> Bool? = { AudioSourceActivity.isOutputActive(source: $0) },
         micInUse: @escaping @Sendable (ProcessTap.Source) -> Bool = { CallAudio.micInUseByOtherApps(source: $0) },
         callPollInterval: Double = 0.5) {
        self.makeTap = makeTap; self.observeWake = observeWake; self.beforePublish = beforePublish
        self.stallRebuildAfter = stallRebuildAfter
        self.midStreamStallAfter = min(stallRebuildAfter, midStreamStallAfter)
        self.sourceActivity = sourceActivity
        self.micInUse = micInUse; self.callPollInterval = callPollInterval
    }

    private static func monoNow() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    // MARK: - Controls & Properties

    var isCallDucked: Bool { lock.withLock { callDuck.isDucked } }
    var sessionID: Int { lock.withLock { sessionGeneration } }
    var isRunning: Bool { lock.withLock { _isRunning } }
    var zeroBufferStreak: Int { lock.withLock { zeroBufferRun } }
    var heardAudio: Bool { lock.withLock { heardAudioSinceBuild } }
    var digitalSilenceSeconds: Double { lock.withLock { silentSec } }
    var isClockAnchored: Bool { lock.withLock { tap?.clockAnchored ?? false } }
    var totalWritten: Int { lock.withLock { fifo?.writtenBytes ?? 0 } }
    var level: Double { lock.withLock { max(visual.level, visual.peakSinceRead.level) } }
    var bands: (bass: Double, treble: Double) {
        lock.withLock { (max(visual.bass, visual.peakSinceRead.bass), max(visual.treble, visual.peakSinceRead.treble)) }
    }
    var stats: (written: Int, dropped: Int, peakPending: Int, pending: Int?) {
        lock.withLock {
            guard let f = fifo else { return (0, 0, 0, nil) }
            return (f.writtenBytes, f.droppedBytes, f.peakPending, f.pendingBytes)
        }
    }
    var secondsSinceLastBuffer: Double {
        lock.withLock { lastBufferMono > 0 ? max(0, Self.monoNow() - callbackClockStart) : 0 }
    }
    var callbackExpectation: CallbackExpectation {
        lock.withLock { callbackExpectationLocked(now: Self.monoNow()) }
    }
    var publicationProgress: PublicationProgress {
        lock.withLock {
            PublicationProgress(
                generation: activeToken,
                publishedBuffers: _isRunning ? publishedBuffers : 0,
                secondsSinceLastPublication: _isRunning && lastPublicationMono > 0
                    ? max(0, Self.monoNow() - lastPublicationMono) : nil
            )
        }
    }
    private var callbackClockStart: Double { tap != nil ? max(lastBufferMono, tapLiveMono) : lastBufferMono }

    func setSpeakerTest(_ output: SpeakerTestSignal.Output?) {
        lock.withLock {
            if speakerTest == nil, output != nil { testSignal = SpeakerTestSignal() }
            speakerTest = output
        }
    }

    /// Speaker test, -1 left to 1 right. Zero leaves the audio alone.
    func setSideFade(_ position: Double) { lock.withLock { sideFade = position } }

    // Both producers reach this point in FIFO order. Keep the oscillator
    // continuous when the source pauses or the tap changes mid-test.
    private func renderDiagnosticLocked(into data: inout Data) {
        if syncProbe != nil {
            writeSyncProbeLocked(into: &data)
        } else if let speakerTest {
            testSignal.write(speakerTest, into: &data)
        }
        sideFader.apply(sideFade, to: &data)
        guard syncProbe != nil || speakerTest != nil else { return }
        // Advance the test clock even while muted, without leaking a tone.
        if desiredMasterGain == 0 { data.resetBytes(in: 0..<data.count) }
    }
    func setVisualizationEnabled(_ enabled: Bool) { visualizationEnabled.store(enabled, ordering: .relaxed) }
    func setMasterGain(_ value: Double) {
        guard value.isFinite else { return }
        lock.withLock { desiredMasterGain = min(max(value, 0), 1) }
    }
    func setTargetRatio(_ r: Double) {
        guard r.isFinite else { return }
        lock.withLock { targetRatio = min(max(r, 1.0 - Self.driftRail), 1.0 + Self.driftRail) }
    }
    @discardableResult func discardQueuedAudio() -> Int { lock.withLock { fifo?.discardPending() ?? 0 } }

    func startSyncProbe(expectedSession: Int? = nil) -> Int {
        lock.withLock {
            guard _isRunning, expectedSession == nil || sessionGeneration == expectedSession else { return 0 }
            nextSyncProbeID += 1
            syncProbe = ActiveSyncProbe(id: nextSyncProbeID)
            return nextSyncProbeID
        }
    }
    func syncProbeEmission(_ id: Int) -> UInt64? {
        lock.withLock { syncProbe?.id == id ? syncProbe?.emittedHost : nil }
    }
    func stopSyncProbe(id: Int? = nil) {
        lock.withLock {
            if id == nil || id == syncProbe?.id { syncProbe = nil }
        }
    }

    private func writeSyncProbeLocked(into data: inout Data) {
        guard var probe = syncProbe else { return }
        if probe.emittedHost == nil { probe.emittedHost = AudioGetCurrentHostTime() }
        probe.writer.write(into: &data)
        syncProbe = probe
    }

    func readLevels() -> (at: Date?, level: Double, bass: Double, treble: Double, mid: Double,
                          spectrum: [Float], beats: Int, beatAt: Date?) {
        lock.withLock {
            let v = (visual.lastLevelAt,
                     max(visual.level, visual.peakSinceRead.level),
                     max(visual.bass, visual.peakSinceRead.bass),
                     max(visual.treble, visual.peakSinceRead.treble),
                     max(visual.mid, visual.peakSinceRead.mid),
                     zip(visual.spectrum, visual.peakSpectrum).map { max($0, $1) },
                     visual.beatCount, visual.lastBeatWallAt)
            visual.peakSinceRead = (0, 0, 0, 0)
            for i in visual.peakSpectrum.indices { visual.peakSpectrum[i] = 0 }
            return v
        }
    }

    func readMetrics() -> Flight {
        lock.withLock {
            var f = Flight()
            if let t = tap {
                let o = t.overrunCount
                f.tapOverruns = max(0, o - metrics.overrunsSeen)
                metrics.overrunsSeen = o
            }
            f.tapOverruns += metrics.staleConversions
            f.recoveries = metrics.recoveriesAcc
            if let fw = fifo {
                f.written = fw.writtenBytes; f.dropped = fw.droppedBytes
                f.pending = fw.pendingBytes; f.eagain = fw.eagainCount
            }
            f.bufCount = metrics.bufCount; f.maxGapMs = metrics.maxGapMs
            f.convRebuilds = metrics.convRebuilds; f.inFrames = metrics.inFrames
            f.outBytes = metrics.outBytes; f.inRate = metrics.converterInputRate
            f.signalSamples = metrics.signalSamplesAcc
            if metrics.signalSamplesAcc > 0 {
                let n = Double(metrics.signalSamplesAcc)
                f.sourceRMSDBFS = metrics.sourceSquaresAcc > 0 ? 10 * log10(metrics.sourceSquaresAcc / n) : -120
                f.outputRMSDBFS = metrics.outputSquaresAcc > 0 ? 10 * log10(metrics.outputSquaresAcc / n) : -120
            }
            f.ratio = lastRatio
            f.silenceBytes = metrics.silenceBytesAcc
            f.tapRebuilds = metrics.tapRebuildAcc
            let total = metrics.corrByteTot + Double(metrics.silenceBytesAcc)
            f.appliedCorr = total > 0 ? metrics.corrByteSum / total : 0
            let now = Self.monoNow()
            f.intervalSec = max(0.001, now - metrics.lastMetricsMono)
            let keepRate = metrics.converterInputRate, keepOverruns = metrics.overrunsSeen, keepTap = metrics.lastTapNs
            metrics = MetricsState()
            metrics.converterInputRate = keepRate; metrics.overrunsSeen = keepOverruns; metrics.lastTapNs = keepTap
            metrics.lastMetricsMono = now
            return f
        }
    }

    // MARK: - Lifecycle

    func start(fifoPath: String, muteLocal: Bool = false, source: ProcessTap.Source = .system) throws {
        let req = lock.withLock { sessionGeneration }
        try lifecycleQueue.sync { try startOwned(fifoPath: fifoPath, muteLocal: muteLocal, source: source, requestedSession: req) }
    }

    func startAsync(fifoPath: String, muteLocal: Bool = false, source: ProcessTap.Source = .system) async throws {
        let req = lock.withLock { sessionGeneration }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lifecycleQueue.async { [self] in
                do { try startOwned(fifoPath: fifoPath, muteLocal: muteLocal, source: source, requestedSession: req); cont.resume() }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    private func startOwned(fifoPath: String, muteLocal: Bool, source: ProcessTap.Source, requestedSession: Int) throws {
        let setup: (Int, Int, FIFOWriter, FIFOWriter?)? = try lock.withLock {
            guard sessionGeneration == requestedSession else { throw CancellationError() }
            guard !_isRunning else { return nil }   // a second start is a no-op
            sessionGeneration &+= 1; activeToken &+= 1
            let pipe = FIFOWriter(path: fifoPath)
            let stale = fifo
            pipe.beginGeneration(activeToken)
            fifo = pipe; fifoPathInUse = fifoPath; _isRunning = true
            lastFillMono = Self.monoNow(); lastBufferMono = lastFillMono; bytesWritten = 0
            lastAudibleTapMono = 0
            publishedBuffers = 0; lastPublicationMono = 0
            sourceActive = nil; activityObservedMono = 0; sourceExpectedSinceMono = 0; activityPollMono = -1000
            startParams = (fifoPath, muteLocal, source)
            stallAttempts = 0; recoveryFailures = 0; pendingRecovery = nil; metrics.overrunsSeen = 0
            return (sessionGeneration, activeToken, pipe, stale)
        }
        guard let (session, token, pipe, staleFifo) = setup else { return }
        staleFifo?.closePipe()
        let micNow = micInUse(source)
        lock.withLock { if sessionGeneration == session { _ = callDuck.update(micInUse: micNow, now: Self.monoNow()) } }

        let candidate = makeTap()
        attachHandler(to: candidate, pipe: pipe, token: token)
        do {
            try candidate.start(muteLocal: muteLocal, source: source)
            try lock.withLock {
                guard sessionGeneration == session, activeToken == token, _isRunning else { throw CancellationError() }
                tap = candidate; tapLiveMono = Self.monoNow()
                startSilenceKeepaliveLocked(session: session)
                startCallWatchLocked(session: session)
            }
            installWakeObserver()
        } catch {
            candidate.stop(); pipe.closePipe()
            lock.withLock {
                if sessionGeneration == session, activeToken == token {
                    _isRunning = false; tap = nil; fifo = nil; fifoPathInUse = nil; startParams = nil
                }
            }
            throw error
        }
    }

    @discardableResult
    func rebuild(fifoPath: String, muteLocal: Bool, source: ProcessTap.Source,
                 expectedSession: Int? = nil, keepRunningOnFailure: Bool = false) -> Bool {
        let req = expectedSession ?? lock.withLock { sessionGeneration }
        return lifecycleQueue.sync {
            rebuildOwned(fifoPath: fifoPath, muteLocal: muteLocal, source: source,
                         expectedSession: req, keepRunningOnFailure: keepRunningOnFailure)
        }
    }

    func rebuildAsync(fifoPath: String, muteLocal: Bool, source: ProcessTap.Source,
                      expectedSession: Int? = nil, keepRunningOnFailure: Bool = false) async -> Bool {
        let req = expectedSession ?? lock.withLock { sessionGeneration }
        return await withCheckedContinuation { cont in
            lifecycleQueue.async { [self] in
                cont.resume(returning: rebuildOwned(fifoPath: fifoPath, muteLocal: muteLocal, source: source,
                                                    expectedSession: req, keepRunningOnFailure: keepRunningOnFailure))
            }
        }
    }

    private func rebuildOwned(fifoPath: String, muteLocal: Bool, source: ProcessTap.Source,
                              expectedSession: Int, keepRunningOnFailure: Bool) -> Bool {
        let setup: (Int, Int, FIFOWriter, (any CaptureTap)?, Bool)? = lock.withLock {
            guard _isRunning, let pipe = fifo, expectedSession == sessionGeneration, fifoPath == fifoPathInUse else { return nil }
            let oldTap = tap; tap = nil
            startParams = (fifoPath, muteLocal, source)
            activeToken &+= 1; pendingRecovery = nil
            pipe.beginGeneration(activeToken)
            metrics.overrunsSeen = 0; lastRecoveryMono = Self.monoNow()
            metrics.converterInputRate = 0; metrics.tapRebuildAcc += 1
            zeroBufferRun = 0; silentSec = 0
            let wasSilent = sourceSilent; sourceSilent = false; heardAudioSinceBuild = false
            let wasMidStream = stalledMidStreamLocked
            feedingSilence = false; lastFillMono = Self.monoNow(); lastBufferMono = lastFillMono
            lastAudibleTapMono = wasMidStream ? lastBufferMono : 0
            publishedBuffers = 0; lastPublicationMono = 0
            sourceActive = nil; activityObservedMono = 0; sourceExpectedSinceMono = 0; activityPollMono = -1000
            return (sessionGeneration, activeToken, pipe, oldTap, wasSilent)
        }
        guard let (session, token, pipe, oldTap, wasSilent) = setup else { return false }
        if wasSilent { reportSourceSilence(false, token: token) }
        oldTap?.stop()
        guard lock.withLock({ _isRunning && activeToken == token && sessionGeneration == session }) else { return false }

        let candidate = makeTap()
        attachHandler(to: candidate, pipe: pipe, token: token)
        do {
            try candidate.start(muteLocal: muteLocal, source: source)
            let ok = lock.withLock { () -> Bool in
                guard _isRunning, activeToken == token, sessionGeneration == session else { return false }
                tap = candidate; tapLiveMono = Self.monoNow()
                return true
            }
            if !ok { candidate.stop() }
            return ok
        } catch {
            candidate.stop()
            lock.withLock { if sessionGeneration == session, activeToken == token { tap = nil } }
            if !keepRunningOnFailure { stopIfCurrent(session: session, token: token) }
            return false
        }
    }

    func stop() { stopIfCurrent() }

    private func stopIfCurrent(session: Int? = nil, token: Int? = nil) {
        let torn: ((any CaptureTap)?, FIFOWriter?, DispatchSourceTimer?, DispatchSourceTimer?)? = lock.withLock {
            guard session == nil || session == sessionGeneration, token == nil || token == activeToken else { return nil }
            let old = (tap, fifo, silenceTimer, callTimer)
            silenceTimer = nil; callTimer = nil; callDuck = CallDuck()
            sessionGeneration &+= 1; activeToken &+= 1
            tap = nil; fifo = nil; fifoPathInUse = nil; startParams = nil
            pendingRecovery = nil; _isRunning = false
            lastFillMono = 0; lastBufferMono = 0; publishedBuffers = 0; lastPublicationMono = 0
            lastAudibleTapMono = 0
            sourceActive = nil; activityObservedMono = 0; sourceExpectedSinceMono = 0; activityPollMono = -1000
            tapLiveMono = 0; feedingSilence = false; bytesWritten = 0
            targetRatio = 1.0; appliedRatio = 1.0; lastRatio = 1.0
            zeroBufferRun = 0; heardAudioSinceBuild = false; silentSec = 0; sourceSilent = false
            stallAttempts = 0; recoveryFailures = 0
            speakerTest = nil; syncProbe = nil
            sideFade = 0; sideFader = StereoFader()
            metrics = MetricsState(); spectrumAnalyzer.reset()
            // Levels and spectrum reset; beat history and loudness references carry over, as before.
            var fresh = VisualState()
            fresh.beatCount = visual.beatCount; fresh.audioClock = visual.audioClock; fresh.lastBeatAt = visual.lastBeatAt
            fresh.refDb = visual.refDb; fresh.slowDb = visual.slowDb
            visual = fresh
            lifecycleQueue.async { [self] in old.0?.stop(); removeWakeObserver() }
            return old
        }
        guard let (_, oldFifo, timer, calls) = torn else { return }
        timer?.cancel(); calls?.cancel(); oldFifo?.closePipe()
    }

    // MARK: - Self-Healing & Activity

    /// The tap's last buffers carried real sound, so missing callbacks are a stall and not a pause.
    private var stalledMidStreamLocked: Bool {
        lastAudibleTapMono > 0 && lastBufferMono - lastAudibleTapMono <= Self.midStreamWindow
    }

    /// Seconds without an expected callback before the tap is rebuilt. A stall that starts while
    /// sound is playing is audible at once, so it gets the shorter grace; each attempt doubles it.
    private var stallGraceLocked: Double {
        (stalledMidStreamLocked ? midStreamStallAfter : stallRebuildAfter) * pow(2.0, Double(stallAttempts))
    }

    private func callbackExpectationLocked(now: Double) -> CallbackExpectation {
        let inactive = sourceActive == false && activityObservedMono > 0 && now - activityObservedMono <= Self.activityFreshness
        let clock = max(callbackClockStart, sourceExpectedSinceMono)
        return CallbackExpectation(
            sourceIsInactive: inactive,
            secondsMissingExpectedBuffer: !_isRunning || inactive || clock <= 0 ? 0 : max(0, now - clock)
        )
    }

    private func sampleSourceActivity(session: Int) {
        let req: (Int, ProcessTap.Source)? = lock.withLock {
            let now = Self.monoNow()
            guard _isRunning, sessionGeneration == session, let params = startParams,
                  !activityPollPending, now - activityPollMono >= Self.activityPollInterval else { return nil }
            activityPollPending = true; activityPollMono = now
            return (activeToken, params.source)
        }
        guard let (token, source) = req else { return }
        activityQueue.async { [weak self] in
            guard let self else { return }
            let activity = self.sourceActivity(source)
            self.lock.withLock {
                self.activityPollPending = false
                guard self._isRunning, self.sessionGeneration == session, self.activeToken == token else { return }
                let observed = Self.monoNow()
                if activity == false || self.sourceActive == false { self.sourceExpectedSinceMono = observed }
                self.sourceActive = activity; self.activityObservedMono = observed
            }
        }
    }

    private func requestRecovery(_ request: Recovery, after delay: TimeInterval, token: Int? = nil, session: Int? = nil) {
        let job: (Int, Int, Double)? = lock.withLock {
            guard _isRunning,
                  token == nil || token == activeToken,
                  session == nil || session == sessionGeneration else { return nil }
            if pendingRecovery != nil {
                // HAL reports invalidation only once. Upgrade the scheduled
                // health check even if fresh audio has since arrived.
                if case .required = request { pendingRecovery = request }
                return nil
            }
            pendingRecovery = request
            let spacing = min(3.0 * pow(2.0, Double(min(recoveryFailures, 4))), 30.0)
            return (sessionGeneration, activeToken, max(delay, spacing - (Self.monoNow() - lastRecoveryMono)))
        }
        guard let (s, t, wait) = job else { return }
        recoveryQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.runRecovery(session: s, token: t)
        }
    }

    private func runRecovery(session: Int, token: Int) {
        guard let (p, initial) = lock.withLock({ () -> (StartParams, Recovery)? in
            guard _isRunning, sessionGeneration == session, activeToken == token,
                  let startParams, let pendingRecovery else { return nil }
            return (startParams, pendingRecovery)
        }) else { return }
        onEvent?("capture_recovery: \(initial.reason)")
        let attempted: Bool? = lifecycleQueue.sync {
            let reason = lock.withLock { () -> String? in
                guard _isRunning, activeToken == token, sessionGeneration == session, let request = pendingRecovery else { return nil }
                switch request {
                case .wake:
                    if Self.monoNow() - callbackClockStart < 0.5 { pendingRecovery = nil; return nil }
                case .stall:
                    let exp = callbackExpectationLocked(now: Self.monoNow())
                    guard !exp.sourceIsInactive, exp.secondsMissingExpectedBuffer > stallGraceLocked else {
                        pendingRecovery = nil; return nil
                    }
                    stallAttempts += 1
                case .required: break
                }
                return request.reason
            }
            guard let reason else { return nil }
            FileHandle.standardError.write(Data("CaptureController: rebuilding tap (\(reason))\n".utf8))
            return rebuildOwned(fifoPath: p.fifoPath, muteLocal: p.muteLocal, source: p.source,
                                expectedSession: session, keepRunningOnFailure: true)
        }
        guard let ok = attempted else {
            onEvent?("capture_recovery_skipped: source idle, fresh callbacks, or replaced session")
            return
        }
        let failures: Int? = lock.withLock {
            guard _isRunning && sessionGeneration == session && activeToken == token &+ 1 else { return nil }
            metrics.recoveriesAcc += 1
            recoveryFailures = ok ? 0 : recoveryFailures + 1
            return ok ? nil : recoveryFailures
        }
        if let failures {
            let backoff = min(2.0 * pow(2.0, Double(min(failures - 1, 4))), 30.0)
            onEvent?("capture_recovery_failed: retry in \(Int(backoff))s")
            requestRecovery(.required("retry after failed rebuild"), after: backoff, token: token &+ 1)
        }
    }

    private func installWakeObserver() {
        guard observeWake, wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.requestRecovery(.wake, after: 2.5) }
    }
    private func removeWakeObserver() {
        if let o = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        wakeObserver = nil
    }

    // MARK: - Audio Pipeline

    private func attachHandler(to tap: any CaptureTap, pipe: FIFOWriter, token: Int) {
        tap.onInvalidated = { [weak self] reason in
            guard let self, self.lock.withLock({ self.activeToken == token }) else { return }
            self.requestRecovery(.required(reason), after: 1.0, token: token)
        }
        var conv: FormatConverter?
        var varispeed = Varispeed()
        tap.onBuffer = { [weak self] buffer in
            guard let self else { return }
            let began = Self.monoNow()
            guard let (gain, resumedAfterGap) = self.lock.withLock({ () -> (Double, Bool)? in
                guard self._isRunning, self.activeToken == token else { return nil }
                return (self.desiredMasterGain * self.callDuck.gain,
                        self.lastBufferMono > 0 && began - self.lastBufferMono > 0.12)
            }) else { return }

            var rebuilt = false
            if conv == nil || !(conv!.accepts(buffer.format)) {
                conv = FormatConverter(from: buffer.format, initialGain: conv?.appliedMasterGain ?? gain)
                varispeed.reset(); rebuilt = true
            }
            if resumedAfterGap { varispeed.reset(); conv?.fadeInNextBuffer() }
            guard let converted = conv?.convert(buffer, masterGain: gain) else { return }
            let sourceHasAudio = !(conv?.outputWasSilent ?? true)

            guard let rawRatio = self.lock.withLock({ () -> Double? in
                guard self._isRunning, self.activeToken == token else { return nil }
                let dtBuf = min(max(Double(buffer.frameLength) / max(buffer.format.sampleRate, 1), 0), 0.25)
                let step = Self.driftSlewPerSec * dtBuf
                if self.appliedRatio < self.targetRatio { self.appliedRatio = min(self.appliedRatio + step, self.targetRatio) }
                else if self.appliedRatio > self.targetRatio { self.appliedRatio = max(self.appliedRatio - step, self.targetRatio) }
                return self.appliedRatio
            }) else { return }

            let ratio = abs(rawRatio - 1.0) < Self.driftDeadzone ? 1.0 : rawRatio
            var data = varispeed.process(converted, ratio: ratio)
            guard !data.isEmpty else { return }

            self.beforePublish?()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            self.lock.withLock {
                guard self._isRunning, self.activeToken == token else { return }
                let finishedAt = Self.monoNow()
                guard finishedAt - began <= 0.25 else { self.metrics.staleConversions += 1; return }
                self.lastBufferMono = finishedAt; self.publishedBuffers &+= 1; self.lastPublicationMono = finishedAt
                if sourceHasAudio { self.lastAudibleTapMono = finishedAt }
                self.stallAttempts = 0; self.bytesWritten += data.count; self.lastRatio = ratio
                self.metrics.corrByteSum += (ratio - 1.0) * Double(data.count)
                self.metrics.corrByteTot += Double(data.count)
                if self.metrics.lastTapNs != 0, nowNs >= self.metrics.lastTapNs {
                    self.metrics.maxGapMs = max(self.metrics.maxGapMs, Double(nowNs - self.metrics.lastTapNs) / 1_000_000)
                }
                self.metrics.lastTapNs = nowNs; self.metrics.bufCount += 1
                self.metrics.inFrames += Int(buffer.frameLength); self.metrics.outBytes += data.count
                if let conv {
                    let c = conv.signalSampleCount
                    self.metrics.signalSamplesAcc += c
                    self.metrics.sourceSquaresAcc += conv.sourceMeanSquare * Double(c)
                    self.metrics.outputSquaresAcc += conv.outputMeanSquare * Double(c)
                }
                if rebuilt { self.metrics.convRebuilds += 1; self.metrics.converterInputRate = buffer.format.sampleRate }
                self.renderDiagnosticLocked(into: &data)
                pipe.write(data, generation: token)
                if let flipped = self.recordSourceSilenceLocked(hasAudio: sourceHasAudio,
                        seconds: Double(data.count) / Double(Self.bytesPerSecond), fromTap: true) {
                    self.reportSourceSilence(flipped, token: token)
                }
                if self.visualizationEnabled.load(ordering: .relaxed), self.analysisBacklog.load(ordering: .relaxed) < 8 {
                    _ = self.analysisBacklog.wrappingAdd(1, ordering: .relaxed)
                    self.analyze(data, capturedAt: Date(), session: self.sessionGeneration, token: token)
                }
            }
        }
    }

    private func recordSourceSilenceLocked(hasAudio: Bool, seconds: Double, fromTap: Bool) -> Bool? {
        if hasAudio {
            zeroBufferRun = 0; heardAudioSinceBuild = true; silentSec = 0
            if sourceSilent { sourceSilent = false; return false }
        } else {
            if fromTap { zeroBufferRun += 1 }
            silentSec += seconds
            if !sourceSilent && silentSec >= Self.silenceCutDelaySec { sourceSilent = true; return true }
        }
        return nil
    }

    private func reportSourceSilence(_ silent: Bool, token: Int) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cb = self.lock.withLock {
                self._isRunning && self.activeToken == token && self.sourceSilent == silent ? self.onSourceSilenceChanged : nil
            }
            cb?(silent)
        }
    }

    private func analyze(_ data: Data, capturedAt: Date, session: Int, token: Int) {
        analysisQueue.async { [weak self] in
            guard let self else { return }
            defer { _ = self.analysisBacklog.wrappingSubtract(1, ordering: .relaxed) }
            guard let (oldLpSlow, oldLpMid) = self.lock.withLock({ () -> (Double, Double)? in
                guard self._isRunning, self.sessionGeneration == session, self.activeToken == token else { return nil }
                return (self.visual.lpSlow, self.visual.lpMid)
            }) else { return }

            let (instant, bass, treble, mid, lpSlow, lpMid) = data.withUnsafeBytes { raw -> (Double, Double, Double, Double, Double, Double) in
                let s16 = raw.bindMemory(to: Int16.self)
                guard !s16.isEmpty else { return (0, 0, 0, 0, oldLpSlow, oldLpMid) }
                var sumSq = 0.0, bassAcc = 0.0, trebAcc = 0.0, midAcc = 0.0, n = 0.0
                var lpS = oldLpSlow, lpM = oldLpMid, i = 0
                while i < s16.count {
                    let x = Double(s16[i]) / 32768.0
                    sumSq += x * x
                    lpS += 0.066 * (x - lpS); lpM += 0.55 * (x - lpM)
                    bassAcc += lpS * lpS
                    let hi = x - lpM; trebAcc += hi * hi
                    let midV = lpM - lpS; midAcc += midV * midV
                    n += 1; i += 8
                }
                func db(_ acc: Double) -> Double {
                    guard n > 0 else { return -120 }
                    let rms = (acc / n).squareRoot()
                    return rms > 0 ? 20 * log10(rms) : -120
                }
                return (db(sumSq), db(bassAcc), db(trebAcc), db(midAcc), lpS, lpM)
            }
            let bands = data.withUnsafeBytes { self.spectrumAnalyzer.push(stereo: $0.bindMemory(to: Int16.self)) }
            self.lock.withLock {
                guard self._isRunning, self.sessionGeneration == session, self.activeToken == token else { return }
                // Work on a copy: passing two fields of self.visual inout while reading it trips Swift's exclusivity check.
                var v = self.visual
                defer { self.visual = v }
                v.lpSlow = lpSlow; v.lpMid = lpMid
                let dt = data.count > 0 ? Double(data.count) / 176_400.0 : 0.0105
                let aSlow = 1 - exp(-dt / 1.0)
                let primed = v.levelPrimed
                func band(_ x: Double, _ slow: inout Double, _ ref: inout Double) -> (Double, Double) {
                    let d = max(x, -90)
                    if !primed { slow = d; ref = d }
                    slow += (d - slow) * aSlow
                    ref = max(d, ref - 0.07, -45)
                    let loud = max(0, min(1, 1 + (d - ref) / 20))
                    let onset = max(0, min(1, (d - slow) / 5))
                    return (max(0, min(1, 0.28 * loud + 0.72 * onset)), onset)
                }
                let (l, _) = band(instant, &v.slowDb.level, &v.refDb.level)
                let (b, bOnset) = band(bass, &v.slowDb.bass, &v.refDb.bass)
                let (t, _) = band(treble, &v.slowDb.treble, &v.refDb.treble)
                let (m, _) = band(mid, &v.slowDb.mid, &v.refDb.mid)
                v.levelPrimed = true; v.lastLevelAt = capturedAt
                v.audioClock += dt
                if bOnset > 0.55, v.audioClock - v.lastBeatAt > 0.22 {
                    v.lastBeatAt = v.audioClock
                    v.beatCount &+= 1; v.lastBeatWallAt = capturedAt
                }
                v.level = l > v.level ? l : v.level * 0.86 + l * 0.14
                v.bass = b > v.bass ? b : v.bass * 0.82 + b * 0.18
                v.treble = t > v.treble ? t : v.treble * 0.84 + t * 0.16
                v.mid = m > v.mid ? m : v.mid * 0.84 + m * 0.16
                if let bands {
                    for i in bands.indices where i < v.spectrum.count {
                        v.spectrum[i] = bands[i] > v.spectrum[i] ? bands[i] : v.spectrum[i] * 0.8 + bands[i] * 0.2
                        v.peakSpectrum[i] = max(v.peakSpectrum[i], bands[i])
                    }
                }
                v.peakSinceRead = (max(v.peakSinceRead.level, l), max(v.peakSinceRead.bass, b),
                                   max(v.peakSinceRead.treble, t), max(v.peakSinceRead.mid, m))
            }
        }
    }

    // MARK: - Timers (Call Ducking & Silence Keepalive)

    private func startCallWatchLocked(session: Int) {
        guard callTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dali.calls"))
        t.schedule(deadline: .now() + callPollInterval, repeating: callPollInterval, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self, let ctx = self.lock.withLock({ () -> (Int, ProcessTap.Source)? in
                guard self.sessionGeneration == session, self._isRunning, let s = self.startParams?.source else { return nil }
                return (self.activeToken, s)
            }) else { return }
            let inUse = self.micInUse(ctx.1)
            let event: String? = self.lock.withLock {
                guard self.sessionGeneration == session, self.activeToken == ctx.0, self._isRunning else { return nil }
                guard self.callDuck.update(micInUse: inUse, now: Self.monoNow()) else { return nil }
                return self.callDuck.isDucked ? "call_duck: excluded call active, background room lowered"
                                              : "call_duck_released: excluded call inactive, room restored"
            }
            if let event { self.onEvent?(event) }
        }
        t.resume(); callTimer = t
    }

    private func startSilenceKeepaliveLocked(session: Int) {
        guard silenceTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dali.silence", qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let (shouldPoll, stallReason): (Bool, String?) = self.lock.withLock {
                guard self.sessionGeneration == session, let f = self.fifo, self._isRunning, self.lastBufferMono > 0 else { return (false, nil) }
                let now = Self.monoNow()
                var fill = 0
                if now - self.lastBufferMono > 0.12 {
                    let quantum = Self.bytesPerSecond / 20
                    if !self.feedingSilence {
                        self.feedingSilence = true; self.lastFillMono = now; fill = quantum
                    } else {
                        let gap = min(max(now - self.lastFillMono, 0), 1.0)
                        var bytes = Int(gap * Double(Self.bytesPerSecond))
                        bytes -= bytes % 4
                        fill = min(max(bytes, 0), quantum)
                        if fill > 0 { self.lastFillMono += Double(fill) / Double(Self.bytesPerSecond) }
                    }
                } else {
                    self.feedingSilence = false; self.lastFillMono = self.lastBufferMono
                }
                if fill > 0 {
                    self.bytesWritten += fill; self.metrics.silenceBytesAcc += fill
                    var zeros = Data(count: fill)
                    self.renderDiagnosticLocked(into: &zeros)
                    f.write(zeros)
                    let token = self.activeToken
                    if let flipped = self.recordSourceSilenceLocked(hasAudio: false, seconds: Double(fill) / Double(Self.bytesPerSecond), fromTap: false) {
                        self.reportSourceSilence(flipped, token: token)
                    }
                    if self.visualizationEnabled.load(ordering: .relaxed), self.analysisBacklog.load(ordering: .relaxed) < 8 {
                        _ = self.analysisBacklog.wrappingAdd(1, ordering: .relaxed)
                        self.analyze(zeros, capturedAt: Date(), session: session, token: token)
                    }
                }
                var stall: String?
                let silentFor = self.callbackExpectationLocked(now: now).secondsMissingExpectedBuffer
                if self.tap != nil, self.pendingRecovery == nil, self.stallAttempts < 2,
                   silentFor > self.stallGraceLocked {
                    stall = String(format: "no tap callbacks for %.0fs", silentFor)
                }
                return (self.sourceActive == nil || (now - self.lastBufferMono) >= 0.8, stall)
            }
            if shouldPoll { self.sampleSourceActivity(session: session) }
            if let stallReason { self.requestRecovery(.stall(stallReason), after: 0, session: session) }
        }
        t.resume(); silenceTimer = t
    }
}
