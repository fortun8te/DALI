import Foundation

public struct RoomVolumeSpeaker: Equatable, Sendable {
    public var id: String
    public var slider: Double
    public var gain: Double
    public var enabled: Bool
    public var curve: SpeakerLevelCurve?
    public var trim: Double
    public var masterCurve: SpeakerLevelCurve?
    /// Share of the finished level, for the speaker test. It can only turn a speaker down.
    public var fade: Double

    public init(id: String, slider: Double, gain: Double = 1, enabled: Bool = true,
                curve: SpeakerLevelCurve? = nil, trim: Double = 0, masterCurve: SpeakerLevelCurve? = nil,
                fade: Double = 1) {
        self.id = id; self.slider = slider; self.gain = gain; self.enabled = enabled
        self.curve = curve; self.trim = trim; self.masterCurve = masterCurve; self.fade = fade
    }
}

public struct RoomVolumePlan: Equatable, Sendable {
    public let hardware: [String: Int]
    public let pcmGain: Double
}

public enum RoomVolumePolicy {
    public static let masterExponent = 1.0
    public static let trimRange: ClosedRange<Double> = -30...30

    public static func plan(speakers: [RoomVolumeSpeaker], ceiling: Double,
                            systemMaster: Double? = nil, muted: Bool = false) -> RoomVolumePlan {
        let ceiling = bounded(ceiling, fallback: 40, lower: 1, upper: 100)
        let master = systemMaster.map { bounded($0, fallback: 0, lower: 0, upper: 1) }
        let silent = muted || master == 0
        let curve = master.map { pow($0, masterExponent) }
        var hardware: [String: Int] = [:]
        for speaker in speakers {
            let slider = bounded(speaker.slider, fallback: 0, lower: 0, upper: 100)
            let gain = effectiveGain(for: speaker, systemMaster: master)
            let base = curve.map { slider * $0 * (ceiling / 100) } ?? slider
            let limited = min(min(base * gain, 100), ceiling)
            let level = Int(max(limited, 0).rounded())
            let fade = bounded(speaker.fade, fallback: 1, lower: 0, upper: 1)
            // Zero is mute, so a faded speaker keeps playing until the fader reaches the end.
            let faded = fade == 0 || level == 0 ? 0 : max(1, Int((Double(level) * fade).rounded()))
            hardware[speaker.id] = silent || !speaker.enabled ? 0 : faded
        }
        return RoomVolumePlan(hardware: hardware, pcmGain: silent ? 0 : 1)
    }

    public static func effectiveGain(for speaker: RoomVolumeSpeaker, systemMaster: Double?) -> Double {
        let raw: Double
        if let master = systemMaster, let curve = speaker.masterCurve {
            raw = curve.gain(atMaster: bounded(master, fallback: 0, lower: 0, upper: 1))
        } else if let curve = speaker.curve {
            let master = systemMaster.map { bounded($0, fallback: 0, lower: 0, upper: 1) } ?? 1
            let trim = bounded(speaker.trim, fallback: 0, lower: trimRange.lowerBound, upper: trimRange.upperBound)
            raw = curve.gain(atMaster: master) * (1 + trim / 100)
        } else {
            raw = speaker.gain
        }
        return bounded(raw, fallback: 1, lower: 0.25, upper: 4)
    }

    private static func bounded(_ value: Double, fallback: Double, lower: Double, upper: Double) -> Double {
        value.isFinite ? min(max(value, lower), upper) : fallback
    }
}

public struct SpeakerLevelCurve: Equatable, Sendable {
    public static let stepsPerFullScale = 16.0
    public let knots: [(step: Double, gain: Double)]

    public init?(knots: [(step: Double, gain: Double)]) {
        guard !knots.isEmpty,
              knots.allSatisfy({ $0.step.isFinite && $0.gain.isFinite && $0.gain > 0 }),
              zip(knots, knots.dropFirst()).allSatisfy({ $0.step < $1.step })
        else { return nil }
        self.knots = knots
    }

