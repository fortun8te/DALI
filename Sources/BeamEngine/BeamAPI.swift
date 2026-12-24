import Foundation
import os

public struct Output: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let type: String
    public var selected: Bool
    public var connected: Bool?
    public var streaming: Bool?
    public var volume: Int
    public var offset_ms: Int?
    public var channel_mix: Int?
    public var rear_direct: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, name, type, selected, connected, streaming, volume, offset_ms, channel_mix, rear_direct
    }

    public init(id: String, name: String, type: String, selected: Bool, connected: Bool? = nil,
                streaming: Bool? = nil, volume: Int, offset_ms: Int? = nil,
                channel_mix: Int? = nil, rear_direct: Bool? = nil) {
        self.id = id; self.name = name; self.type = type; self.selected = selected
        self.connected = connected; self.streaming = streaming; self.volume = volume
        self.offset_ms = offset_ms; self.channel_mix = channel_mix; self.rear_direct = rear_direct
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        selected = (try? c.decodeIfPresent(Bool.self, forKey: .selected)) ?? false
        connected = try? c.decodeIfPresent(Bool.self, forKey: .connected)
        streaming = try? c.decodeIfPresent(Bool.self, forKey: .streaming)
        volume = (try? c.decodeIfPresent(Int.self, forKey: .volume)) ?? 0
        offset_ms = try? c.decodeIfPresent(Int.self, forKey: .offset_ms)
        channel_mix = try? c.decodeIfPresent(Int.self, forKey: .channel_mix)
        rear_direct = try? c.decodeIfPresent(Bool.self, forKey: .rear_direct)
    }
}

public struct PlayerState: Codable, Equatable, Sendable {
    public let state: String
    public let volume: Int
    public let item_progress_ms: Int?
    public let item_id: Int?
    public let item_length_ms: Int?

    enum CodingKeys: String, CodingKey { case state, volume, item_progress_ms, item_id, item_length_ms }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(String.self, forKey: .state)
        volume = (try? c.decodeIfPresent(Int.self, forKey: .volume)) ?? 0
        item_progress_ms = try? c.decodeIfPresent(Int.self, forKey: .item_progress_ms)
        item_id = try? c.decodeIfPresent(Int.self, forKey: .item_id)
        item_length_ms = try? c.decodeIfPresent(Int.self, forKey: .item_length_ms)
    }
}

public struct LibraryAlbum: Codable, Identifiable, Equatable, Sendable {
    public let id: String, name: String, artist: String?, uri: String
}

public struct QueueItem: Codable, Identifiable, Equatable, Sendable {
    public let id: Int, title: String?, artist: String?, album: String?, length_ms: Int?, uri: String?
}

public struct BeamAPIError: LocalizedError, CustomStringConvertible {
    public let what: String
    public var description: String { "BeamAPI: \(what)" }
    public var errorDescription: String? { what }
}

private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

public enum BeamWriteResult: Equatable, Sendable { case applied, superseded, unknown }

public enum BeamRequestError: Error, Equatable, Sendable, LocalizedError {
    case superseded, queueFull, sessionInvalidated, deadlineExceeded
    public var errorDescription: String? {
        switch self {
        case .superseded: "A newer command replaced this queued request."
        case .queueFull: "The engine request queue is full."
        case .sessionInvalidated: "The engine session changed before this request completed."
        case .deadlineExceeded: "The engine did not reply before the caller's deadline."
        }
    }
}

public struct BeamAPI: Sendable {
    public let baseURL: URL
    private let lane: RequestLane

    public var sessionEpoch: UInt64 { lane.sessionEpoch }
    @discardableResult public func invalidateSession() -> UInt64 { lane.invalidateSession() }
    func suspendSession() { lane.suspendSession() }
    func resumeSession() { lane.resumeSession() }
    func waitForDrain() async { await lane.waitForDrain() }

    static let readDeadline: TimeInterval = 6
    static let writeDeadline: TimeInterval = 15

    public init(port: Int = 3689) {
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        lane = RequestLane.shared(port: port)
    }

    init(port: Int = 0, lane: RequestLane) {
        baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.lane = lane
    }

    public func holdOff(for seconds: TimeInterval) { lane.holdOff(seconds) }

