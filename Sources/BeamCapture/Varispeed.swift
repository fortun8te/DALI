import Foundation

struct Varispeed {
    private var hist = [Double](repeating: 0, count: 6), nh = [Double](repeating: 0, count: 6)
    private var haveHist = false, interpolating = false, q = 3.0
    private var out = [Int16](), rng: UInt32 = 0x2545F491

    @inline(__always)
    private static func clip16(_ v: Double) -> Int16 {
        v.isNaN ? 0 : Int16(max(-32768, min(32767, v.rounded())))
    }

    mutating func process(_ input: Data, ratio: Double) -> Data {
        let r = ratio.isFinite ? min(max(ratio, 0.90), 1.10) : 1.0, n = input.count / 4
        guard n > 0 else { return Data() }
        return input.withUnsafeBytes { raw -> Data in
            let inS = raw.bindMemory(to: Int16.self)
            if !haveHist {
                let l = Double(inS[0]), rr = Double(inS[1])
                for k in 0..<3 { hist[k * 2] = l; hist[k * 2 + 1] = rr }
                haveHist = true; q = 3.0; interpolating = false
            }
            func at(_ j: Int, _ c: Int) -> Double { j < 3 ? hist[j * 2 + c] : Double(inS[(j - 3) * 2 + c]) }
            func carryHistory() {
                for k in 0..<3 { nh[k * 2] = at(n + k, 0); nh[k * 2 + 1] = at(n + k, 1) }
                swap(&hist, &nh)
            }
            if r == 1.0 {
                var result: Data
                if interpolating {
                    result = Data()
                    let firstPending = Int(q.rounded(.up))
                    if firstPending <= 2 {
                        for j in max(firstPending, 0)...2 {
                            var l = Self.clip16(hist[j * 2]), rr = Self.clip16(hist[j * 2 + 1])
                            withUnsafeBytes(of: &l) { result.append(contentsOf: $0) }
                            withUnsafeBytes(of: &rr) { result.append(contentsOf: $0) }
                        }
                    }
                    result.append(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: n * 4)
                } else {
                    result = input.count == n * 4 ? input : Data(input.prefix(n * 4))
                }
                carryHistory(); q = 3.0; interpolating = false
                return result
            }
            out.removeAll(keepingCapacity: true); out.reserveCapacity(Int(Double(n) / r) + 8)
            let len = n + 3
            var p = (q.isFinite && q >= 1 && q < Double(len) + 4) ? q : 3.0
            while true {
                let base = Int(p)
                if base + 2 > len - 1 { break }
                let t = p - Double(base), t2 = t * t, t3 = t2 * t
                for c in 0..<2 {
                    let y0 = at(base - 1, c), y1 = at(base, c), y2 = at(base + 1, c), y3 = at(base + 2, c)
                    let v = 0.5 * ((2 * y1) + (-y0 + y2) * t + (2 * y0 - 5 * y1 + 4 * y2 - y3) * t2 + (-y0 + 3 * y1 - 3 * y2 + y3) * t3)
                    var d = 0.0
                    if y0 != 0 || y1 != 0 || y2 != 0 || y3 != 0 {
                        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
                        let a = Double(rng) * (1.0 / 4294967296.0)
                        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
                        d = a + Double(rng) * (1.0 / 4294967296.0) - 1.0
                    }
                    out.append(Self.clip16(v + d))
                }
                p += r
            }
            carryHistory(); q = p - Double(n); interpolating = true
            return out.withUnsafeBytes { Data($0) }
        }
    }

    mutating func reset() {
        haveHist = false; q = 3.0; interpolating = false
        for k in 0..<hist.count { hist[k] = 0 }
    }
}

struct RefillController {
    struct Config {
        var bandSec = 0.10, exitBandSec = 0.03, capEps = 0.0025
        var rampInSec = 8.0, rampOutSec = 8.0, settleSec = 15.0, persistSec = 15.0
        var noEffectAfterSec = 60.0, noEffectGainSec = 0.03, backoffSec = 600.0
        var bucketSec = 0.6, bucketWindowSec = 600.0, sessionCapSec = 3.0
        var holdMaxSec = 20.0, pGain = 0.025, floorEps = 0.0006, maxStepSec = 2.0
    }

    enum Mode: String { case idle, stretching, easing }
    enum Event {
        case started(fill: Double, target: Double)
        case easing(reason: String, fill: Double, addedSec: Double)
        case finished(reason: String, backoffSec: Double, addedSec: Double)
        case blocked(reason: String)
    }