    public init?(percentPerStep: [Double]) {
        guard !percentPerStep.isEmpty, percentPerStep.count <= 16,
              percentPerStep.allSatisfy({ $0.isFinite && $0 >= 25 && $0 <= 400 })
        else { return nil }
        var knots = percentPerStep.enumerated().map { (step: Double($0.offset + 1), gain: $0.element / 100) }
        if let last = knots.last, last.step < Self.stepsPerFullScale {
            knots.append((step: Self.stepsPerFullScale, gain: last.gain))
        }
        self.init(knots: knots)
    }

    public static func == (lhs: SpeakerLevelCurve, rhs: SpeakerLevelCurve) -> Bool {
        lhs.knots.count == rhs.knots.count
            && zip(lhs.knots, rhs.knots).allSatisfy { $0.step == $1.step && $0.gain == $1.gain }
    }

    public static let michaelD = SpeakerLevelCurve(percentPerStep: [250, 205, 182, 156, 143, 136, 136])!

    public static func builtIn(forSpeakerNamed name: String) -> SpeakerLevelCurve? {
        name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("MICHAEL D") == .orderedSame
            ? michaelD : nil
    }

    public var stepSummary: String {
        var parts: [String] = []
        for (i, knot) in knots.enumerated() {
            if i > 0, i == knots.count - 1, knot.gain == knots[i - 1].gain { break }
            let percent = Int((knot.gain * 100).rounded())
            parts.append(i == 0 ? "Step \(Int(knot.step)) \(percent)%" : "\(Int(knot.step)) \(percent)%")
        }
        return parts.joined(separator: " \u{00B7} ") + " and up"
    }

    public func gain(atMaster master: Double) -> Double {
        let step = (master.isFinite ? min(max(master, 0), 1) : 0) * Self.stepsPerFullScale
        guard let first = knots.first, let last = knots.last else { return 1 }
        if step <= first.step { return first.gain }
        if step >= last.step { return last.gain }
        var i = 0
        while i + 2 < knots.count, knots[i + 1].step <= step { i += 1 }
        let x0 = knots[i], x1 = knots[i + 1]
        let h = x1.step - x0.step, t = (step - x0.step) / h
        let m0 = slope(at: i), m1 = slope(at: i + 1)
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * x0.gain + (t3 - 2 * t2 + t) * h * m0
            + (-2 * t3 + 3 * t2) * x1.gain + (t3 - t2) * h * m1
    }

    private func slope(at i: Int) -> Double {
        func delta(_ k: Int) -> Double {
            (knots[k + 1].gain - knots[k].gain) / (knots[k + 1].step - knots[k].step)
        }
        if knots.count < 2 { return 0 }
        if i == 0 || i == knots.count - 1 {
            let k = i == 0 ? 0 : knots.count - 2
            let d = delta(k), h0 = knots[k + 1].step - knots[k].step
            if knots.count < 3 { return d }
            let k2 = i == 0 ? 1 : knots.count - 3
            let d2 = delta(k2), h1 = knots[k2 + 1].step - knots[k2].step
            var m = ((2 * h0 + h1) * d - h0 * d2) / (h0 + h1)
            if m * d <= 0 { m = 0 }
            else if d * d2 <= 0, abs(m) > 3 * abs(d) { m = 3 * d }
            return m
        }
        let dl = delta(i - 1), dr = delta(i)
        if dl * dr <= 0 { return 0 }
        let hl = knots[i].step - knots[i - 1].step, hr = knots[i + 1].step - knots[i].step
        let w1 = 2 * hr + hl, w2 = hr + 2 * hl
        return (w1 + w2) / (w1 / dl + w2 / dr)
    }
}

