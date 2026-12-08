import Foundation
import Darwin

public enum BufferPolicy {
    public static let lossMemorySeconds: TimeInterval = 24 * 3600
    public static let healthyMs = RoomDelayPolicy.automaticStartBufferMs
    public static let weakLinkMs = 800
    public static let weakRSSI = -67

    public static func startBufferMs(rssi: Int?, is24GHz: Bool,
                                     lossRaisedUntil: Date? = nil, now: Date = Date()) -> Int {
        if let lossRaisedUntil, lossRaisedUntil > now { return weakLinkMs }
        guard let rssi, rssi != 0 else { return healthyMs }
        if is24GHz || rssi <= weakRSSI { return weakLinkMs }
        return healthyMs
    }
}

public enum RoomDelayPolicy {
    public static let automaticStartBufferMs = 500
    public static let schedulingLatencyMs = 50.0
    public static let receiverLatencyMs = 250.0

    public static func seconds(startBufferMs: Int, trimMs: Double) -> Double {
        let buffer = Double(min(max(startBufferMs, 500), 3000))
        let trim = trimMs.isFinite ? min(max(trimMs, -400), 400) : 0
        let milliseconds = buffer - schedulingLatencyMs + receiverLatencyMs + trim
        return min(max(milliseconds / 1000, 0.1), 4)
    }
}

public enum StartupTiming {
    public static func processStart(pid: Int32 = getpid()) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    public static func milliseconds(from start: Date, to end: Date = Date()) -> Int {
        let ms = end.timeIntervalSince(start) * 1000
        guard ms.isFinite, ms > 0 else { return 0 }
        return Int(min(ms, Double(Int.max / 2)).rounded())
    }

    public static func label(milliseconds ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
    }
}

extension Output {
    public var isSessionReady: Bool {
        guard selected else { return false }
        if streaming != nil || connected != nil { return (streaming ?? false) || (connected ?? false) }
        return true
    }
}

public enum OutputReadiness {
    public static func missing(
        ids: Set<String>,
        timeout: Duration,
        pollInterval: Duration = .milliseconds(250),
        failFastAfter: Duration? = nil,
        query: @escaping @Sendable () async throws -> [Output]
    ) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var missing = ids
        let began = clock.now
        while !Task.isCancelled, clock.now < deadline {
            let outputs = await withTaskGroup(of: [Output]?.self) { group in
                group.addTask { try? await query() }
                group.addTask { try? await clock.sleep(until: deadline); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let outputs {
                guard !Task.isCancelled, clock.now < deadline else { return missing }
                let ready = Set(outputs.filter(\.isSessionReady).map(\.id))
                missing = ids.subtracting(ready)
                if missing.isEmpty { return [] }
                if let grace = failFastAfter, clock.now >= began.advanced(by: grace) {
                    let asked = outputs.filter { ids.contains($0.id) }
                    if Set(asked.map(\.id)) == ids,
                       asked.allSatisfy({ !$0.selected && $0.connected == false && $0.streaming == false }) {
                        return missing
                    }
                }
            }
            guard !Task.isCancelled, clock.now < deadline else { break }
            let wake = min(clock.now.advanced(by: max(pollInterval, .milliseconds(10))), deadline)
            do { try await clock.sleep(until: wake) } catch { break }
        }
        return missing
    }
}

public struct RoomStartupRecovery {
    private var used = false
    public init() {}

    public mutating func claimReset(ids: Set<String>, missing: Set<String>, outputs: [Output]) -> Bool {
        guard !used, !ids.isEmpty, missing == ids else { return false }
        let requested = outputs.filter { ids.contains($0.id) }
        guard Set(requested.map(\.id)) == ids,
              requested.allSatisfy({ !$0.selected && $0.connected == false && $0.streaming == false }) else {
            return false
        }
        used = true
        return true
    }
}

public struct LatencyBacklogMonitor {
    public static let bytesPerSecond = 176_400.0
    public var thresholdSec = 0.25
    public var sustainSec = 3.0
    public var cooldownSec = 60.0
    public var maxCooldownSec = 1_800.0
    public var repeatWindowSec = 300.0

    private var aboveSec = 0.0
    private var sinceFlushSec = Double.infinity
    private var repeats = 0

    public init() {}