    private func request(_ method: String, _ path: String, body: Data? = nil,
                         deadline: TimeInterval? = nil, coalesceKey: String? = nil,
                         epoch: UInt64? = nil) async throws -> Data {
        try Task.checkCancellation()
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        if let q = path.firstIndex(of: "?") {
            comps.path = String(path[..<q])
            comps.percentEncodedQuery = String(path[path.index(after: q)...])
        } else {
            comps.path = path
        }
        guard let url = comps.url else { throw BeamAPIError(what: "bad path \(path)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let limit = deadline ?? (method == "GET" ? Self.readDeadline : Self.writeDeadline)
        let kind: String? = method == "GET" ? nil : (coalesceKey?.split(separator: ":").first.map(String.init)
            ?? (path.hasPrefix("/api/outputs") ? "select" : "player"))
        return try await lane.send(req, deadline: limit, epoch: epoch ?? sessionEpoch,
                                   coalesceKey: coalesceKey, writeKind: kind)
    }

    private func putJSON(_ path: String, _ object: [String: Any], coalesceKey: String? = nil) async throws {
        let body = try JSONSerialization.data(withJSONObject: object)
        _ = try await request("PUT", path, body: body, coalesceKey: coalesceKey)
    }

    public func isUp(deadline: TimeInterval? = nil) async -> Bool {
        (try? await request("GET", "/api/config", deadline: deadline)) != nil
    }

    public func outputs() async throws -> [Output] {
        struct Wrapper: Decodable { let outputs: [Lossy<Output>] }
        return try JSONDecoder().decode(Wrapper.self, from: try await request("GET", "/api/outputs")).outputs.compactMap(\.value)
    }

    public func setOutputs(ids: [String]) async throws {
        try await putJSON("/api/outputs/set", ["outputs": ids], coalesceKey: "select:room")
    }

    public func setSelected(outputID: String, selected: Bool) async throws {
        try await putJSON("/api/outputs/\(outputID)", ["selected": selected], coalesceKey: "select:\(outputID)")
    }

    public func recentWrites(window: TimeInterval = 60) -> [String: Int] { lane.recentWrites(window: window) }
    public var totalWrites: Int { lane.totalWrites }

    public func setVolume(outputID: String, volume: Int) async throws {
        try await putJSON("/api/outputs/\(outputID)", ["volume": max(0, min(100, volume))], coalesceKey: "volume:\(outputID)")
    }

    public func setVolumeConfirmed(outputID: String, volume: Int) async -> BeamWriteResult {
        let epoch = sessionEpoch
        do {
            try await setVolume(outputID: outputID, volume: volume)
            return epoch == sessionEpoch ? .applied : .unknown
        } catch BeamRequestError.superseded { return .superseded }
        catch { return .unknown }
    }

    public func setOffset(outputID: String, offsetMs: Int) async throws {
        try await putJSON("/api/outputs/\(outputID)", ["offset_ms": max(-250, min(250, offsetMs))], coalesceKey: "offset:\(outputID)")
    }

    public func setChannelMix(outputID: String, mix: Int) async throws {
        try await putJSON("/api/outputs/\(outputID)", ["channel_mix": (0...2).contains(mix) ? mix : 0], coalesceKey: "channelmix:\(outputID)")
    }

    public func setRearDirect(_ on: Bool, outputID: String) async throws {
        try await putJSON("/api/outputs/\(outputID)", ["rear_direct": on])
    }

    public func setTestCircle(_ on: Bool, outputID: String) async throws {
        try await putJSON("/api/outputs/\(outputID)", ["test_circle": on])
    }

    public func setMasterVolume(_ volume: Int) async throws {
        _ = try await request("PUT", "/api/player/volume?volume=\(max(0, min(100, volume)))", coalesceKey: "volume:master")
    }

    public func pipeTrackURI(named name: String) async throws -> String? {
        struct Track: Codable { let title: String; let uri: String }
        struct Items: Codable { let items: [Track] }
        struct Wrapper: Codable { let tracks: Items }
        let data = try await request("GET", "/api/search?type=tracks&query=\(name)")
        return try JSONDecoder().decode(Wrapper.self, from: data).tracks.items.first { $0.title == name }?.uri
    }

    public func playPipe(uri: String, expectedEpoch: UInt64? = nil) async throws {
        let epoch = expectedEpoch ?? sessionEpoch
        _ = try await request("POST", "/api/queue/items/add?uris=\(uri)&clear=true", epoch: epoch)
        _ = try await request("PUT", "/api/player/play", epoch: epoch)
    }

    public func pause(deadline: TimeInterval? = nil) async throws { _ = try await request("PUT", "/api/player/pause", deadline: deadline) }
    public func stop() async throws { _ = try await request("PUT", "/api/player/stop") }
    public func rescan() async throws { _ = try await request("PUT", "/api/update") }
    public func play() async throws { _ = try await request("PUT", "/api/player/play") }
    public func next() async throws { _ = try await request("PUT", "/api/player/next") }
    public func previous() async throws { _ = try await request("PUT", "/api/player/previous") }

    public func playerState(deadline: TimeInterval? = nil) async throws -> PlayerState {
        try JSONDecoder().decode(PlayerState.self, from: try await request("GET", "/api/player", deadline: deadline))
    }

    public func albums() async throws -> [LibraryAlbum] {
        struct Wrapper: Codable { let items: [LibraryAlbum] }
        return try JSONDecoder().decode(Wrapper.self, from: try await request("GET", "/api/library/albums")).items
    }

    public func queue() async throws -> [QueueItem] {
        struct Wrapper: Codable { let items: [QueueItem] }
        return try JSONDecoder().decode(Wrapper.self, from: try await request("GET", "/api/queue")).items
    }

    public func playUris(_ uris: String, shuffle: Bool = false) async throws {
        let path = "/api/queue/items/add?uris=\(uris)&clear=true&playback=start" + (shuffle ? "&shuffle=true" : "")
        _ = try await request("POST", path)
    }

    public func playExpression(_ expr: String, shuffle: Bool = false) async throws {
        let e = expr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? expr
        let path = "/api/queue/items/add?expression=\(e)&clear=true&playback=start" + (shuffle ? "&shuffle=true" : "")
        _ = try await request("POST", path)
    }

    public func releaseOutputsForQuit(timeout: TimeInterval = 1.5) {
        let deadline = Date().addingTimeInterval(timeout)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let calls: [(String, Data?)] = [
            ("/api/player/stop", nil),
            ("/api/outputs/set", try? JSONSerialization.data(withJSONObject: ["outputs": [String]()])),
        ]
        for (path, body) in calls {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.05 else { return }
            var req = URLRequest(url: baseURL.appendingPathComponent(path))
            req.httpMethod = "PUT"; req.httpBody = body; req.timeoutInterval = remaining
            let done = DispatchSemaphore(value: 0)
            session.dataTask(with: req) { _, _, _ in done.signal() }.resume()
            _ = done.wait(timeout: .now() + remaining)
        }
    }
}

protocol BeamHTTPTransport: Sendable {
    func send(_ request: URLRequest, epoch: UInt64) async throws -> Data
}

actor URLSessionBeamTransport: BeamHTTPTransport {
    private var pool: (epoch: UInt64, session: URLSession)?

    func session(for epoch: UInt64) -> URLSession {
        if let pool, pool.epoch == epoch { return pool.session }
        pool?.session.finishTasksAndInvalidate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 1
        config.httpShouldUsePipelining = false
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        pool = (epoch, session)
        return session
    }

    func send(_ request: URLRequest, epoch: UInt64) async throws -> Data {
        let (data, response) = try await session(for: epoch).data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BeamAPIError(what: "\(request.httpMethod ?? "GET") \(request.url?.path ?? "?") -> \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return data
    }
}

final class ReplySlot: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var result: Result<Data, Error>?
    private var finished = false

    var isResolved: Bool { lock.withLock { finished } }

    @discardableResult
    func resolve(_ result: Result<Data, Error>) -> Bool {
        var accepted = false
        let target: CheckedContinuation<Data, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true; accepted = true
            let target = continuation; continuation = nil
            if target == nil { self.result = result }
            return target
        }
        target?.resume(with: result)
        return accepted
    }

    func wait() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let completed: Result<Data, Error>? = lock.withLock {
                if let result { self.result = nil; return result }
                self.continuation = continuation
                return nil
            }
            if let completed { continuation.resume(with: completed) }
        }
    }
}

