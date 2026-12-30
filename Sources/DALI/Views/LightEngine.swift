// DALI — one engine for all moving light.
//
// Every glow in the app is soft, so it is worked out on a small map, one value per
// point, and the screen scales it up. All views share one clock, so a frame is one
// commit however many of them are on screen. Two SwiftUI timelines, each waking the
// whole graphics pipeline at its own moment, used to cost a fifth of a core.
//
// The clock only runs while a view has something to move, and stops by itself.

import AppKit
import SwiftUI

@MainActor
final class LightClock {
    static let shared = LightClock()
    static let fps = 30.0
    private var timer: Timer?
    private let views = NSHashTable<LightView>.weakObjects()

    func add(_ view: LightView) {
        views.add(view)
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1 / Self.fps, repeats: true) { _ in MainActor.assumeIsolated { LightClock.shared.tick() } }
        t.tolerance = 0.004
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = Date()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in views.allObjects where !view.step(now) { views.remove(view) }
        CATransaction.commit()
        if views.count == 0 { timer?.invalidate(); timer = nil }
    }
}

/// A layer-backed view that draws light. Subclasses say what changed in `advance`.
@MainActor
class LightView: NSView {
    weak var store: DALIStore?
    /// Whether anything may move now. Turning it off still draws a last, settled frame.
    var running = false { didSet { if running != oldValue || running { wake() } } }
    private var last: Date?
    private var builtSize = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        // The window asks for layout many times a second while music plays; the maps only
        // depend on the size, so building them again at the same size is wasted work.
        guard bounds.width > 1, bounds.height > 1, bounds.size != builtSize else { return }
        builtSize = bounds.size
        CATransaction.begin(); CATransaction.setDisableActions(true)
        rebuild(); advance(1 / LightClock.fps, now: Date())
        CATransaction.commit()
        wake()
    }

    private var token: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let token { NotificationCenter.default.removeObserver(token) }
        token = window.map { NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: $0, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake() }
        } }
        wake()
    }
    /// Covered, hidden, minimised or on another desktop: the music goes on, the drawing does not.
    private var unseen: Bool { window.map { !$0.occlusionState.contains(.visible) } ?? false }

    func wake() { if window != nil || superview != nil { LightClock.shared.add(self) } }

    /// False when there is nothing left to move.
    fileprivate func step(_ now: Date) -> Bool {
        guard bounds.width > 1, store != nil, !unseen else { last = nil; return false }
        let dt = min(max(last.map { now.timeIntervalSince($0) } ?? 1 / LightClock.fps, 0), 0.1)
        last = now
        let settled = advance(dt, now: now)
        if !running, settled { last = nil; return false }
        return true
    }

    func rebuild() {}
    /// Draws one frame; true when it would look the same again without new sound.
    @discardableResult func advance(_ dt: Double, now: Date) -> Bool { true }
}

/// A small map of light: `warm` and `cool` amounts per point, turned into pixels.
struct LightMap {
    let width: Int, height: Int
    var warm: [Float], cool: [Float]
    private var pixels: [UInt32]
    private let noise: [Float]

    init(width: Int, height: Int) {
        self.width = max(1, width); self.height = max(1, height)
        let n = self.width * self.height
        warm = .init(repeating: 0, count: n); cool = warm; pixels = .init(repeating: 0, count: n)
        // Under one step of brightness, so dark gradients stay smooth instead of banding.
        var s: UInt32 = 0x9E3779B9
        noise = (0..<n).map { _ in s ^= s << 13; s ^= s >> 17; s ^= s << 5; return Float(s) / Float(UInt32.max) }
    }

    mutating func clear() {
        for i in warm.indices { warm[i] = 0; cool[i] = 0 }
    }

