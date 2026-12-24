import Foundation
import Synchronization

public final class FIFOWriter: @unchecked Sendable {
    public static let maximumPendingBytes = 441_000
    public static let maximumAudioAge: TimeInterval = 2.5
    private static let frame = 4, writeChunk = 512

    private let path: String
    private let queue: DispatchQueue
    private let nowNs: @Sendable () -> UInt64
    private let ageLimitNs: UInt64
    private let state: Mutex<State>

    private struct State {
        var bytes: [UInt8], ages: [UInt64]
        var first = 0, frames = 0, generation = 0, draining = false, closed = false
        var droppedBytes = 0, dropEvents = 0, writtenBytes = 0, peakPending = 0, eagain = 0
        var rejectedBytes = 0, supersededBytes = 0
        var lastDropUnixMs = 0.0, lastWriteUnixMs = 0.0
        var capacity: Int { ages.count }
        var pending: Int { frames * FIFOWriter.frame }

        mutating func discard(_ count: Int, fault: Bool) {
            guard count > 0 else { return }
            first = (first + count) % capacity; frames -= count
            if fault { recordDrop(count * FIFOWriter.frame) }
        }
        mutating func recordDrop(_ count: Int) {
            guard count > 0 else { return }
            droppedBytes += count; dropEvents += 1; lastDropUnixMs = Date().timeIntervalSince1970 * 1000
        }
        mutating func expire(now: UInt64, ageLimit: UInt64) {
            var expired = 0
            while expired < frames {
                let age = ages[(first + expired) % capacity]
                guard now >= age, now - age > ageLimit else { break }
                expired += 1
            }
            discard(expired, fault: true)
        }
    }

    private var fd: Int32 = -1
    private var fdIdentity: (dev: dev_t, ino: ino_t)?
    private var nextOpenNs: UInt64 = 0, nextIdentityCheckNs: UInt64 = 0, openFailures = 0

    public convenience init(path: String) {
        self.init(path: path, capacityBytes: Self.maximumPendingBytes, maximumAge: Self.maximumAudioAge,
                  queue: DispatchQueue(label: "beam.fifo.write", qos: .userInteractive),
                  now: { clock_gettime_nsec_np(CLOCK_MONOTONIC) })
    }

    init(path: String, capacityBytes: Int, maximumAge: TimeInterval,
         queue: DispatchQueue, now: @escaping @Sendable () -> UInt64) {
        precondition(capacityBytes >= Self.frame && capacityBytes % Self.frame == 0)
        precondition(maximumAge.isFinite && maximumAge > 0 && maximumAge < 60)
        self.path = path; self.queue = queue; nowNs = now; ageLimitNs = UInt64(maximumAge * 1_000_000_000)
        state = Mutex(State(bytes: [UInt8](repeating: 0, count: capacityBytes),
                            ages: [UInt64](repeating: 0, count: capacityBytes / Self.frame)))
        signal(SIGPIPE, SIG_IGN)
    }

    public var droppedBytes: Int { state.withLock { $0.droppedBytes } }
    public var dropEvents: Int { state.withLock { $0.dropEvents } }
    public var lastDropUnixMs: Double { state.withLock { $0.lastDropUnixMs } }
    public var hasDroppedAudio: Bool { droppedBytes > 0 }
    public var writtenBytes: Int { state.withLock { $0.writtenBytes } }
    public var peakPending: Int { state.withLock { $0.peakPending } }
    public var pendingBytes: Int { state.withLock { $0.pending } }
    public var eagainCount: Int { state.withLock { $0.eagain } }
    public var lastWriteUnixMs: Double { state.withLock { $0.lastWriteUnixMs } }
    public var isClosed: Bool { state.withLock { $0.closed } }
    public var rejectedBytes: Int { state.withLock { $0.rejectedBytes } }
    public var supersededBytes: Int { state.withLock { $0.supersededBytes } }

    public func beginGeneration(_ generation: Int) {
        state.withLock { s in
            guard !s.closed, s.generation != generation else { return }
            s.generation = generation; s.supersededBytes += s.pending; s.frames = 0
        }
    }

    @discardableResult
    public func discardPending() -> Int {
        state.withLock { s in
            guard !s.closed else { return 0 }
            let bytes = s.pending; s.supersededBytes += bytes; s.frames = 0; return bytes
        }
    }