    public mutating func update(dt: Double, pendingBytes: Int, playing: Bool?) -> Bool {
        let dt = dt.isFinite ? min(max(dt, 0), 5) : 1
        sinceFlushSec += dt
        guard let playing else { return false }
        guard playing, Double(max(pendingBytes, 0)) / Self.bytesPerSecond > thresholdSec else {
            aboveSec = 0
            return false
        }
        aboveSec += dt
        guard aboveSec >= sustainSec, sinceFlushSec >= requiredCooldownSec else { return false }
        repeats = sinceFlushSec < requiredCooldownSec + repeatWindowSec ? repeats + 1 : 0
        aboveSec = 0
        sinceFlushSec = 0
        return true
    }

    var requiredCooldownSec: Double {
        min(cooldownSec * pow(2, Double(min(repeats, 10))), maxCooldownSec)
    }
}

public struct DeliveryReport: Equatable, Sendable {
    public let device: String
    public let streaming: Bool
    public let sent: Int
    public let resendRequests: Int
    public let resendPackets: Int
    public let resendSuppressed: Int
    public let sendErrors: Int

    public init(device: String, streaming: Bool = true, sent: Int, resendRequests: Int,
                resendPackets: Int, resendSuppressed: Int, sendErrors: Int) {
        self.device = device; self.streaming = streaming; self.sent = sent
        self.resendRequests = resendRequests; self.resendPackets = resendPackets
        self.resendSuppressed = resendSuppressed; self.sendErrors = sendErrors
    }

    public static func parse(_ line: String) -> DeliveryReport? {
        guard line.contains("AI event=delivery_health") else { return nil }
        func number(_ key: String) -> Int? {
            guard let found = line.range(of: key + "=") else { return nil }
            return Int(line[found.upperBound...].prefix { $0.isNumber })
        }
        guard let open = line.range(of: "device='"),
              let close = line[open.upperBound...].firstIndex(of: "'"),
              let sent = number("sent_30s"), let requests = number("resend_req"),
              let packets = number("resend_pkts"), let suppressed = number("resend_supp"),
              let errors = number("send_err") else { return nil }
        return DeliveryReport(device: String(line[open.upperBound..<close]),
                              streaming: line.contains("state=streaming"),
                              sent: sent, resendRequests: requests, resendPackets: packets,
                              resendSuppressed: suppressed, sendErrors: errors)
    }
}

public struct PacketLossMonitor: Sendable {
    public static let badRequests = 90
    public static let badSuppressed = 20
    public static let severeRequests = 250
    public static let severeSuppressed = 40
    public static let patternSeconds: TimeInterval = 600
    public static let badWindowsNeeded = 2

    private var bad: [Date] = []
    public init() {}

    public static func weight(of report: DeliveryReport) -> Int {
        guard report.streaming else { return 0 }
        if report.resendRequests >= severeRequests || report.resendSuppressed >= severeSuppressed { return 2 }
        if report.resendRequests >= badRequests || report.resendSuppressed >= badSuppressed
            || report.sendErrors >= 1 { return 1 }
        return 0
    }

    public mutating func record(_ report: DeliveryReport, at now: Date) -> Bool {
        bad.removeAll { now.timeIntervalSince($0) > Self.patternSeconds }
        for _ in 0..<Self.weight(of: report) { bad.append(now) }
        return bad.count >= Self.badWindowsNeeded
    }

    public mutating func reset() { bad.removeAll() }
}

actor EngineLifecycleGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !held { held = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { held = false }
        else { waiters.removeFirst().resume() }
    }
}

enum ManagedChildTermination {
    static func stop(_ process: Process, graceSeconds: TimeInterval) async -> Bool {
        await Task.detached { await stopUncancelled(process, graceSeconds: graceSeconds) }.value
    }

    private static func stopUncancelled(_ process: Process, graceSeconds: TimeInterval) async -> Bool {
        guard process.isRunning else { return true }
        guard isSameChild(process) else { return !process.isRunning }
        process.terminate()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(graceSeconds))
        while process.isRunning && clock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        if process.isRunning {
            if isSameChild(process) { kill(process.processIdentifier, SIGKILL) }
            let killDeadline = clock.now.advanced(by: .seconds(1))
            while process.isRunning && clock.now < killDeadline { try? await Task.sleep(for: .milliseconds(20)) }
        }
        return !process.isRunning
    }

    private static func isSameChild(_ process: Process) -> Bool {
        guard let expected = process.executableURL,
              let actual = EngineSupervisor.processArguments(of: process.processIdentifier) else { return false }
        return URL(fileURLWithPath: actual.executable).resolvingSymlinksInPath().path
            == expected.resolvingSymlinksInPath().path
            && Array(actual.argv.dropFirst()) == (process.arguments ?? [])
    }
}
