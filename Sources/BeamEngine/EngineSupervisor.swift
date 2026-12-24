import Foundation
import Darwin
import SQLite3
import os

public struct OwnToneConfig: Sendable {
    public let rootDir: URL
    public let port: Int
    public let websocketPort: Int
    public let startBufferMs: Int

    public init(rootDir: URL, port: Int = 3689, websocketPort: Int = 3688, startBufferMs: Int = 700) {
        self.rootDir = rootDir; self.port = port; self.websocketPort = websocketPort; self.startBufferMs = startBufferMs
    }

    public var etcDir: URL { rootDir.appendingPathComponent("etc") }
    public var varDir: URL { rootDir.appendingPathComponent("var") }
    public var cacheDir: URL { varDir.appendingPathComponent("cache") }
    public var logFile: URL { varDir.appendingPathComponent("owntone.log") }
    public var dbFile: URL { varDir.appendingPathComponent("songs3.db") }
    public var mediaDir: URL { rootDir.appendingPathComponent("media") }
    public var pipePath: URL { mediaDir.appendingPathComponent("beam.pipe") }
    public var confFile: URL { etcDir.appendingPathComponent("owntone.conf") }
    public var musicDir: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSString(string: "~/Music").expandingTildeInPath)
    }

    func engineArguments(for binary: URL) -> [String] {
        ["-f", "-c", confFile.path, "-s", Self.sqliteExtension(for: binary).path, "-w", Self.webRoot(for: binary).path]
    }

    static func sqliteExtension(for binary: URL) -> URL {
        binary.deletingLastPathComponent().appendingPathComponent("lib/owntone-sqlext.so")
    }

    static func webRoot(for binary: URL) -> URL {
        let helperDir = binary.deletingLastPathComponent()
        let helpers = helperDir.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        if helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents" {
            return contents.appendingPathComponent("Resources/OwnTone")
        }
        return helperDir.appendingPathComponent("htdocs")
    }

    private static func quoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        return "\"\(escaped)\""
    }

    public var rendered: String {
        // A fast scan still opens directories. Skip the protected Apple
        // Music package itself before OwnTone opens it inside a transaction.
        let skipInitialScan = FileManager.default.fileExists(atPath: dbFile.path)
        return """
        general {
            uid = \(Self.quoted(NSUserName()))
            db_path = \(Self.quoted(dbFile.path))
            logfile = \(Self.quoted(logFile.path))
            cache_dir = \(Self.quoted(cacheDir.path))
            loglevel = info
            trusted_networks = { "localhost" }
            websocket_interface = "lo0"
            websocket_port = \(websocketPort)
            ipv6 = no
            start_buffer_ms = \(startBufferMs)
        }
        library {
            name = "Beam"
            port = \(port)
            directories = { \(Self.quoted(mediaDir.path)), \(Self.quoted(musicDir.path)) }
            filepath_ignore = { "[.]musiclibrary$", "[.]musiclibrary/" }
            pipe_autostart = true
            filescan_disable = \(skipInitialScan ? "true" : "false")
            pipe_sample_rate = 44100
            pipe_bits_per_sample = 16
        }
        audio {
            type = "disabled"
        }
        sqlite {
            vacuum = false
        }
        """
    }

    public func materialize() throws {
        let fm = FileManager.default
        for dir in [etcDir, varDir, cacheDir, mediaDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var st = stat()
        if lstat(pipePath.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFIFO {
            try fm.removeItem(at: pipePath)
        }
        if !fm.fileExists(atPath: pipePath.path) {
            guard mkfifo(pipePath.path, 0o644) == 0 || errno == EEXIST else {
                throw BeamAPIError(what: "mkfifo failed errno \(errno)")
            }
        }
        try rendered.write(to: confFile, atomically: true, encoding: .utf8)
    }
}

public actor EngineSupervisor {
    public enum State: Equatable, Sendable { case stopped, starting, running, failed(String) }
    private enum KillKind { case stop, respawn }

    struct Runtime: Sendable {
        var tcpAccepts: @Sendable (Int) -> Bool = { EngineSupervisor.tcpAccepts(port: $0) }
        var ptpPortsAreFree: @Sendable () -> Bool = { EngineSupervisor.ptpPortsAreFree() }
        var reap: @Sendable (String, TimeInterval) -> [Int32] = { EngineSupervisor.reapEngines(matchingConfig: $0, graceSeconds: $1) }
        var clearClock: @Sendable () -> Void = { _ = shm_unlink("/airptp_shm") }
        var ptpTimeout: TimeInterval = 12
        var terminateGrace: TimeInterval = 11
    }

    private let binary: URL
    private var config: OwnToneConfig
    private let api: BeamAPI
    private let lifecycle = EngineLifecycleGate()
    private let runtime: Runtime
    private let log = Logger(subsystem: "beam.engine", category: "supervisor")

    public private(set) var ptpAvailable = true
    public private(set) var state: State = .stopped
    public var onStateChange: (@Sendable (State) -> Void)?
    public private(set) var resumePlaybackOnRestart = false
    private var resumeRevision = 0

    private var process: Process?
    private var deathTimes: [Date] = []
    private var forcedRespawnTimes: [Date] = []
    private var intentionalStop = false
    private var requestedKills: [Int: KillKind] = [:]
    private var stopEpoch = 0
    private var startTask: Task<Void, Error>?
    private var engineGeneration = 0
    private var databaseNeedsCheck = true
    private var spawnedAt: Date?
    private var quickDeaths = 0
    private var logTask: Task<Void, Never>?

    private static let ptpPorts: [UInt16] = [319, 320]
    private static let startupTimeoutSeconds: TimeInterval = 12
    private static let wedgeGraceSeconds: TimeInterval = 2

    public init(binary: URL, config: OwnToneConfig) {
        self.binary = binary; self.config = config; self.api = BeamAPI(port: config.port); self.runtime = Runtime()
    }

    init(binary: URL, config: OwnToneConfig, api: BeamAPI, runtime: Runtime) {
        self.binary = binary; self.config = config; self.api = api; self.runtime = runtime
    }

    deinit {
        logTask?.cancel()
        if let p = process, p.isRunning { p.terminate() }
    }

    public func updateConfig(_ c: OwnToneConfig) { config = c }
    public func setResumePlayback(_ on: Bool) {
        guard resumePlaybackOnRestart != on else { return }
        resumeRevision &+= 1
        resumePlaybackOnRestart = on
    }
    public func setStateHandler(_ handler: @escaping @Sendable (State) -> Void) { onStateChange = handler }

    private func transition(_ new: State) { state = new; onStateChange?(new) }
    private func isFailed(_ s: State) -> Bool { if case .failed = s { return true }; return false }

    private func rotateEngineLogIfNeeded(maxBytes: UInt64 = 24 * 1024 * 1024) {
        let fm = FileManager.default, url = config.logFile
        let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        guard size >= maxBytes else { return }
        let previous = URL(fileURLWithPath: url.path + ".1")
        do {
            try? fm.removeItem(at: previous)
            try fm.moveItem(at: url, to: previous)
            log.info("rotated OwnTone log at \(size) bytes")
        } catch {
            log.error("could not rotate OwnTone log: \(error.localizedDescription)")
        }
    }

    private func startLogWatch() {
        logTask?.cancel()
        logTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 600_000_000_000) } catch { return }
                await self?.trimLiveLog()
            }
        }
    }

    private func trimLiveLog(maxBytes: UInt64 = 96 * 1024 * 1024) {
        guard process != nil else { return }
        let fm = FileManager.default, url = config.logFile
        let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        guard size >= maxBytes else { return }
        let previous = URL(fileURLWithPath: url.path + ".1")
        try? fm.removeItem(at: previous)
        do { try fm.copyItem(at: url, to: previous) }
        catch { log.error("could not archive live OwnTone log: \(error.localizedDescription)"); return }
        if truncate(url.path, 0) == 0 { log.info("truncated live OwnTone log at \(size) bytes") }
    }

    nonisolated static func databaseIsHealthy(at url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        if size == 0 { return true }
        guard let fh = FileHandle(forReadingAtPath: url.path) else { return true }
        let head = (try? fh.read(upToCount: 16)) ?? Data()
        try? fh.close()
        guard head == Data("SQLite format 3\0".utf8) else { return false }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let openRC = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK else { return openRC != SQLITE_CORRUPT && openRC != SQLITE_NOTADB }
        sqlite3_create_collation(db, "DAAP", SQLITE_UTF8, nil) { _, lenA, a, lenB, b in
            let common = Int(min(lenA, lenB))
            let order = common > 0 ? memcmp(a, b, common) : 0
            if order != 0 { return order < 0 ? -1 : 1 }
            return lenA == lenB ? 0 : (lenA < lenB ? -1 : 1)
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let prepRC = sqlite3_prepare_v2(db, "PRAGMA quick_check(1)", -1, &stmt, nil)
        guard prepRC == SQLITE_OK else { return prepRC != SQLITE_CORRUPT && prepRC != SQLITE_NOTADB }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard let text = sqlite3_column_text(stmt, 0) else { return true }
            return String(cString: text) == "ok"
        case SQLITE_CORRUPT, SQLITE_NOTADB: return false
        default: return true
        }
    }

    nonisolated static func shouldDiscardLibrary(afterQuickDeaths deaths: Int, libraryIsHealthy: Bool) -> Bool {
        deaths >= 3 && !libraryIsHealthy
    }

    private func discardDatabase(reason: String) {
        let fm = FileManager.default, dir = config.varDir
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix("songs3.db.corrupt") {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        let aside = dir.appendingPathComponent("songs3.db.corrupt-\(Int(Date().timeIntervalSince1970))")
        try? fm.moveItem(at: config.dbFile, to: aside)
        for suffix in ["-wal", "-shm", "-journal"] { try? fm.removeItem(atPath: config.dbFile.path + suffix) }
        log.error("discarded OwnTone database (\(reason)); it will be rebuilt")
    }

    private static func udpPortIsBindable(_ port: UInt16) -> Bool {
        udpPortIsBindable(port, family: AF_INET) && udpPortIsBindable(port, family: AF_INET6)
    }

    private static func udpPortIsBindable(_ port: UInt16, family: Int32) -> Bool {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let rc: Int32
        if family == AF_INET6 {
            var yes: Int32 = 1
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        return rc == 0 || errno == EACCES || errno == EPERM
    }

    private static func ptpPortsAreFree() -> Bool { ptpPorts.allSatisfy { udpPortIsBindable($0) } }

    private func waitForPTPPorts(stepMs: Int = 250) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(runtime.ptpTimeout))
        while true {
            try Task.checkCancellation()
            if runtime.ptpPortsAreFree() { return true }
            if clock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(stepMs))
        }
    }

    nonisolated static func tcpAccepts(port: Int, timeoutMs: Int32 = 300) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(truncatingIfNeeded: port).bigEndian
        addr.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return false }
        var err: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0
    }

    @discardableResult
    public nonisolated static func reapEngines(matchingConfig confPath: String, graceSeconds: TimeInterval) -> [Int32] {
        let pids = enginePids(matching: confPath)
        guard !pids.isEmpty else { return [] }
        for pid in pids where isMatchingEngine(pid, confPath: confPath) { kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(graceSeconds)
        var alive = pids
        while !alive.isEmpty && Date() < deadline {
            usleep(50_000)
            alive = alive.filter { isMatchingEngine($0, confPath: confPath) }
        }
        alive = alive.filter { isMatchingEngine($0, confPath: confPath) }
        for pid in alive { kill(pid, SIGKILL) }
        let killDeadline = Date().addingTimeInterval(1.0)
        while alive.contains(where: { isMatchingEngine($0, confPath: confPath) }) && Date() < killDeadline { usleep(20_000) }
        return alive
    }

    nonisolated static func pids(named name: String) -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", name]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let me = getpid()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 != me }
    }

    private nonisolated static func enginePids(matching confPath: String) -> [Int32] {
        pids(named: "owntone").filter { isMatchingEngine($0, confPath: confPath) }
    }

    nonisolated static func processArguments(of pid: Int32) -> (executable: String, argv: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return nil }
        bytes = Array(bytes.prefix(size))
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc >= 0, argc <= 4096 else { return nil }
        var offset = MemoryLayout<Int32>.size
        func readString() -> String? {
            guard offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0) else { return nil }
            defer { offset = end + 1 }
            return String(bytes: bytes[offset..<end], encoding: .utf8)
        }
        guard let executable = readString() else { return nil }
        while offset < bytes.count && bytes[offset] == 0 { offset += 1 }
        var argv: [String] = []
        for _ in 0..<Int(argc) {
            guard let arg = readString() else { return nil }
            argv.append(arg)
        }
        return (executable, argv)
    }

    private nonisolated static func isMatchingEngine(_ pid: Int32, confPath: String) -> Bool {
        guard let info = processArguments(of: pid) else { return false }
        return matchesOwnTone(executablePath: info.executable, arguments: Array(info.argv.dropFirst()), configPath: confPath)
    }

    static func matchesOwnTone(executablePath: String, arguments: [String], configPath: String) -> Bool {
        let binary = URL(fileURLWithPath: executablePath)
        let original = ["-f", "-c", configPath]
        let sqliteOnly = original + ["-s", OwnToneConfig.sqliteExtension(for: binary).path]
        let bundled = sqliteOnly + ["-w", OwnToneConfig.webRoot(for: binary).path]
        return binary.lastPathComponent == "owntone"
            && (arguments == original || arguments == sqliteOnly || arguments == bundled)
    }

    public func start() async throws {
        let epoch = stopEpoch
        while true {
            let task: Task<Void, Error>
            if let inFlight = startTask {
                task = inFlight
            } else {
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
        let epoch = stopEpoch
        if process == nil {
            let killed = runtime.reap(config.confFile.path, 2.5)
            if !killed.isEmpty {
                log.error("reaped \(killed.count) orphaned engine(s) that ignored SIGTERM: \(killed.map(String.init).joined(separator: ","))")
            }
        }
        if let process, process.isRunning { return }
        process = nil
        for attempt in 0..<10 {
            if !runtime.tcpAccepts(config.port) { break }
            _ = runtime.reap(config.confFile.path, 0.4)
            try await Task.sleep(nanoseconds: 400_000_000)
            if attempt == 9 {
                transition(.failed("another audio engine is holding the port and refuses to quit"))
                throw BeamAPIError(what: "port \(config.port) occupied by a foreign engine")
            }
        }
        if stopEpoch != epoch { throw CancellationError() }
        intentionalStop = false
        transition(.starting)
        do {
            ptpAvailable = try await waitForPTPPorts()
            guard ptpAvailable else {
                throw BeamAPIError(what: "PTP ports are still held; refusing to overlap audio engines")
            }
            if stopEpoch != epoch { throw CancellationError() }
            runtime.clearClock()
            api.suspendSession()
            await api.waitForDrain()
            try Task.checkCancellation()
            if stopEpoch != epoch { throw CancellationError() }
            rotateEngineLogIfNeeded()
            if databaseNeedsCheck {
                databaseNeedsCheck = false
                if !Self.databaseIsHealthy(at: config.dbFile) { discardDatabase(reason: "failed integrity check") }
            }
            try config.materialize()
            let p = Process()
            p.executableURL = binary
            p.arguments = config.engineArguments(for: binary)
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.qualityOfService = .userInteractive
            engineGeneration += 1
            let generation = engineGeneration
            p.terminationHandler = { [weak self] proc in
                let status = proc.terminationStatus, signaled = proc.terminationReason == .uncaughtSignal
                Task { await self?.handleDeath(generation: generation, status: status, signaled: signaled) }
            }
            try p.run()
            process = p
            spawnedAt = Date()
            var listenerReady = false
            let deadline = Date().addingTimeInterval(Self.startupTimeoutSeconds)
            while true {
                if stopEpoch != epoch { throw CancellationError() }
                guard p.isRunning, process === p else {
                    transition(.failed("engine exited during startup"))
                    throw BeamAPIError(what: "engine exited during startup")
                }
                if runtime.tcpAccepts(config.port) {
                    if !listenerReady { api.resumeSession(); listenerReady = true }
                    if await api.isUp(deadline: 3) {
                        if stopEpoch != epoch { throw CancellationError() }
                        guard p.isRunning, process === p else { continue }
                        transition(.running); startLogWatch()
                        return
                    }
                }
                if Date() >= deadline { break }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            transition(.failed("engine did not answer within \(Int(Self.startupTimeoutSeconds))s"))
            intentionalStop = true
            api.suspendSession()
            await stopProcess(kind: .stop)
            throw BeamAPIError(what: "engine start timeout")
        } catch {
            if error is CancellationError { throw error }
            if !isFailed(state) { transition(.failed("engine could not start: \(error)")) }
            throw error
        }
    }

    private func handleDeath(generation: Int, status: Int32, signaled: Bool) async {
        let kind = requestedKills.removeValue(forKey: generation)
        guard generation == engineGeneration else {
            log.info("ignoring death of superseded engine (generation \(generation), exit \(status))")
            return
        }
        process = nil; api.suspendSession(); logTask?.cancel(); logTask = nil
        if kind == .stop || (kind == nil && intentionalStop) {
            if intentionalStop && !isFailed(state) { transition(.stopped) }
            return
        }
        let wasForced = kind == .respawn
        let epoch = stopEpoch
        let intent = resumeRevision
        var backoff: UInt64 = 300_000_000
        if !wasForced {
            if signaled || status != 0 { databaseNeedsCheck = true }
            let lived = spawnedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            quickDeaths = lived < 20 ? quickDeaths + 1 : 0
            if quickDeaths >= 3 {
                let healthy = Self.databaseIsHealthy(at: config.dbFile)
                if Self.shouldDiscardLibrary(afterQuickDeaths: quickDeaths, libraryIsHealthy: healthy) {
                    discardDatabase(reason: "engine died at startup \(quickDeaths) times in a row (last exit \(status))")
                } else {
                    log.error("engine died at startup \(self.quickDeaths) times in a row (last exit \(status)) but the library passes its integrity check; keeping it")
                }
                quickDeaths = 0
            }
            deathTimes.append(Date())
            deathTimes = deathTimes.filter { $0 > Date().addingTimeInterval(-60) }
            if deathTimes.count > 3 {
                transition(.failed("engine crashed \(deathTimes.count) times in a minute (last exit \(status))"))
                return
            }
            backoff = [500_000_000, 2_000_000_000, 5_000_000_000][min(deathTimes.count - 1, 2)]
        } else {
            forcedRespawnTimes.append(Date())
            forcedRespawnTimes = forcedRespawnTimes.filter { $0 > Date().addingTimeInterval(-600) }
            if forcedRespawnTimes.count > 4 {
                transition(.failed("engine wedged \(forcedRespawnTimes.count) times in 10 minutes — something is persistently wrong (check the log)"))
                return
            }
        }
        try? await Task.sleep(nanoseconds: backoff)
        guard !intentionalStop, epoch == stopEpoch, generation == engineGeneration, process == nil else { return }
        try? await start()
        guard !wasForced else { return }
        let replacement = engineGeneration
        let apiEpoch = api.sessionEpoch
        // A stop or a new room may share the same running engine. Discovery
        // belongs only to the session that requested this automatic replay.
        func mayReplay() -> Bool {
            !Task.isCancelled && state == .running && epoch == stopEpoch && !intentionalStop
                && resumePlaybackOnRestart && resumeRevision == intent
                && replacement == engineGeneration && api.sessionEpoch == apiEpoch
        }
        for attempt in 0..<3 {
            guard mayReplay() else { return }
            let uri = try? await api.pipeTrackURI(named: "beam.pipe")
            guard mayReplay() else { return }
            if let uri {
                try? await api.playPipe(uri: uri, expectedEpoch: apiEpoch)
                return
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
    }

    private func stopProcess(kind: KillKind, graceSeconds: TimeInterval? = nil) async {
        logTask?.cancel(); logTask = nil
        guard let child = process else { return }
        requestedKills[engineGeneration] = kind
        let exited = await ManagedChildTermination.stop(child, graceSeconds: graceSeconds ?? runtime.terminateGrace)
        if exited {
            if child.terminationReason == .uncaughtSignal, child.terminationStatus == SIGKILL {
                log.error("engine required SIGKILL after graceful shutdown deadline")
            }
            if process === child { process = nil }
        } else {
            transition(.failed("engine did not exit after shutdown"))
        }
    }

    public func stop() async {
        stopEpoch += 1
        let epoch = stopEpoch
        intentionalStop = true
        api.suspendSession()
        startTask?.cancel()
        await lifecycle.acquire()
        await stopProcess(kind: .stop)
        await api.waitForDrain()
        if epoch == stopEpoch, process == nil { transition(.stopped) }
        await lifecycle.release()
    }

    public func restart(resettingBudgets: Bool = true) async throws {
        let epoch = stopEpoch + 1
        await stop()
        guard epoch == stopEpoch else { throw CancellationError() }
        if resettingBudgets { deathTimes = []; forcedRespawnTimes = []; quickDeaths = 0 }
        try await start()
    }

    public func killForRespawn() async {
        guard !intentionalStop, process != nil else { return }
        api.suspendSession()
        await lifecycle.acquire()
        if !intentionalStop {
            await stopProcess(kind: .respawn, graceSeconds: Self.wedgeGraceSeconds)
            await api.waitForDrain()
        }
        await lifecycle.release()
    }
}