    public func write(_ data: Data, generation: Int? = nil) {
        guard !data.isEmpty else { return }
        let schedule = state.withLock { s -> Bool in
            guard !s.closed, generation == nil || generation == s.generation else { s.rejectedBytes += data.count; return false }
            let now = nowNs()
            s.expire(now: now, ageLimit: ageLimitNs)
            let inputFrames = data.count / Self.frame, keep = min(inputFrames, s.capacity), skip = inputFrames - keep
            s.discard(max(0, s.frames + keep - s.capacity), fault: true)
            s.recordDrop(skip * Self.frame + data.count % Self.frame)
            data.withUnsafeBytes { raw in
                guard let src = raw.baseAddress else { return }
                let start = (s.first + s.frames) % s.capacity, firstCount = min(keep, s.capacity - start)
                s.bytes.withUnsafeMutableBytes { dst in
                    memcpy(dst.baseAddress! + start * Self.frame, src + skip * Self.frame, firstCount * Self.frame)
                    if firstCount < keep {
                        memcpy(dst.baseAddress!, src + (skip + firstCount) * Self.frame, (keep - firstCount) * Self.frame)
                    }
                }
                for i in 0..<keep { s.ages[(start + i) % s.capacity] = now }
            }
            s.frames += keep; s.peakPending = max(s.peakPending, s.pending)
            guard s.frames > 0, !s.draining else { return false }
            s.draining = true; return true
        }
        if schedule { queue.async { [self] in drain() } }
    }

    private func closeFD() { if fd >= 0 { close(fd) }; fd = -1; fdIdentity = nil }
    private func failOpen(_ now: UInt64) {
        openFailures += 1; nextOpenNs = now + UInt64(min(500, 20 << min(openFailures - 1, 5))) * 1_000_000
    }

    private func ensureOpen(now: UInt64) -> Bool {
        if fd >= 0, now >= nextIdentityCheckNs {
            nextIdentityCheckNs = now + 1_000_000_000
            var st = stat()
            if stat(path, &st) != 0 || st.st_dev != fdIdentity?.dev || st.st_ino != fdIdentity?.ino { closeFD(); nextOpenNs = 0 }
        }
        if fd >= 0 { return true }
        guard now >= nextOpenNs else { return false }
        var st = stat(), actual = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFIFO else { failOpen(now); return false }
        let opened = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { failOpen(now); return false }
        guard fstat(opened, &actual) == 0, (actual.st_mode & S_IFMT) == S_IFIFO else { close(opened); failOpen(now); return false }
        _ = fcntl(opened, F_SETNOSIGPIPE, 1)
        fd = opened; fdIdentity = (actual.st_dev, actual.st_ino); openFailures = 0; nextIdentityCheckNs = now + 1_000_000_000
        return true
    }

    private enum DrainStep { case done, again(Int), more }
    private func drain() {
        for _ in 0..<64 {
            let step = state.withLock { s -> DrainStep in
                guard !s.closed else { s.draining = false; closeFD(); return .done }
                let now = nowNs()
                s.expire(now: now, ageLimit: ageLimitNs)
                guard s.frames > 0 else { s.draining = false; return .done }
                guard ensureOpen(now: now) else { return .again(20) }
                let amount = min(s.pending, Self.writeChunk, (s.capacity - s.first) * Self.frame)
                let n = s.bytes.withUnsafeBytes { Foundation.write(fd, $0.baseAddress! + s.first * Self.frame, amount) }
                if n > 0 {
                    guard n % Self.frame == 0 else { closeFD(); s.discard(s.frames, fault: true); return .again(20) }
                    s.discard(n / Self.frame, fault: false)
                    s.writtenBytes += n; s.lastWriteUnixMs = Date().timeIntervalSince1970 * 1000
                    return .more
                }
                if n < 0 && errno == EINTR { return .more }
                if n == 0 || errno == EAGAIN || errno == EWOULDBLOCK { s.eagain += 1; return .again(1) }
                closeFD(); failOpen(now); return .again(20)
            }
            switch step {
            case .done: return
            case .again(let ms): queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { [self] in drain() }; return
            case .more: continue
            }
        }
        queue.async { [self] in drain() }
    }

    public func closePipe() {
        let shouldClose = state.withLock { s -> Bool in guard !s.closed else { return false }; s.closed = true; s.frames = 0; return true }
        if shouldClose { queue.async { [self] in closeFD() } }
    }

    func waitForDrainForTesting() { queue.sync {} }
    deinit { if fd >= 0 { close(fd) } }
}