public struct SpeakerPreferences {
    public let frontName: String
    public let backName: String
    public let volumeLimit: Double
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        frontName = defaults.string(forKey: "dali.frontName") ?? ""
        backName = defaults.string(forKey: "dali.backName") ?? ""
        volumeLimit = Self.bounded(defaults.object(forKey: "dali.volumeLimit") as? Double, fallback: 40, range: 1...100)
    }

    public func enabled(name: String, primary: Bool) -> Bool {
        defaults.object(forKey: "dali.on.\(name)") as? Bool ?? primary
    }

    public func volume(name: String) -> Double {
        Self.bounded(defaults.object(forKey: "dali.vol.\(name)") as? Double, fallback: 50, range: 0...100)
    }

    public func gain(name: String) -> Double {
        Self.bounded(defaults.object(forKey: "dali.gain.\(name)") as? Double, fallback: 1, range: 0.25...4)
    }

    public func levelCurve(name: String) -> SpeakerLevelCurve? {
        if let saved = defaults.array(forKey: "dali.curve.\(name)") as? [Double],
           let curve = SpeakerLevelCurve(percentPerStep: saved) { return curve }
        return SpeakerLevelCurve.builtIn(forSpeakerNamed: name)
    }

    public func masterCurve(name: String) -> SpeakerLevelCurve? {
        guard let values = defaults.array(forKey: "dali.masterCurve.\(name)") as? [Double] else { return nil }
        return SpeakerLevelCurve(percentPerStep: values)
    }

    public func balanceTrim(name: String) -> Double {
        guard let value = defaults.object(forKey: "dali.balance.\(name)") as? Double, value.isFinite else { return 0 }
        return min(max(value.rounded(), RoomVolumePolicy.trimRange.lowerBound), RoomVolumePolicy.trimRange.upperBound)
    }

    public var rememberedNames: Set<String> {
        let prefix = "dali.on."
        var names = Set([frontName, backName].filter { !$0.isEmpty })
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix(prefix) && (value as? Bool) == true {
            let name = String(key.dropFirst(prefix.count))
            if !name.isEmpty { names.insert(name) }
        }
        return names
    }

    private static func bounded(_ value: Double?, fallback: Double, range: ClosedRange<Double>) -> Double {
        guard let value, value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

public struct SpeakerSessionMembership {
    private var names: Set<String> = []
    public init() {}
    public mutating func retain(_ name: String) { names.insert(name) }
    public mutating func reset() { names.removeAll() }
    public func contains(name: String, enabled: Bool, primary: Bool) -> Bool { enabled || names.contains(name) }
}

public enum RoomVolumeWriteResult: Sendable { case applied, superseded, unknown }

@MainActor
public final class RoomVolumeCoordinator {
    public typealias Write = @Sendable (String, Int) async -> RoomVolumeWriteResult
    public typealias Sleep = @Sendable (Duration) async throws -> Void
    public typealias Now = @MainActor () -> ContinuousClock.Instant
    public struct ObservationToken: Equatable, Sendable { let session: Int; let revision: Int; let writes: Int }
    private struct Waiter {
        let ticket: UUID; let id: String; let value: Int; let session: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let write: Write
    private let sleep: Sleep
    private let minimumSpacing: Duration
    private let now: Now
    private var session = -1, active = false, driverGeneration = 0, revision = 0, writes = 0, urgent = false
    private var desired: [String: Int] = [:], eligible: Set<String> = [], temporary: [String: Int] = [:]
    private var failures: [String: Int] = [:], retryAt: [String: ContinuousClock.Instant] = [:]
    private var waiters: [Waiter] = []
    private var task: Task<Void, Never>?, sleeper: Task<Void, Error>?
    private var repairedMuteMismatch: Set<String> = []
    private var lastPositiveWriteID: String?
    private var lastWriteStart: [String: ContinuousClock.Instant] = [:]
    public private(set) var applied: [String: Int] = [:]
    public private(set) var isWriting = false
    public private(set) var lastCompletionAt = Date.distantPast

    public init(minimumSpacing: Duration = .milliseconds(60),
                now: @escaping Now = { ContinuousClock.now },
                sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
                write: @escaping Write) {
        self.minimumSpacing = minimumSpacing; self.now = now; self.sleep = sleep; self.write = write
    }

    public var observationToken: ObservationToken { ObservationToken(session: session, revision: revision, writes: writes) }

    public func update(session: Int, active: Bool, targets: [String: Int], eligible: Set<String>,
                       urgent: Bool = false, force: Set<String> = []) {
        if self.session != session || !active { invalidate(); self.session = session }
        self.active = active
        guard active else { return }
        let bounded = targets.mapValues { min(max($0, 0), 100) }
        let eligibilityChanged = self.eligible != eligible
        let intentChanged = bounded != desired
        if intentChanged {
            revision += 1
            for (id, value) in bounded where desired[id] != value {
                failures[id] = nil; retryAt[id] = nil
                repairedMuteMismatch.remove(id)
            }
            desired = bounded
        }
        self.eligible = eligible
        for id in force {
            if temporary.removeValue(forKey: id) != nil { revision += 1 }
            applied[id] = nil; failures[id] = nil; retryAt[id] = nil
        }
        self.urgent = self.urgent || urgent
        if intentChanged || eligibilityChanged || urgent || !force.isEmpty { sleeper?.cancel() }
        settleObsoleteWaiters()
        startDriver()
    }

    public func stop(session: Int) { update(session: session, active: false, targets: [:], eligible: []) }

    public func silence(_ id: String, session: Int) async -> Bool {
        guard active, self.session == session, desired[id] != nil else { return false }
        temporary[id] = 0; revision += 1; urgent = true; failures[id] = nil; retryAt[id] = nil; sleeper?.cancel()
        settleObsoleteWaiters()
        return await awaitApplication(id, value: 0, session: session)
    }

    public func releaseHold(_ id: String, session: Int) {
        guard active, self.session == session, temporary.removeValue(forKey: id) != nil else { return }
        revision += 1; failures[id] = nil; retryAt[id] = nil; sleeper?.cancel()
        settleObsoleteWaiters(); startDriver()
    }

    public func restore(_ id: String, session: Int) async -> Bool {
        guard active, self.session == session, let value = desired[id] else { return false }
        temporary[id] = nil; eligible.insert(id); revision += 1; failures[id] = nil; retryAt[id] = nil; sleeper?.cancel()
        settleObsoleteWaiters()
        return await awaitApplication(id, value: value, session: session)
    }

    public func observe(_ values: [String: Int], token: ObservationToken) {
        guard active, !isWriting, token == observationToken else { return }
        for (id, value) in values {
            guard let wanted = desired[id], temporary[id] == nil, eligible.contains(id),
                  value != wanted else { continue }
            // Zero is protocol mute. Command 1 is audible, even though its
            // numerical distance from mute is within the rounding tolerance.
            let muteMismatch = wanted == 0 || value == 0
            guard muteMismatch || abs(value - wanted) > 1 else { continue }
            applied[id] = nil
            guard retryAt[id] == nil else { continue }
            let firstRepair = muteMismatch && repairedMuteMismatch.insert(id).inserted
            let delay = firstRepair ? (wanted == 0 ? 0 : 3) : 30
            retryAt[id] = now().advanced(by: .seconds(delay))
            if firstRepair { sleeper?.cancel() }
        }
        finishSatisfiedWaiters(); startDriver()
    }

    private func invalidate() {
        driverGeneration += 1; sleeper?.cancel(); sleeper = nil; task?.cancel(); task = nil; isWriting = false
        desired.removeAll(); applied.removeAll(); eligible.removeAll(); temporary.removeAll()
        failures.removeAll(); retryAt.removeAll(); urgent = false; revision += 1
        lastPositiveWriteID = nil; lastWriteStart.removeAll(); repairedMuteMismatch.removeAll()
        let old = waiters; waiters.removeAll()
        for waiter in old { waiter.continuation.resume(returning: false) }
    }

    private func target(_ id: String) -> Int? { temporary[id] ?? desired[id] }

    private func awaitApplication(_ id: String, value: Int, session: Int) async -> Bool {
        if applied[id] == value { return true }
        let ticket = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { continuation in
                waiters.append(Waiter(ticket: ticket, id: id, value: value, session: session, continuation: continuation))
                startDriver()
            }
        } onCancel: { Task { @MainActor [weak self] in self?.cancelWaiter(ticket) } }
    }

    private func cancelWaiter(_ ticket: UUID) {
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    private func startDriver() {
        guard active, task == nil else { return }
        let generation = driverGeneration
        task = Task { [weak self] in await self?.drive(generation: generation) }
    }

    private func pendingIDs() -> [String] {
        desired.keys.filter { id in
            guard let value = target(id), applied[id] != value else { return false }
            return value == 0 || eligible.contains(id)
        }.sorted { a, b in
            if (target(a) == 0) != (target(b) == 0) { return target(a) == 0 }
            return a < b
        }
    }

    private func drive(generation: Int) async {
        defer { if generation == driverGeneration { task = nil; isWriting = false } }
        while active, generation == driverGeneration, !Task.isCancelled {
            let ids = pendingIDs()
            guard !ids.isEmpty else { finishSatisfiedWaiters(); return }
            let instant = now()
            let ready = ids.filter { (retryAt[$0] ?? instant) <= instant }
            guard !ready.isEmpty else {
                let wake = ids.compactMap { retryAt[$0] }.min() ?? instant
                do { try await pause(instant.duration(to: wake)) } catch { return }
                continue
            }
            let spaced = ready.filter { id in
                urgent || target(id) == 0 || lastWriteStart[id].map { instant >= $0.advanced(by: minimumSpacing) } ?? true
            }
            guard !spaced.isEmpty else {
                let wake = ready.compactMap { lastWriteStart[$0]?.advanced(by: minimumSpacing) }.min() ?? instant
                do { try await pause(instant.duration(to: wake)) } catch { return }
                continue
            }
            let nextPositive = lastPositiveWriteID.flatMap { previous in spaced.first { $0 > previous } }
            let id = spaced.first { target($0) == 0 } ?? nextPositive ?? spaced[0]
            guard let value = target(id) else { continue }
            let epoch = session
            if value > 0 { lastPositiveWriteID = id }
            // A previous receipt cannot satisfy a new mute while an opposite
            // command is on the wire, even if its response hasn't arrived yet.
            applied[id] = nil
            isWriting = true; writes += 1; lastWriteStart[id] = instant
            let result = await write(id, value)
            guard active, generation == driverGeneration, epoch == session, !Task.isCancelled else { return }
            isWriting = false; lastCompletionAt = Date()
            switch result {
            case .applied:
                applied[id] = value; failures[id] = nil; retryAt[id] = nil
            case .superseded:
                applied[id] = nil
            case .unknown:
                applied[id] = nil
                if target(id) == value {
                    let count = min((failures[id] ?? 0) + 1, 5)
                    failures[id] = count
                    retryAt[id] = now().advanced(by: .seconds(min(30, 3 << min(count - 1, 3))))
                    finishWaiters(id: id, success: false)
                } else {
                    failures[id] = nil; retryAt[id] = nil
                }
            }
            settleObsoleteWaiters(); finishSatisfiedWaiters(); urgent = false
        }
    }

    private func pause(_ duration: Duration) async throws {
        guard duration > .zero else { return }
        let sleep = self.sleep
        let pending = Task { try await sleep(duration) }
        sleeper = pending
        do { try await pending.value } catch { if Task.isCancelled { throw CancellationError() } }
        if sleeper == pending { sleeper = nil }
    }

    private func finishWaiters(id: String, success: Bool) {
        let done = waiters.filter { $0.id == id }; waiters.removeAll { $0.id == id }
        for waiter in done { waiter.continuation.resume(returning: success) }
    }

    private func finishSatisfiedWaiters() {
        let done = waiters.filter { $0.session == session && applied[$0.id] == $0.value }
        waiters.removeAll { $0.session == session && applied[$0.id] == $0.value }
        for waiter in done { waiter.continuation.resume(returning: true) }
    }

    private func settleObsoleteWaiters() {
        // Keep this in step with pendingIDs: losing eligibility can strand
        // a positive restore even when its requested value hasn't changed.
        for i in waiters.indices.reversed() {
            let waiter = waiters[i]
            if waiter.session != session || desired[waiter.id] == nil ||
                target(waiter.id) != waiter.value || (waiter.value > 0 && !eligible.contains(waiter.id)) {
                waiters.remove(at: i).continuation.resume(returning: false)
            }
        }
    }
}

public struct RoomLevelSample {
    public let at: Date
    public let level: Double, bass: Double, treble: Double, mid: Double
    public let spectrum: [Float]
    public let beats: Int
    public let beatAt: Date?

    public init(at: Date, level: Double, bass: Double, treble: Double, mid: Double = 0,
                spectrum: [Float] = [], beats: Int, beatAt: Date?) {
        self.at = at; self.level = level; self.bass = bass; self.treble = treble
        self.mid = mid; self.spectrum = spectrum; self.beats = beats; self.beatAt = beatAt
    }
}

public struct RoomLevelTimeline {
    private var samples: [RoomLevelSample] = []
    private static let hardCapacity = 1_024
    public init() {}

    public mutating func append(_ sample: RoomLevelSample) {
        samples.append(sample)
        if samples.count > Self.hardCapacity { samples.removeFirst(samples.count - Self.hardCapacity) }
    }

    public mutating func latestDue(at now: Date, delay: TimeInterval) -> RoomLevelSample? {
        let delay = delay.isFinite ? min(max(delay, 0), 3_600) : 0
        let due = now.addingTimeInterval(-delay)
        var dueCount = 0
        while dueCount < samples.count, samples[dueCount].at <= due { dueCount += 1 }
        let newest = dueCount > 0 ? samples[dueCount - 1] : nil
        if dueCount > 0 { samples.removeFirst(dueCount) }
        let capacity = min(Self.hardCapacity, max(120, Int(ceil((delay + 0.5) * 60))))
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
        return newest
    }

    public mutating func clear() { samples.removeAll(keepingCapacity: true) }
}

public struct MuteHold: Sendable {
    public static let holdSeconds: TimeInterval = 0.5
    public static let quietEndMaster: Double = 2.0 / 16 + 0.001

    public struct Resolution: Equatable, Sendable {
        public let targets: [String: Int]
        public let recheckAfter: TimeInterval?
    }

    private var lastAudible: [String: Int] = [:]
    private var lastMaster: Double = 1
    private var zeroSince: Date?

    public init() {}

    public mutating func resolve(targets: [String: Int], master: Double?, mutedByOther: Bool,
                                 now: Date) -> Resolution {
        let masterIsZero = master == 0 && !mutedByOther
        let allZero = !targets.isEmpty && targets.values.allSatisfy { $0 == 0 }
        if let master, master > 0 { lastMaster = master }
        guard masterIsZero, allZero else {
            zeroSince = nil; lastAudible = targets
            return Resolution(targets: targets, recheckAfter: nil)
        }
        guard lastAudible.values.contains(where: { $0 > 0 }), lastMaster <= Self.quietEndMaster else {
            return Resolution(targets: targets, recheckAfter: nil)
        }
        let since = zeroSince ?? now; zeroSince = since
        let remaining = Self.holdSeconds - now.timeIntervalSince(since)
        guard remaining > 0 else { return Resolution(targets: targets, recheckAfter: nil) }
        let held = Dictionary(uniqueKeysWithValues: targets.keys.map { ($0, lastAudible[$0] ?? 0) })
        return Resolution(targets: held, recheckAfter: remaining + 0.02)
    }

    public mutating func reset() { lastAudible = [:]; lastMaster = 1; zeroSince = nil }
}

public enum FloorSync {
    public static let writeLatencySeconds: TimeInterval = 0.25
    public static func holdSeconds(roomDelaySeconds: TimeInterval) -> TimeInterval {
        min(max(roomDelaySeconds - writeLatencySeconds, 0), 2)
    }
    public static func shouldHold(previousGain: Double, newGain: Double) -> Bool {
        guard previousGain > 0, newGain > 0 else { return false }
        return abs(newGain - previousGain) > 0.005
    }
}