final class RequestLane: @unchecked Sendable {
    struct Snapshot: Sendable {
        let queued: Int, inFlight: Bool, highWaterMark: Int, epoch: UInt64, accepting: Bool
    }
    private struct Op: Sendable {
        let request: URLRequest, slot: ReplySlot, epoch: UInt64, coalesceKey: String?, writeKind: String?
    }
    private struct State {
        var queue: [Op] = [], active: Op?
        var epoch: UInt64 = 0, accepting = true
        var notBefore = ContinuousClock.now, wakePending = false
        var highWaterMark = 0, controlStreak = 0
        var writes: [(at: Date, kind: String)] = [], totalWrites = 0
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private static let registry = OSAllocatedUnfairLock(initialState: [Int: RequestLane]())
    static func shared(port: Int) -> RequestLane {
        registry.withLock { lanes in
            if let lane = lanes[port] { return lane }
            let lane = RequestLane(transport: URLSessionBeamTransport())
            lanes[port] = lane
            return lane
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let transport: any BeamHTTPTransport
    let capacity: Int

    init(transport: any BeamHTTPTransport, capacity: Int = 32) {
        self.transport = transport; self.capacity = max(1, capacity)
    }

    var sessionEpoch: UInt64 { state.withLock { $0.epoch } }
    var snapshot: Snapshot {
        state.withLock { Snapshot(queued: $0.queue.count, inFlight: $0.active != nil,
                                  highWaterMark: $0.highWaterMark, epoch: $0.epoch, accepting: $0.accepting) }
    }

    func send(_ request: URLRequest, deadline: TimeInterval, epoch: UInt64,
              coalesceKey: String? = nil, writeKind: String? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard deadline.isFinite, deadline > 0 else { throw BeamRequestError.deadlineExceeded }
        let slot = ReplySlot()
        let op = Op(request: request, slot: slot, epoch: epoch, coalesceKey: coalesceKey, writeKind: writeKind)
        let timer = Task {
            do { try await Task.sleep(for: .seconds(min(deadline, 86_400))) } catch { return }
            self.abandon(slot, error: BeamRequestError.deadlineExceeded)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            enqueue(op)
            return try await slot.wait()
        } onCancel: { self.abandon(slot, error: CancellationError()) }
    }

    private func enqueue(_ op: Op) {
        let completions: [(ReplySlot, BeamRequestError)] = state.withLock { s in
            s.queue.removeAll { $0.slot.isResolved }
            guard !op.slot.isResolved else { return [] }
            guard s.accepting, op.epoch == s.epoch else { return [(op.slot, .sessionInvalidated)] }
            var completions: [(ReplySlot, BeamRequestError)] = []
            if let key = op.coalesceKey {
                completions = s.queue.filter { $0.coalesceKey == key }.map { ($0.slot, .superseded) }
                s.queue.removeAll { $0.coalesceKey == key }
            }
            guard s.queue.count < capacity else { return completions + [(op.slot, .queueFull)] }
            s.queue.append(op)
            s.highWaterMark = max(s.highWaterMark, s.queue.count)
            return completions
        }
        for (slot, error) in completions { slot.resolve(.failure(error)) }
        pump()
    }

    private func abandon(_ slot: ReplySlot, error: Error) {
        slot.resolve(.failure(error))
        state.withLock { $0.queue.removeAll { $0.slot === slot } }
        pump()
    }

    @discardableResult func invalidateSession() -> UInt64 { invalidate(accepting: nil) }
    func suspendSession() { _ = invalidate(accepting: false) }
    func resumeSession() { _ = invalidate(accepting: true) }

    private func invalidate(accepting: Bool?) -> UInt64 {
        let invalidated: ([ReplySlot], UInt64) = state.withLock { s in
            s.epoch &+= 1
            if let accepting { s.accepting = accepting }
            let slots = s.queue.map(\.slot) + (s.active.map { [$0.slot] } ?? [])
            s.queue.removeAll(); s.controlStreak = 0
            return (slots, s.epoch)
        }
        for slot in invalidated.0 { slot.resolve(.failure(BeamRequestError.sessionInvalidated)) }
        pump()
        return invalidated.1
    }

    func waitForDrain() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { s in
                if s.active == nil && s.queue.isEmpty { return true }
                s.drainWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func recentWrites(window: TimeInterval) -> [String: Int] {
        let cutoff = Date().addingTimeInterval(-window)
        return state.withLock { s in
            s.writes.removeAll { $0.at < Date().addingTimeInterval(-600) }
            var counts: [String: Int] = [:]
            for write in s.writes where write.at >= cutoff { counts[write.kind, default: 0] += 1 }
            return counts
        }
    }
    var totalWrites: Int { state.withLock { $0.totalWrites } }

    func holdOff(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds > 0 else { return }
        state.withLock { $0.notBefore = max($0.notBefore, .now.advanced(by: .seconds(min(seconds, 60)))) }
        pump()
    }

    private enum Next { case none, run(Op), wait(Duration), drained([CheckedContinuation<Void, Never>]) }
    private func pump() {
        let next: Next = state.withLock { s in
            guard s.active == nil else { return .none }
            s.queue.removeAll { $0.slot.isResolved }
            guard !s.queue.isEmpty else {
                let waiters = s.drainWaiters; s.drainWaiters.removeAll()
                return .drained(waiters)
            }
            let now = ContinuousClock.now
            if s.notBefore > now {
                guard !s.wakePending else { return .none }
                s.wakePending = true
                return .wait(now.duration(to: s.notBefore))
            }
            let read = s.queue.firstIndex { $0.writeKind == nil }
            let control = s.queue.firstIndex { $0.writeKind != nil }
            let index: Int
            if let read, s.controlStreak >= 3 || control == nil { index = read; s.controlStreak = 0 }
            else if let control { index = control; s.controlStreak += 1 }
            else { index = 0; s.controlStreak = 0 }
            let op = s.queue.remove(at: index); s.active = op
            return .run(op)
        }
        switch next {
        case .none: break
        case .drained(let waiters): for waiter in waiters { waiter.resume() }
        case .wait(let hold):
            Task {
                try? await Task.sleep(for: hold)
                self.state.withLock { $0.wakePending = false }
                self.pump()
            }
        case .run(let op):
            Task {
                await self.perform(op)
                self.state.withLock { $0.active = nil }
                self.pump()
            }
        }
    }

    private func perform(_ op: Op) async {
        let allowed = state.withLock { s in
            guard s.accepting, op.epoch == s.epoch, !op.slot.isResolved else { return false }
            if let kind = op.writeKind {
                s.writes.removeAll { $0.at < Date().addingTimeInterval(-600) }
                if s.writes.count >= 4096 { s.writes.removeFirst() }
                s.writes.append((Date(), kind)); s.totalWrites += 1
            }
            return true
        }
        guard allowed else { return }
        do { op.slot.resolve(.success(try await transport.send(op.request, epoch: op.epoch))) }
        catch { op.slot.resolve(.failure(error)) }
    }
}

public struct SyncHTTPRequest: Equatable, Sendable {
    public let target: String, route: String, origin: String?, authorizedControl: Bool
    public enum Failure: Error { case malformed, method, origin, host, route }

    public init(header: String) throws {
        let lines = header.components(separatedBy: "\r\n")
        let request = (lines.first ?? "").split(separator: " ")
        guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { throw Failure.malformed }
        guard request[0] == "GET" else { throw Failure.method }
        let target = String(request[1])
        guard target.hasPrefix("/"), !target.hasPrefix("//") else { throw Failure.malformed }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw Failure.malformed }
            let name = line[..<colon].lowercased()
            guard headers[name] == nil else { throw Failure.malformed }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let host = headers["host"], !["127.0.0.1:3697", "localhost:3697", "[::1]:3697"].contains(host.lowercased()) { throw Failure.host }
        let origin = headers["origin"]
        let extensionOrigin = origin.map { value in
            guard let url = URL(string: value), url.scheme == "chrome-extension", let host = url.host else { return false }
            return host.count == 32 && host.allSatisfy { ("a"..."p").contains(String($0)) } && (url.path.isEmpty || url.path == "/")
        } ?? false
        if origin != nil && !extensionOrigin { throw Failure.origin }
        let route = String(target.split(separator: "?", maxSplits: 1).first ?? "/")
        guard ["/", "/cut", "/resume", "/now"].contains(route) else { throw Failure.route }
        let authorized = extensionOrigin || headers["x-dali-client"] == "chrome-extension"
        guard route == "/" || authorized else { throw Failure.origin }
        self.target = target; self.route = route; self.origin = origin; self.authorizedControl = authorized
    }
}
