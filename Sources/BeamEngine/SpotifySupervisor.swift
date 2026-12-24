import Foundation
import os

public actor SpotifySupervisor {
    public enum State: Equatable, Sendable { case stopped, starting, running, failed(String) }

    private let log = Logger(subsystem: "dali.spotify", category: "supervisor")
    private var process: Process?
    private var intentionalStop = false
    private let lifecycle = EngineLifecycleGate()
    private var startTask: Task<Void, Error>?
    private var stopEpoch = 0, startIntent = 0, generation = 0
    var shutdownEpoch: Int { stopEpoch }
    public private(set) var state: State = .stopped
    public var onStateChange: (@Sendable (State) -> Void)?

    public let pipePath: URL
    private let cacheDir: URL
    private let deviceName: String
    private let bitrate: Int
    private let binaryOverride: URL?
    private let waitForStartupPoll: @Sendable () async throws -> Void
    private let reap: @Sendable (String) -> Bool
    private let terminate: @Sendable (Process, TimeInterval) async -> Bool
    private var resolvedBinary: URL?
    private var lastResolveMissAt: Date?

    public init(deviceName: String = "DALI", pipePath: URL, cacheDir: URL, bitrate: Int = 320) {
        self.deviceName = deviceName; self.pipePath = pipePath; self.cacheDir = cacheDir; self.bitrate = bitrate
        self.binaryOverride = nil; self.reap = Self.reapStale
        self.waitForStartupPoll = { try await Task.sleep(for: .milliseconds(250)) }
        self.terminate = { await ManagedChildTermination.stop($0, graceSeconds: $1) }
    }

    init(binary: URL, pipePath: URL, cacheDir: URL,
         waitForStartupPoll: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
         terminate: @escaping @Sendable (Process, TimeInterval) async -> Bool = { await ManagedChildTermination.stop($0, graceSeconds: $1) }) {
        self.deviceName = "DALI test"; self.pipePath = pipePath; self.cacheDir = cacheDir; self.bitrate = 320
        self.binaryOverride = binary; self.reap = { _ in true }; self.terminate = terminate
        self.waitForStartupPoll = waitForStartupPoll
    }

    public func setStateHandler(_ h: @escaping @Sendable (State) -> Void) { onStateChange = h }
    private func transition(_ s: State) { state = s; onStateChange?(s) }
    public var hasActiveProducer: Bool { process != nil }
    public var isLibrespotAvailable: Bool { resolveBinary() != nil }

    private func resolveBinary() -> URL? {
        if let binaryOverride { return binaryOverride }
        if let resolvedBinary, FileManager.default.isExecutableFile(atPath: resolvedBinary.path) { return resolvedBinary }
        if let miss = lastResolveMissAt, Date().timeIntervalSince(miss) < 60 { return nil }
        if let found = locateBinary() { resolvedBinary = found; lastResolveMissAt = nil; return found }
        resolvedBinary = nil; lastResolveMissAt = Date()
        return nil
    }

    private func locateBinary() -> URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/librespot/librespot")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        for p in ["/opt/homebrew/bin/librespot", "/usr/local/bin/librespot"] {
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        let q = Process()
        q.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        q.arguments = ["librespot"]
        let pipe = Pipe()
        q.standardOutput = pipe; q.standardError = FileHandle.nullDevice
        guard (try? q.run()) != nil else { return nil }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        q.waitUntilExit()
        if q.terminationStatus == 0,
           let path = String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty { return URL(fileURLWithPath: path) }
        return nil
    }

    private nonisolated static func reapStale(pipePath: String) -> Bool {
        func ours(_ pid: Int32) -> Bool {
            guard let info = EngineSupervisor.processArguments(of: pid),
                  URL(fileURLWithPath: info.executable).lastPathComponent == "librespot",
                  let i = info.argv.firstIndex(of: "--device"), i + 1 < info.argv.count else { return false }
            return info.argv[i + 1] == pipePath
        }
        var stale = EngineSupervisor.pids(named: "librespot").filter(ours)
        guard !stale.isEmpty else { return true }
        for pid in stale { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(1.5)
        while !stale.isEmpty && Date() < deadline { usleep(50_000); stale = stale.filter(ours) }
        for pid in stale where ours(pid) { kill(pid, SIGKILL) }
        let killDeadline = Date().addingTimeInterval(1)
        while stale.contains(where: ours) && Date() < killDeadline { usleep(20_000) }
        return !stale.contains(where: ours)
    }

    public func start() async throws {
        startIntent += 1
        let epoch = stopEpoch
        while true {
            let task: Task<Void, Error>
            if let pending = startTask { task = pending }
            else {
                task = Task {
                    await self.lifecycle.acquire()
                    do {
                        try Task.checkCancellation()
                        try await self.performStart()
                        await self.lifecycle.release()
                    } catch {
                        await self.lifecycle.release()
                        throw error
                    }
                }
                startTask = task
            }
            do {
                try await task.value
                // A stop can arrive after launch succeeds but before this
                // caller gets the actor back to publish that success.
                guard epoch == stopEpoch else { throw CancellationError() }
                if startTask == task { startTask = nil }
                return
            } catch is CancellationError {
                if startTask == task { startTask = nil }
                if epoch != stopEpoch { throw CancellationError() }
            } catch {
                if startTask == task { startTask = nil }
                throw error
            }
        }
    }

    private func performStart() async throws {
        if let process, process.isRunning { return }
        if process == nil, state == .running { return }
        process = nil; intentionalStop = false; transition(.starting)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: nil)
        guard let bin = resolveBinary() else {
            log.info("librespot not found — using Spotify app tap fallback")
            transition(.running)
            return
        }
        guard reap(pipePath.path) else {
            transition(.failed("previous Spotify receiver did not exit"))
            throw BeamAPIError(what: "previous Spotify receiver did not exit")
        }
        let p = Process()
        p.executableURL = bin
        p.arguments = [
            "--name", deviceName, "--device-type", "speaker", "--bitrate", "\(bitrate)",
            "--cache", cacheDir.path, "--backend", "pipe", "--device", pipePath.path,
            "--initial-volume", "18", "--volume-ctrl", "linear", "--autoplay", "--dither", "none",
        ]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        generation += 1
        let gen = generation
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { await self?.handleDeath(generation: gen, status: status) }
        }
        do { try p.run() } catch {
            log.error("librespot start failed: \(error.localizedDescription)")
            transition(.failed(error.localizedDescription))
            throw error
        }
        process = p
        for _ in 0..<4 {
            try await waitForStartupPoll()
            guard gen == generation, !intentionalStop else { throw CancellationError() }
            if !p.isRunning { break }
        }
        guard gen == generation, !intentionalStop else { throw CancellationError() }
        if p.isRunning {
            transition(.running)
            log.info("librespot running as '\(self.deviceName)' → pipe \(self.pipePath.path)")
            return
        }
        transition(.failed("librespot exited immediately"))
        throw BeamAPIError(what: "librespot exited immediately")
    }

    private func handleDeath(generation gen: Int, status: Int32) async {
        guard gen == generation else { return }
        process = nil
        if intentionalStop { transition(.stopped); return }
        log.error("librespot died status=\(status) — will restart on next DALI start")
        transition(.failed("librespot died \(status)"))
    }

    public func stop() async {
        stopEpoch += 1
        let epoch = stopEpoch
        intentionalStop = true
        startTask?.cancel()
        await lifecycle.acquire()
        if let child = process {
            let exited = await terminate(child, 2)
            if exited { if process === child { process = nil } }
            else { transition(.failed("librespot did not exit after shutdown")) }
        }
        if epoch == stopEpoch, process == nil { transition(.stopped) }
        await lifecycle.release()
    }

    public func stopConfirmed() async -> Bool {
        let intent = startIntent
        await stop()
        return process == nil && state == .stopped && intent == startIntent
    }
}
