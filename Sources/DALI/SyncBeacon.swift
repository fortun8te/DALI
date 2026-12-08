import Foundation
import Network

@MainActor
final class SyncBeacon {
    static let port: UInt16 = 3697
    static let extensionTTL: TimeInterval = 70

    private static let maxConnections = 24
    private static let maxRequestBytes = 16384
    private static let requestDeadline: TimeInterval = 4

    private struct Inflight {
        let conn: NWConnection
        let deadline: DispatchWorkItem
    }

    private var listener: NWListener?
    private var wanted = false
    private var restartTask: Task<Void, Never>?
    private var restartDelay: Duration = .seconds(1)
    private var inflight: [Int: Inflight] = [:]
    private var nextConnectionID = 0

    private(set) var streaming = false
    private(set) var delayMs = 0
    private(set) var seenExtensionVersion: String?
    private(set) var seenExtensionBuild = ""
    private var seenExtensionAt = Date.distantPast
    private var extensionExpiry: Task<Void, Never>?

    var onCut: ((Bool) -> Void)?
    var onNow: ((String) -> Void)?
    var onExtensionSeen: ((String?) -> Void)?

    func publish(streaming: Bool, delaySeconds: Double?) {
        self.streaming = streaming
        guard streaming, let delay = delaySeconds, delay.isFinite, delay > 0 else {
            delayMs = 0
            return
        }
        delayMs = Int((min(max(delay, 0.05), 4.0) * 1000).rounded())
    }

    func start() {
        wanted = true
        guard listener == nil, let port = NWEndpoint.Port(rawValue: Self.port) else { return }
        do {
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: port)
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    Task { @MainActor in
                        guard let self, self.listener === l else { return }
                        self.restartDelay = .seconds(1)
                    }
                case .failed, .cancelled:
                    Task { @MainActor in
                        guard let self, self.listener === l else { return }
                        self.listener = nil
                        l.cancel()
                        self.scheduleRestart()
                    }
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in
                    guard let self else { conn.cancel(); return }
                    self.accept(conn)
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            listener = nil
            scheduleRestart()
        }
    }

    func stop() {
        wanted = false
        restartTask?.cancel(); restartTask = nil
        listener?.cancel(); listener = nil
        for id in Array(inflight.keys) { finish(id) }
        extensionExpiry?.cancel(); extensionExpiry = nil
    }

    private func scheduleRestart() {
        guard wanted, restartTask == nil else { return }
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, .seconds(30))
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.restartTask = nil
            if self.wanted { self.start() }
        }
    }

    private func noteExtension(query: Substring) {
        var version: String?, build = ""
        for pair in query.split(separator: "&") {
            if pair.hasPrefix("v=") { version = String(pair.dropFirst(2)).removingPercentEncoding }
            else if pair.hasPrefix("b=") { build = String(pair.dropFirst(2)).removingPercentEncoding ?? "" }
        }
        guard let v = version?.prefix(32), !v.isEmpty, v.allSatisfy({ $0.isNumber || $0 == "." }) else { return }
        let changed = seenExtensionVersion != String(v)
        seenExtensionVersion = String(v)
        seenExtensionBuild = String(build.prefix(32))
        seenExtensionAt = Date()
        extensionExpiry?.cancel()
        extensionExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.extensionTTL))
            guard !Task.isCancelled, let self,
                  Date().timeIntervalSince(self.seenExtensionAt) >= Self.extensionTTL - 0.5 else { return }
            self.seenExtensionVersion = nil
            self.seenExtensionBuild = ""
            self.onExtensionSeen?(nil)
        }
        if changed { onExtensionSeen?(seenExtensionVersion) }
    }

    private func handle(path: String, authorized: Bool) {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        if authorized, parts.count > 1 { noteExtension(query: Substring(parts[1])) }
        switch parts.first ?? "/" {
        case "/cut":    onCut?(true)
        case "/resume": onCut?(false)
        case "/now":
            if parts.count > 1,
               let q = parts[1].split(separator: "&").first(where: { $0.hasPrefix("d=") }),
               let json = String(q.dropFirst(2)).removingPercentEncoding {
                onNow?(json)
            }
        default: break
        }
    }

    private func accept(_ conn: NWConnection) {
        guard inflight.count < Self.maxConnections else { conn.cancel(); return }
        nextConnectionID &+= 1
        let id = nextConnectionID
        let deadline = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.finish(id) } }
        inflight[id] = Inflight(conn: conn, deadline: deadline)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestDeadline, execute: deadline)
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor in self?.finish(id) } }
            else if case .cancelled = state { Task { @MainActor in self?.finish(id) } }
        }
        conn.start(queue: .main)
        receive(conn, id: id, accumulated: Data())
    }

    private func finish(_ id: Int) {
        guard let entry = inflight.removeValue(forKey: id) else { return }
        entry.deadline.cancel()
        entry.conn.stateUpdateHandler = nil
        entry.conn.cancel()
    }

    private func receive(_ conn: NWConnection, id: Int, accumulated: Data) {
        let room = Self.maxRequestBytes - accumulated.count
        guard room > 0 else { finish(id); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: room) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.inflight[id] != nil else { return }
                guard error == nil else { self.finish(id); return }
                var bytes = accumulated
                if let data { bytes.append(data) }
                if let end = bytes.range(of: Data("\r\n\r\n".utf8)) {
                    guard let header = String(data: bytes[..<end.upperBound], encoding: .utf8) else {
                        self.reply(Self.bad(400, "Bad Request"), to: id)
                        return
                    }
                    do {
                        let req = try SyncHTTPRequest(header: header)
                        self.handle(path: req.target, authorized: req.authorizedControl)
                        self.reply(self.response(origin: req.origin), to: id)
                    } catch {
                        self.reply(Self.bad(403, "Forbidden"), to: id)
                    }
                } else if complete || bytes.count >= Self.maxRequestBytes {
                    self.finish(id)
                } else {
                    self.receive(conn, id: id, accumulated: bytes)
                }
            }
        }
    }

    private static func bad(_ code: Int, _ text: String) -> Data {
        Data("HTTP/1.1 \(code) \(text)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    private func reply(_ data: Data, to id: Int) {
        guard let entry = inflight[id] else { return }
        entry.conn.send(content: data, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.finish(id) }
        })
    }

    private static var cachedBundledVersion: (value: String, at: Date)?
    private static var bundledExtensionVersion: String {
        if let c = cachedBundledVersion, Date().timeIntervalSince(c.at) < 30 { return c.value }
        let v = readBundledExtensionVersion()
        cachedBundledVersion = (v, Date())
        return v
    }

    private static func readBundledExtensionVersion() -> String {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("ChromeExtension/manifest.json"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = manifest["version"] as? String,
              let installedData = try? Data(contentsOf: ExtensionInstaller.installURL.appendingPathComponent("manifest.json")),
              let installed = try? JSONSerialization.jsonObject(with: installedData) as? [String: Any],
              installed["version"] as? String == version else { return "" }
        return version
    }

    private func response(origin: String?) -> Data {
        let payload: [String: Any] = [
            "app": "DALI", "protocolVersion": 1,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            "capabilities": ["status", "audio-cut", "now-playing"],
            "extensionVersion": seenExtensionVersion ?? "",
            "extensionBuild": seenExtensionBuild,
            "bundledExtensionVersion": Self.bundledExtensionVersion,
            "streaming": streaming, "delayMs": delayMs
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        var head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n"
        if let origin { head += "Access-Control-Allow-Origin: \(origin)\r\nVary: Origin\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