    var cfg = Config()
    private(set) var mode = Mode.idle
    private(set) var eps = 0.0, validSec = 0.0, backoffLeft = 0.0, bucketUsed = 0.0, sessionAdded = 0.0
    private var lowSec = 0.0, activeSec = 0.0, invalidSec = 0.0
    private var startFill = 0.0, minFill = 0.0, episodeAdded = 0.0, pendingBackoff = 0.0
    private var easeReason = "", noEffectStreak = 0, disabled = false, blockedLogged = false

    var label: String {
        switch mode {
        case .stretching: return "stretching"
        case .easing: return "easing"
        case .idle: return disabled ? "disabled" : (backoffLeft > 0 ? "backoff" : (lowSec > 0 ? "arming" : "idle"))
        }
    }

    mutating func reset() { let c = cfg; self = RefillController(); cfg = c }

    @discardableResult
    mutating func update(dt rawDt: Double, target: Double, fillSlow: Double?,
                         holdReason: String, hard: Bool) -> Event? {
        let dt = min(max(rawDt.isFinite ? rawDt : 1.0, 0.05), cfg.maxStepSec)
        bucketUsed = max(0, bucketUsed - cfg.bucketSec / cfg.bucketWindowSec * dt)
        if backoffLeft > 0 { backoffLeft = max(0, backoffLeft - dt) }
        var event: Event?
        let fs = fillSlow.flatMap { $0.isFinite ? $0 : nil }
        let valid = holdReason.isEmpty && fs != nil && target.isFinite

        if !valid {
            validSec = 0; lowSec = 0
            if mode == .stretching {
                invalidSec += dt
                if hard || invalidSec > cfg.holdMaxSec {
                    event = beginEasing("hold:" + (holdReason.isEmpty ? "noanchor" : holdReason), fill: fs ?? startFill)
                }
            }
        } else if let fs {
            invalidSec = 0; validSec += dt
            let deficit = target - fs
            switch mode {
            case .idle:
                if !disabled, backoffLeft <= 0, validSec >= cfg.settleSec, deficit > cfg.bandSec {
                    lowSec += dt
                    if lowSec >= cfg.persistSec {
                        if bucketUsed >= cfg.bucketSec {
                            if !blockedLogged { blockedLogged = true; event = .blocked(reason: "budget") }
                        } else {
                            mode = .stretching; activeSec = 0; lowSec = 0
                            startFill = fs; minFill = fs; episodeAdded = 0; blockedLogged = false
                            event = .started(fill: fs, target: target)
                        }
                    }
                } else { lowSec = 0; if deficit <= cfg.bandSec { blockedLogged = false } }
            case .stretching:
                activeSec += dt; minFill = min(minFill, fs)
                if deficit <= cfg.exitBandSec { noEffectStreak = 0; event = beginEasing("healed", fill: fs) }
                else if bucketUsed >= cfg.bucketSec { event = beginEasing("budget", fill: fs) }
                else if sessionAdded >= cfg.sessionCapSec { disabled = true; event = beginEasing("session_cap", fill: fs) }
                else if activeSec >= cfg.noEffectAfterSec, fs - minFill < cfg.noEffectGainSec {
                    noEffectStreak += 1
                    pendingBackoff = cfg.backoffSec * Double(1 << min(noEffectStreak - 1, 3))
                    event = beginEasing("noeffect", fill: fs)
                }
            case .easing: break
            }
        }

        let slewIn = cfg.capEps / cfg.rampInSec * dt, slewOut = cfg.capEps / cfg.rampOutSec * dt
        if mode == .stretching {
            if valid, let fs {
                let want = min(cfg.capEps, max(cfg.floorEps, cfg.pGain * max(target - fs, 0)))
                eps = eps < want ? min(want, eps + slewIn) : max(want, eps - slewOut)
            }
        } else {
            eps = max(0, eps - slewOut)
            if mode == .easing, eps == 0 {
                mode = .idle
                if pendingBackoff > 0 { backoffLeft = pendingBackoff }
                event = .finished(reason: easeReason, backoffSec: pendingBackoff, addedSec: episodeAdded)
                pendingBackoff = 0; lowSec = 0
            }
        }
        let added = eps * dt
        bucketUsed += added; sessionAdded += added; episodeAdded += added
        return event
    }

    private mutating func beginEasing(_ reason: String, fill: Double) -> Event {
        mode = .easing; easeReason = reason; return .easing(reason: reason, fill: fill, addedSec: episodeAdded)
    }
}