    /// Light only ever adds: brightness is carried by alpha, colour stays pure.
    mutating func image() -> CGImage? {
        let n = pixels.count
        warm.withUnsafeBufferPointer { w in cool.withUnsafeBufferPointer { c in noise.withUnsafeBufferPointer { d in
            pixels.withUnsafeMutableBufferPointer { p in
                for i in 0..<n {
                    let a = w[i], b = c[i]
                    if a + b < 0.0015 { p[i] = 0; continue }
                    let k = d[i]
                    let r = min(255, (0.95 * a + 0.58 * b) * 255 + k), g = min(255, (0.92 * a + 0.72 * b) * 255 + k)
                    let bl = min(255, (0.88 * a + 1.00 * b) * 255 + k)
                    let ri = UInt32(r), gi = UInt32(g), bi = UInt32(bl)
                    p[i] = ri | gi << 8 | bi << 16 | max(ri, gi, bi) << 24
                }
            }
        } } }
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Moves toward a target, quick up and slower down, and never keeps a bad value.
struct Eased {
    var value = 0.0
    mutating func move(to target: Double, dt: Double, rise: Double, fall: Double) {
        let t = target.isFinite ? target : 0
        value += (t - value) * (1 - exp(-dt / (t > value ? rise : fall)))
        if abs(t - value) < 0.0005 { value = t }
    }
}

// MARK: - The room

/// Light in the room: a pool at each speaker, a wake on every beat, and with Surround
/// a halo that circles the listener and drifts in from the back.
final class RoomLightView: LightView {
    private static let half = 2.0
    private let light = CALayer()
    private var map = LightMap(width: 1, height: 1)
    /// Per speaker, per point: distance, and how much it faces the listener.
    private var distance: [[Float]] = [], facing: [[Float]] = []
    private var middle: [Float] = [], halo: [Float] = [], haloCos: [Float] = [], haloSin: [Float] = []
    private var table = [Float](repeating: 0, count: 512), haloTable = [Float](repeating: 0, count: 256)

    private var level = Eased(), bass = Eased(), front = Eased(), back = Eased(), surround = Eased(), search = Eased()
    private var beats: [Date] = [], beatSeen = 0, angle = 0.0, searchClock = 0.0
    private static let cabinets: [Cabinet] = [.opticon2, .opticon2, .era100, .era100]

    override init(frame: NSRect) {
        super.init(frame: frame)
        light.magnificationFilter = .linear
        layer?.addSublayer(light)
    }
    required init?(coder: NSCoder) { nil }

    override func rebuild() {
        let size = bounds.size
        light.frame = bounds
        let w = Int(size.width / Self.half), h = Int(size.height / Self.half)
        guard w > 1, h > 1, w * h < 200_000 else { return }
        map = LightMap(width: w, height: h)
        let me = RoomLayout.listener.scaled(to: size)
        let at = RoomLayout.positions(.opticon2, in: size) + RoomLayout.positions(.era100, in: size)
        let points = (0..<(w * h)).map { CGPoint(x: (Double($0 % w) + 0.5) * Self.half, y: (Double($0 / w) + 0.5) * Self.half) }
        distance = at.map { s in points.map { Float(hypot($0.x - s.x, $0.y - s.y)) } }
        facing = at.map { s in
            let aim = atan2(me.y - s.y, me.x - s.x)
            return points.map { p in Float(smoothstep(0.62 + 0.55 * cos(atan2(p.y - s.y, p.x - s.x) - aim))) }
        }
        middle = points.map { Float(1 - smoothstep(hypot($0.x - me.x, $0.y - me.y) / (size.height * 0.66))) }
        // Room coordinates: 1 on a soft rounded square through all four speakers.
        let centre = CGPoint(x: size.width / 2, y: size.height * 0.53)
        let rx = size.width * 0.43, ry = size.height * 0.385
        halo = points.map { p in
            let x = abs(p.x - centre.x) / rx, y = abs(p.y - centre.y) / ry
            return Float(pow(pow(x, 2.6) + pow(y, 2.6), 1 / 2.6))
        }
        let turns = points.map { atan2(($0.y - centre.y) / ry, ($0.x - centre.x) / rx) }
        haloCos = turns.map { Float(cos($0)) }; haloSin = turns.map { Float(sin($0)) }
    }

    override func advance(_ dt: Double, now: Date) -> Bool {
        guard let store, distance.count == 4 else { return true }
        let live = store.phase == .streaming, connecting = store.phase == .starting, moving = running
        level.move(to: live ? min(max(store.audioLevel, 0), 1) : 0, dt: dt, rise: 0.06, fall: 0.22)
        bass.move(to: live ? min(max(store.bassLevel, 0), 1) : 0, dt: dt, rise: 0.05, fall: 0.22)
        func presence(_ s: RoomSpeaker?) -> Double {
            guard let s, store.isLit(s) else { return 0 }
            return s.health == .trouble ? 0.45 : 1
        }
        let still = moving ? dt : 10
        front.move(to: presence(store.front), dt: still, rise: 0.16, fall: 0.18)
        back.move(to: presence(store.back), dt: still, rise: 0.22, fall: 0.18)
        surround.move(to: store.surroundActive ? 1 : 0, dt: still, rise: 0.55, fall: 0.30)
        search.move(to: connecting ? 1 : 0, dt: still, rise: 0.12, fall: 0.22)
        searchClock = connecting ? searchClock + dt : (search.value > 0 ? searchClock + dt : 0)
        if store.beatCount != beatSeen {
            if store.beatCount > beatSeen, let played = store.beatPlayedAt, moving { beats.append(played) }
            beatSeen = store.beatCount
        }
        beats.removeAll { now.timeIntervalSince($0) > 1.1 }
        if moving { angle += dt * (0.30 + 0.35 * level.value) }

        map.clear()
        let count = map.warm.count, music = 0.12 + 0.88 * pow(level.value, 0.9)
        for k in 0..<4 {
            let cabinet = Self.cabinets[k], isFront = k < 2
            let on = isFront ? front.value : back.value
            let speaker = isFront ? store.front : store.back
            let breath = 0.5 - 0.5 * cos(2 * .pi * max(0, searchClock - (isFront ? 0 : 0.6)) / 2.4)
            let glow = max(on, speaker?.enabled == true ? (0.22 + 0.5 * breath) * search.value : 0)
            guard glow > 0.002 else { continue }
            let volume = Double(speaker.map { store.effectiveVolume($0) } ?? 0) / 100
            let energy = music * (0.55 + 0.45 * volume) * on
            // Everything that depends only on distance, once per frame.
            let reach = cabinet.pool * (0.85 + 0.25 * glow) + 20 * energy, peak = 0.10 * glow + 0.10 * energy
            for i in table.indices {
                let d = Double(i), near = max(0, 1 - d / reach)
                table[i] = Float(peak * near * near * (0.6 + 0.4 * near))
            }
            pool(k, count: count)
            let wakes = beats.compactMap { b -> (Double, Double)? in
                let t = now.timeIntervalSince(b) / 1.1
                guard t > 0, t < 1 else { return nil }
                let strength: Double = 0.030 * on * (0.6 + 0.4 * bass.value)
                let fade: Double = smoothstep(t / 0.08) * pow(1 - t, 1.6)
                return (cabinet.reach * (1 + 1.1 * easeOutCubic(t)), strength * fade)
            }
            guard !wakes.isEmpty else { continue }
            for i in table.indices {
                var sum = 0.0
                for (at, strength) in wakes {
                    let x: Double = (Double(i) - at) / 9
                    if x * x < 12 { sum += strength * exp(-x * x) }
                }
                table[i] = Float(sum)
            }
            wake(k, count: count)
        }
        let room = Float((0.040 + 0.045 * level.value) * max(front.value, back.value))
        if room > 0.001 { for i in 0..<count { map.cool[i] += room * middle[i] } }
        if surround.value > 0.002 { drawHalo(count: count) }
        light.contents = map.image()
        let resting: [Double] = [0, 0.45, 1]
        let steady = resting.contains(front.value) && resting.contains(back.value) && resting.contains(surround.value)
        return steady && search.value == 0 && beats.isEmpty
    }

    private func pool(_ k: Int, count: Int) {
        table.withUnsafeBufferPointer { t in distance[k].withUnsafeBufferPointer { d in map.warm.withUnsafeMutableBufferPointer { w in
            for i in 0..<count { let x = d[i]; if x < 160 { w[i] += t[Int(x)] } }
        } } }
    }

    private func wake(_ k: Int, count: Int) {
        table.withUnsafeBufferPointer { t in distance[k].withUnsafeBufferPointer { d in facing[k].withUnsafeBufferPointer { f in
            map.warm.withUnsafeMutableBufferPointer { w in
                for i in 0..<count { let x = d[i]; if x < 120 { w[i] += t[Int(x)] * f[i] } }
            }
        } } }
    }

    /// One soft band of light through the four speakers with a brighter part that slowly
    /// circles, and fainter ones flowing in from it toward the listener.
    private func drawHalo(count: Int) {
        let on = surround.value, lift = 0.55 + 0.75 * level.value
        let flow = (angle * 0.42).truncatingRemainder(dividingBy: 1)
        for i in haloTable.indices {
            let r = Double(i) / 160
            func band(_ at: Double, _ width: Double) -> Double { let x = (r - at) / width; return x * x > 12 ? 0 : exp(-x * x) }
            var v = 0.115 * band(1, 0.030) + 0.055 * band(1, 0.13)
            for n in 0..<3 {
                // Each inner band is born on the ring, drifts inward and fades out.
                let t = (Double(n) + flow) / 3
                v += 0.050 * band(1 - 0.62 * t, 0.045 + 0.05 * t) * smoothstep(t / 0.15) * pow(1 - t, 1.2)
            }
            haloTable[i] = Float(v * on * lift)
        }
        let c = Float(cos(angle)), s = Float(sin(angle))
        haloTable.withUnsafeBufferPointer { t in halo.withUnsafeBufferPointer { h in haloCos.withUnsafeBufferPointer { hc in haloSin.withUnsafeBufferPointer { hs in
            map.cool.withUnsafeMutableBufferPointer { out in
                for i in 0..<count {
                    let x = h[i] * 160
                    guard x < 255 else { continue }
                    // Two lobes, one always behind the listener, where the ambience comes from.
                    let sweep = hc[i] * c + hs[i] * s
                    out[i] += t[Int(x)] * (0.62 + 0.38 * sweep + 0.28 * hs[i])
                }
            }
        } } } }
    }
}

struct RoomLight: NSViewRepresentable {
    let store: DALIStore
    let running: Bool
    /// Anything that should fade even though nothing is playing.
    let cue: Int
    func makeNSView(context: Context) -> RoomLightView { let v = RoomLightView(); v.store = store; return v }
    func updateNSView(_ v: RoomLightView, context: Context) { v.store = store; v.running = running; v.wake() }
}

// MARK: - The glow under the controls

/// The song's spectrum as light: a soft swell with fine lines standing in it.
final class BloomLightView: LightView {
    static let bars = 56
    var pointer: CGPoint? { didSet { if pointer != oldValue { wake() } } }
    var calm = false
    private let swell = CALayer(), lines = CALayer(), comb = CAShapeLayer()
    private var glow = LightMap(width: 1, height: 1), columns = LightMap(width: 1, height: 1)
    private var smoother = SpectrumSmoother(), clock = 0.0, region = 60.0, lastHeights: [Double] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        for l in [swell, lines] { l.magnificationFilter = .linear; layer?.addSublayer(l) }
        comb.fillColor = .white
        lines.mask = comb
    }
    required init?(coder: NSCoder) { nil }

    override func rebuild() {
        let w = bounds.width, h = bounds.height
        region = min(100, max(50, h * 0.30))
        let tall = min(h, region * 1.75)
        swell.frame = CGRect(x: 0, y: h - tall, width: w, height: tall)
        lines.frame = CGRect(x: 0, y: h - region - 4, width: w, height: region + 2)
        glow = LightMap(width: Self.bars, height: Int(tall / 3))
        columns = LightMap(width: Self.bars, height: Int(region + 2))
        let slot = w / Double(Self.bars), lineW = max(1.4, slot * 0.34)
        let path = CGMutablePath()
        for i in 0..<Self.bars {
            path.addRect(CGRect(x: (Double(i) + 0.5) * slot - lineW / 2, y: 0, width: lineW, height: region + 2))
        }
        comb.frame = lines.bounds; comb.path = path
    }

    override func advance(_ dt: Double, now: Date) -> Bool {
        guard let store else { return true }
        if running { clock += dt }
        let live = store.phase == .streaming, connecting = store.phase == .starting
        let (_, bass, treble, mid) = smoother.step(level: store.audioLevel, bass: store.bassLevel, treble: store.trebleLevel, mid: store.midLevel, at: now)
        let presence = live ? 1.0 : connecting ? 0.75 : 0.42
        let beat = store.beatPlayedAt.map { b -> Double in let e = now.timeIntervalSince(b); return e >= 0 && e < 0.9 ? pow(1 - e / 0.9, 2) : 0 } ?? 0
        let n = Self.bars, w = bounds.width, h = bounds.height, spectrum = store.spectrum
        var targets = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let x = (Double(i) + 0.5) / Double(n)
            var e: Double
            if live, spectrum.count > 1 {
                // Each bar is exactly its own frequency, low on the left, nothing added.
                let pos = x * Double(spectrum.count - 1), lo = Int(pos), hi = min(lo + 1, spectrum.count - 1), f = pos - Double(lo)
                e = pow(min(max(Double(spectrum[lo]) * (1 - f) + Double(spectrum[hi]) * f, 0), 1), 1.14) * 0.96
            } else if live {
                let b = exp(-pow((x - 0.10) / 0.22, 2)), m = exp(-pow((x - 0.50) / 0.26, 2)), t = exp(-pow((x - 0.90) / 0.22, 2))
                e = (b * bass + m * mid + t * treble) / (b + m + t)
            } else if connecting {
                let d = (x - (0.5 + 0.5 * sin(clock * 1.9))) / 0.13
                e = 0.05 + 0.03 * sin(clock * 1.3 + x * 3) + 0.42 * exp(-d * d)
            } else { e = 0.04 + 0.025 * sin(x * 6 + clock * 0.7) + 0.015 * sin(x * 17 - clock * 1.1) }
            if let p = pointer, !calm {
                let dx = (x * w - p.x) / 46
                e += 0.20 * exp(-dx * dx) * (p.y > h - region * 1.2 ? 1 : 0.35)
            }
            targets[i] = min(max(e, 0), 1)
        }
        let heights = smoother.stepBars(targets, at: now).map { $0 * region + 2 }

        // The swell: neighbours averaged wide, with an edge that melts upward.
        let gw = glow.width, gh = glow.height, step = swell.bounds.height / Double(max(gh, 1))
        let breath = presence * (0.05 + 0.12 * bass + 0.10 * beat), drift = calm ? 0 : 0.18 * sin(clock * 0.35)
        for x in 0..<gw {
            var sum = 0.0, norm = 0.0
            for k in -5...5 { let g = exp(-Double(k * k) / 9); sum += heights[min(max(x + k, 0), n - 1)] * g; norm += g }
            let top = sum / norm, u = (Double(x) + 0.5) / Double(gw), across = (u - 0.5) * 2
            let side = 0.15 * smoothstep(1 - abs(u - max(0, drift * 0.3)) * 1.9) + 0.13 * smoothstep(1 - abs(u - min(1, 1 + drift * 0.3)) * 1.9)
            for y in 0..<gh {
                let up = (Double(gh - y) - 0.5) * step
                let edge = smoothstep((top + 22 - up) / 44), foot = 1 - 0.55 * min(1, up / (top + 22))
                let base = max(0, 1 - hypot(across, up / (w * 0.42)))
                glow.cool[y * gw + x] = Float(presence * edge * foot * (0.20 + side) + breath * base * base)
            }
        }
        swell.contents = glow.image()

        let ch = columns.height
        for x in 0..<n {
            let bar = heights[x], a = presence * (0.30 + 0.42 * min(1, bar / region)) * (1 + 0.08 * beat)
            for y in 0..<ch {
                let up = Double(ch - y) - 0.5, t = up / bar
                // Bright at the foot, fading as it rises, with a soft last point.
                let v = t > 1.06 ? 0 : a * (0.18 + 0.82 * pow(max(0, 1 - t), 0.8)) * min(1, max(0, bar + 0.8 - up))
                columns.cool[y * n + x] = Float(v)
            }
        }
        lines.contents = columns.image()
        let moved = lastHeights.count != n || zip(heights, lastHeights).contains { abs($0 - $1) > 0.05 }
        lastHeights = heights
        return !moved && beat == 0
    }
}

struct BloomLight: NSViewRepresentable {
    let store: DALIStore
    let running: Bool
    let calm: Bool
    let pointer: CGPoint?
    func makeNSView(context: Context) -> BloomLightView { let v = BloomLightView(); v.store = store; return v }
    func updateNSView(_ v: BloomLightView, context: Context) {
        v.store = store; v.calm = calm; v.pointer = pointer; v.running = running; v.wake()
    }
}
