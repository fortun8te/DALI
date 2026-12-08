// DALI — room plan canvas, cabinet art, living spectrum bloom, and speaker glyph.

import SwiftUI
import Observation

// MARK: - Speaker Icon

struct SpeakerIcon: View {
    enum Kind { case compact, pair }
    var kind: Kind = .compact
    var active = false

    var body: some View {
        Image(systemName: kind == .pair ? "hifispeaker.2" : "hifispeaker")
            .font(.system(size: 20, weight: .regular))
            .foregroundStyle(active ? Color.paper : Color.paper62)
            .frame(width: 32, height: 36)
            .accessibilityHidden(true)
    }
}

// MARK: - Room Layout & Cabinets

enum RoomLayout {
    static let frontL = CGPoint(x: 0.14, y: 0.21), frontR = CGPoint(x: 0.86, y: 0.21)
    static let backL = CGPoint(x: 0.12, y: 0.85), backR = CGPoint(x: 0.88, y: 0.85)
    static let listener = CGPoint(x: 0.5, y: 0.60)

    static func positions(_ cabinet: Cabinet, in size: CGSize) -> [CGPoint] {
        (cabinet == .opticon2 ? [frontL, frontR] : [backL, backR]).map { $0.scaled(to: size) }
    }
}

extension CGPoint {
    func scaled(to size: CGSize) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
}

enum Cabinet: CaseIterable {
    case opticon2, era100
    static let scale: CGFloat = 1.2
    var depth: CGFloat { (self == .opticon2 ? 34.0 : 24.8) * Self.scale }
    var width: CGFloat { self == .opticon2 ? depth * 195.0 / 297.0 : depth * 120.0 / 130.5 }
    var pool: CGFloat { (self == .opticon2 ? 36.0 : 28.0) * Self.scale }
    var reach: CGFloat { (self == .opticon2 ? 17.0 : 11.0) * Self.scale }
    var restAim: Double { self == .opticon2 ? .pi / 2 : -.pi / 2 }
    var toeIn: Double { self == .opticon2 ? 0.30 : 0.12 }
    var delay: Double { self == .opticon2 ? 0 : 0.08 }
}

// MARK: - Room Canvas

struct RoomCanvas: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var visible = true
    @State private var layers: RoomLayers?
    @State private var smoother = LevelSmoother()
    @State private var frontChangedAt: Date?
    @State private var backChangedAt: Date?
    @State private var recentBeats: [Date] = []
    @State private var coastTick = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let layers { Image(nsImage: layers.furniture).resizable() }
                if store.phase == .streaming || store.phase == .starting || coastTick > 0 {
                    TimelineView(.animation(minimumInterval: store.phase == .starting ? 1.0 / 60 : 1.0 / 20,
                                            paused: reduceMotion || !visible)) { tl in
                        Canvas { ctx, size in drawLight(ctx, size: size, now: tl.date) }
                    }
                }
                if let layers {
                    cabinets(store.front, dark: layers.frontDark, lit: layers.frontLit)
                    cabinets(store.back, dark: layers.backDark, lit: layers.backLit)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onChange(of: geo.size, initial: true) { _, size in layers = RoomLayers.render(size: size, scale: displayScale) }
            .onChange(of: displayScale) { _, scale in layers = RoomLayers.render(size: geo.size, scale: scale) }
        }
        .background(WindowVisibilityReader(isVisible: $visible))
        .onAppear { store.roomCanvasVisible = visible }
        .onChange(of: visible) { _, v in store.roomCanvasVisible = v }
        .onDisappear { store.roomCanvasVisible = false }
        .onChange(of: store.isLit(store.front)) { _, _ in frontChangedAt = Date(); coast() }
        .onChange(of: store.isLit(store.back)) { _, _ in backChangedAt = Date(); coast() }
        .onChange(of: store.beatCount) { old, new in
            guard new > old, let playedAt = store.beatPlayedAt else { return }
            recentBeats.append(playedAt)
            if recentBeats.count > 3 { recentBeats.removeFirst(recentBeats.count - 3) }
        }
        .onChange(of: store.phase) { _, _ in coast() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Room").accessibilityValue(store.statusText)
    }

    @ViewBuilder
    private func cabinets(_ speaker: RoomSpeaker?, dark: NSImage, lit: NSImage) -> some View {
        if let speaker {
            let on = store.isLit(speaker)
            Image(nsImage: dark).resizable().opacity(speaker.enabled ? 1 : 0.8)
            Image(nsImage: lit).resizable().opacity(on ? 1 : 0).animation(Motion.respecting(reduceMotion), value: on)
        }
    }

    private func coast() {
        coastTick += 1
        let tick = coastTick
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(850))
            if coastTick == tick { coastTick = 0 }
        }
    }

    private func drawLight(_ ctx: GraphicsContext, size: CGSize, now: Date) {
        let t = now.timeIntervalSinceReferenceDate
        let (rawLevel, rawBass) = reduceMotion
            ? (store.audioLevel, store.bassLevel)
            : withObservationTracking({ (store.audioLevel, store.bassLevel) }, onChange: {})
        let (level, bass) = smoother.step(level: rawLevel, bass: rawBass, at: now)
        let me = RoomLayout.listener.scaled(to: size)
        let motion = !reduceMotion
        let connecting = store.phase == .starting
        let breath = connecting && motion ? 0.5 - 0.5 * cos(2 * .pi * t / 2.4) : 0

        let pairs: [(RoomSpeaker?, Cabinet, Date?)] = [(store.front, .opticon2, frontChangedAt), (store.back, .era100, backChangedAt)]
        var roomLight = 0.0
        var resolved: [(Cabinet, Double, Double, RoomSpeaker)] = []
        for case let (speaker?, cabinet, changedAt) in pairs {
            let lit = store.isLit(speaker)
            var presence = lit ? 1.0 : 0.0
            if motion, let changedAt {
                let p = easeOutCubic((now.timeIntervalSince(changedAt) - cabinet.delay) / 0.5)
                presence = lit ? p : 1 - p
            }
            let vol = Double(store.effectiveVolume(speaker)) / 100
            let energy = (0.12 + 0.88 * pow(level, 0.9)) * (0.55 + 0.45 * vol) * presence * (speaker.health == .trouble ? 0.45 : 1)
            let light = max(presence, connecting && speaker.enabled ? 0.25 + 0.45 * breath : 0)
            roomLight = max(roomLight, presence)
            resolved.append((cabinet, light, energy, speaker))
        }

        RoomArt.drawRoomGlow(ctx, size: size, light: roomLight, level: level, bass: bass)
        if connecting && motion { RoomArt.drawSearch(ctx, from: me, size: size, time: t) }

        for (cabinet, light, energy, speaker) in resolved {
            for p in RoomLayout.positions(cabinet, in: size) {
                let aim = atan2(me.y - p.y, me.x - p.x)
                let flare = connecting && motion && speaker.enabled
                    ? RoomArt.searchFlare(distance: hypot(p.x - me.x, p.y - me.y), size: size, time: t) : 0
                RoomArt.drawPool(ctx, at: p, aim: aim, cabinet: cabinet, light: max(light, flare), energy: energy)
                guard motion, store.isLit(speaker) else { continue }
                if let a = shot(since: cabinet == .opticon2 ? frontChangedAt : backChangedAt, now: now, duration: 0.9, delay: cabinet.delay) {
                    RoomArt.drawPulse(ctx, at: p, aim: aim, progress: a, from: cabinet.reach, to: cabinet.reach * 2.8, alpha: 0.28)
                }
                for beatAt in recentBeats {
                    if let b = shot(since: beatAt, now: now, duration: 0.85, delay: 0) {
                        RoomArt.drawPulse(ctx, at: p, aim: aim, progress: b, from: cabinet.reach * 0.9, to: cabinet.reach * 2.4,
                                          alpha: 0.17 * (0.65 + 0.35 * bass))
                    }
                }
            }
        }
    }

    private func shot(since: Date?, now: Date, duration: Double, delay: Double) -> Double? {
        guard let since else { return nil }
        let e = now.timeIntervalSince(since) - delay
        return (e >= 0 && e < duration) ? e / duration : nil
    }
}

private struct RoomLayers {
    let furniture: NSImage
    let frontDark: NSImage, frontLit: NSImage
    let backDark: NSImage, backLit: NSImage

    @MainActor
    static func render(size: CGSize, scale: CGFloat) -> RoomLayers? {
        guard size.width > 1, size.height > 1, size.width.isFinite, size.height.isFinite else { return nil }
        let s = scale.isFinite && scale >= 1 ? scale : 1
        func img(_ draw: @escaping (GraphicsContext, CGSize) -> Void) -> NSImage {
            let r = ImageRenderer(content: Canvas { ctx, sz in draw(ctx, sz) }.frame(width: size.width, height: size.height))
            r.scale = s; r.isOpaque = false
            return r.nsImage ?? NSImage(size: size)
        }
        return RoomLayers(furniture: img { RoomArt.drawFurniture($0, size: $1) },
                          frontDark: img { RoomArt.drawPair($0, .opticon2, size: $1, lit: 0) },
                          frontLit: img { RoomArt.drawPair($0, .opticon2, size: $1, lit: 1) },
                          backDark: img { RoomArt.drawPair($0, .era100, size: $1, lit: 0) },
                          backLit: img { RoomArt.drawPair($0, .era100, size: $1, lit: 1) })
    }
}

private final class LevelSmoother {
    private var level = 0.0, bass = 0.0
    private var last: Date?

    func step(level target: Double, bass bassTarget: Double, at now: Date) -> (Double, Double) {
        let dt = min(max(last.map { now.timeIntervalSince($0) } ?? 0.05, 0), 0.1)
        last = now
        func ema(_ v: inout Double, _ t: Double) {
            let c = t.isFinite ? clamp01(t) : 0
            v += (c - v) * (1 - exp(-dt / (c > v ? 0.075 : 0.22)))
        }
        ema(&level, target); ema(&bass, bassTarget)
        return (level, bass)
    }
}

// MARK: - Room Art Primitives

enum RoomArt {
    static let shadow = Color(red: 8 / 255, green: 9 / 255, blue: 11 / 255)

    static func drawFurniture(_ ctx: GraphicsContext, size: CGSize) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
            Gradient(stops: [.init(color: .warmWhite.opacity(0), location: 0),
                             .init(color: .warmWhite.opacity(0.018), location: 0.14),
                             .init(color: .warmWhite.opacity(0), location: 0.8)]),
            startPoint: CGPoint(x: size.width / 2, y: size.height), endPoint: CGPoint(x: size.width / 2, y: 0)))

        let me = RoomLayout.listener.scaled(to: size)
        var seat = Path()
        seat.addArc(center: me, radius: 10, startAngle: .degrees(22), endAngle: .degrees(158), clockwise: false)
        ctx.stroke(seat, with: .linearGradient(Gradient(stops: [
            .init(color: .warmWhite.opacity(0.06), location: 0),
            .init(color: .warmWhite.opacity(0.36), location: 0.5),
            .init(color: .warmWhite.opacity(0.06), location: 1),
        ]), startPoint: CGPoint(x: me.x - 10, y: me.y), endPoint: CGPoint(x: me.x + 10, y: me.y)),
                   style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        ctx.fill(Path(ellipseIn: CGRect(x: me.x - 2, y: me.y - 2, width: 4, height: 4)), with: .color(.warmWhite.opacity(0.6)))
    }

    static func drawPair(_ ctx: GraphicsContext, _ cabinet: Cabinet, size: CGSize, lit: Double) {
        let me = RoomLayout.listener.scaled(to: size)
        for p in RoomLayout.positions(cabinet, in: size) {
            let aim = atan2(me.y - p.y, me.x - p.x)
            let facing = cabinet.restAim + shortestAngle(aim - cabinet.restAim) * cabinet.toeIn
            var g = ctx
            g.translateBy(x: p.x, y: p.y)
            g.rotate(by: .radians(facing - .pi / 2))
            drawCabinet(g, cabinet, lit: lit)
        }
    }

    private static func drawCabinet(_ ctx: GraphicsContext, _ cabinet: Cabinet, lit: Double) {
        let w = cabinet.width, d = cabinet.depth, fy = d / 2, by = -d / 2
        let rect = CGRect(x: -w / 2, y: -d / 2, width: w, height: d)
        let body = Path(roundedRect: rect, cornerRadius: cabinet == .opticon2 ? 1.6 : w / 2, style: .continuous)

        ctx.fill(body, with: .linearGradient(Gradient(colors: [.ink, shadow]), startPoint: CGPoint(x: 0, y: fy), endPoint: CGPoint(x: 0, y: by)))
        var top = ctx; top.clip(to: body)
        let key = (cabinet == .opticon2 ? 0.09 : 0.14) + 0.06 * lit
        top.fill(body, with: .linearGradient(Gradient(colors: [.warmWhite.opacity(key), .warmWhite.opacity(0)]),
                                             startPoint: CGPoint(x: -w * 0.25, y: fy), endPoint: CGPoint(x: w * 0.25, y: by)))

        if lit > 0.01 {
            ctx.stroke(body, with: .linearGradient(Gradient(stops: [
                .init(color: .warmWhite.opacity(0.12 * lit), location: 0),
                .init(color: .warmWhite.opacity(0), location: 0.5),
            ]), startPoint: CGPoint(x: 0, y: fy), endPoint: CGPoint(x: 0, y: by)), lineWidth: 3.4)
        }
        let rim = 0.22 + 0.24 * lit
        ctx.stroke(body, with: .linearGradient(Gradient(stops: [
            .init(color: .warmWhite.opacity(rim), location: 0),
            .init(color: .warmWhite.opacity(rim * 0.25), location: 0.35),
            .init(color: .warmWhite.opacity(0), location: 0.85),
        ]), startPoint: CGPoint(x: 0, y: fy), endPoint: CGPoint(x: 0, y: by)), lineWidth: 1.15)

        if cabinet == .opticon2 {
            let grille = Path(roundedRect: CGRect(x: -w / 2 + 1.1, y: fy - 3.9, width: w - 2.2, height: 3.0), cornerRadius: 0.8)
            ctx.fill(grille, with: .color(shadow.opacity(0.9)))
            var seam = Path()
            seam.move(to: CGPoint(x: -w / 2 + 1.5, y: fy - 4.4)); seam.addLine(to: CGPoint(x: w / 2 - 1.5, y: fy - 4.4))
            ctx.stroke(seam, with: .color(.paper.opacity(0.14 + 0.10 * lit)), lineWidth: 0.55)
        } else {
            let trough = CGRect(x: -w * 0.30, y: -d * 0.21, width: w * 0.60, height: 2.0)
            ctx.fill(Path(roundedRect: trough, cornerRadius: 1), with: .color(shadow.opacity(0.92)))
            ctx.fill(Path(ellipseIn: CGRect(x: -w * 0.36, y: -d * 0.31, width: 0.7, height: 0.7)),
                     with: .color(.warmWhite.opacity(0.35 + 0.45 * lit)))
        }
    }

    static func drawPool(_ ctx: GraphicsContext, at p: CGPoint, aim: Double, cabinet: Cabinet, light: Double, energy: Double) {
        let a = 0.065 * light + 0.08 * energy
        guard a > 0.003 else { return }
        let r = cabinet.pool * (0.75 + 0.25 * light) + 30 * energy
        let c = CGPoint(x: p.x + cos(aim) * r * 0.14, y: p.y + sin(aim) * r * 0.14)
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                 with: .radialGradient(Gradient(stops: [
                    .init(color: meridian(0.0, a * 0.9), location: 0),
                    .init(color: meridian(0.15, a), location: 0.16),
                    .init(color: meridian(0.45, a * 0.35), location: 0.45),
                    .init(color: meridian(1.0, 0), location: 1),
                 ]), center: c, startRadius: 0, endRadius: r))
    }

    static func drawSearch(_ ctx: GraphicsContext, from me: CGPoint, size: CGSize, time: Double) {
        let reach = hypot(size.width, size.height) * 0.62
        for ring in 0..<3 {
            let phase = (time / 2.1 + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
            let r = 12 + reach * easeOutCubic(phase)
            let a = smoothstep(phase / 0.10) * pow(1 - phase, 1.6)
            guard a > 0.004 else { continue }
            let circle = Path(ellipseIn: CGRect(x: me.x - r, y: me.y - r, width: r * 2, height: r * 2))
            ctx.stroke(circle, with: .color(Color.bloomPeriwinkle.opacity(0.10 * a)), lineWidth: 5)
            ctx.stroke(circle, with: .color(Color.bloomHighlight.opacity(0.34 * a)), lineWidth: 0.9)
        }
    }

    static func searchFlare(distance: Double, size: CGSize, time: Double) -> Double {
        let reach = hypot(size.width, size.height) * 0.62
        return (0..<3).reduce(0.0) { best, ring in
            let phase = (time / 2.1 + Double(ring) / 3).truncatingRemainder(dividingBy: 1)
            let gap = (12 + reach * easeOutCubic(phase) - distance) / 34
            return max(best, exp(-gap * gap) * pow(1 - phase, 0.6))
        } * 0.9
    }

    static func drawPulse(_ ctx: GraphicsContext, at p: CGPoint, aim: Double, progress: Double, from r0: CGFloat, to r1: CGFloat, alpha: Double) {
        let e = easeOutCubic(progress)
        let a = alpha * smoothstep(progress / 0.04) * pow(1 - progress, 1.4)
        guard a > 0.004 else { return }
        let r = r0 + (r1 - r0) * e
        let base = Angle(radians: aim), spread = Angle.degrees(100)
        var arc = Path()
        arc.addArc(center: p, radius: r, startAngle: base - spread, endAngle: base + spread, clockwise: false)
        let a0 = base.radians - spread.radians, a1 = base.radians + spread.radians
        let start = CGPoint(x: p.x + r * cos(a0), y: p.y + r * sin(a0))
        let end = CGPoint(x: p.x + r * cos(a1), y: p.y + r * sin(a1))
        for (mul, lw) in [(0.5, 4.5), (1.0, 1.1)] {
            let c = meridian(e, a * mul)
            let grad = GraphicsContext.Shading.linearGradient(
                Gradient(stops: [.init(color: c.opacity(0), location: 0), .init(color: c, location: 0.5), .init(color: c.opacity(0), location: 1)]),
                startPoint: start, endPoint: end)
            ctx.stroke(arc, with: grad, style: StrokeStyle(lineWidth: lw, lineCap: .round))
        }
    }

    static func drawRoomGlow(_ ctx: GraphicsContext, size: CGSize, light: Double, level: Double, bass: Double) {
        guard light > 0.01 else { return }
        let me = RoomLayout.listener.scaled(to: size)
        let r = size.height * (0.6 + 0.12 * level + 0.06 * bass)
        ctx.fill(Path(ellipseIn: CGRect(x: me.x - r, y: me.y - r, width: r * 2, height: r * 2)),
                 with: .radialGradient(Gradient(colors: [.warmWhite.opacity((0.012 + 0.016 * level) * light), .clear]),
                                       center: me, startRadius: 0, endRadius: r))
    }
}

func meridian(_ d: Double, _ alpha: Double) -> Color {
    let m = pow(clamp01(d), 0.62)
    return Color(red: 0.949 + (0.72 - 0.949) * m, green: 0.929 + (0.72 - 0.929) * m, blue: 0.890 + (0.72 - 0.890) * m)
        .opacity(max(alpha, 0))
}

func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }
func easeOutCubic(_ x: Double) -> Double { let v = clamp01(x); return 1 - pow(1 - v, 3) }
func smoothstep(_ x: Double) -> Double { let v = clamp01(x); return v * v * (3 - 2 * v) }
func shortestAngle(_ a: Double) -> Double {
    var x = a.truncatingRemainder(dividingBy: 2 * .pi)
    if x > .pi { x -= 2 * .pi }; if x < -.pi { x += 2 * .pi }
    return x
}

// MARK: - Living Bloom

struct LivingBloom: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pointer: CGPoint?
    @State private var smoother = SpectrumSmoother()

    private static let barCount = 56
    private var paused: Bool { reduceMotion || !store.roomCanvasVisible || (store.phase != .streaming && store.phase != .starting && pointer == nil) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { tl in
            Canvas { ctx, size in draw(ctx, size: size, now: tl.date) }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func draw(_ ctx: GraphicsContext, size: CGSize, now: Date) {
        let t = now.timeIntervalSinceReferenceDate
        let raw = reduceMotion
            ? (store.audioLevel, store.bassLevel, store.trebleLevel, store.midLevel, store.spectrum)
            : withObservationTracking({ (store.audioLevel, store.bassLevel, store.trebleLevel, store.midLevel, store.spectrum) }, onChange: {})
        let (_, bass, treble, mid) = smoother.step(level: raw.0, bass: raw.1, treble: raw.2, mid: raw.3, at: now)
        let live = store.phase == .streaming, connecting = store.phase == .starting
        let presence = live ? 1.0 : connecting ? 0.75 : 0.42
        let beat = store.beatPlayedAt.map { let e = now.timeIntervalSince($0); return (e >= 0 && e < 0.9) ? pow(1 - e / 0.9, 2) : 0 } ?? 0

        let w = size.width, h = size.height, region = h * 0.26, n = Self.barCount, slot = w / Double(n)
        var targets = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let xn = (Double(i) + 0.5) / Double(n)
            var e: Double
            if live && raw.4.count == SpectrumAnalyzer.bandCount {
                let pos = xn * Double(raw.4.count - 1), lo = Int(pos), hi = min(lo + 1, raw.4.count - 1)
                let v = Double(raw.4[lo]) * (1 - (pos - Double(lo))) + Double(raw.4[hi]) * (pos - Double(lo))
                e = pow(v, 1.4) * 0.92
            } else if live {
                let wb = exp(-pow((xn - 0.1) / 0.22, 2)), wm = exp(-pow((xn - 0.5) / 0.26, 2)), wt = exp(-pow((xn - 0.9) / 0.22, 2))
                e = (wb * bass + wm * mid + wt * treble) / (wb + wm + wt)
            } else if connecting {
                let d = (xn - (0.5 + 0.5 * sin(t * 1.9))) / 0.13
                e = 0.05 + 0.03 * sin(t * 1.3 + xn * 3) + 0.42 * exp(-d * d)
            } else {
                e = 0.04 + 0.025 * sin(xn * 6 + t * 0.7) + 0.015 * sin(xn * 17 - t * 1.1)
            }
            if let p = pointer {
                let dx = (xn * w - p.x) / 46
                e += 0.20 * exp(-dx * dx) * (p.y > h - region * 1.2 ? 1 : 0.35)
            }
            targets[i] = clamp01(e)
        }

        let lineHeights = smoother.stepBars(targets, at: now).map { $0 * region + 1.5 }
        let heights = lineHeights.indices.map { i -> Double in
            let wts = [1.0, 2, 3, 2, 1]
            return wts.enumerated().reduce(0.0) { $0 + lineHeights[min(max(i + $1.offset - 2, 0), n - 1)] * $1.element } / 9
        }

        let swell = Self.wave(heights, width: w, base: h)
        let crest = h - (heights.max() ?? 0)
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .radialGradient(Gradient(colors: [Color.bloomSwell.opacity(presence * (0.05 + 0.12 * bass + 0.10 * beat)), .clear]),
                                       center: CGPoint(x: w * 0.5, y: h), startRadius: 0, endRadius: w * 0.6))

        var add = ctx
        add.clip(to: Path(CGRect(x: 0, y: h - region * 1.7, width: w, height: region * 1.7)))
        add.blendMode = .plusLighter
        add.drawLayer { layer in
            layer.addFilter(.blur(radius: 18))
            layer.fill(swell, with: .linearGradient(Gradient(colors: [.bloomPeriwinkle.opacity(0), .bloomAzure.opacity(0.32 * presence)]),
                                                    startPoint: CGPoint(x: w / 2, y: crest - 14), endPoint: CGPoint(x: w / 2, y: h)))
        }
        let drift = reduceMotion ? 0 : 0.18 * sin(t * 0.35)
        add.drawLayer { layer in
            layer.addFilter(.blur(radius: 12))
            layer.fill(swell, with: .linearGradient(Gradient(stops: [
                .init(color: Color.bloomViolet.opacity(0.16 * presence), location: max(0, drift * 0.3)),
                .init(color: Color.bloomHighlight.opacity(0.14 * presence), location: 0.5 + drift * 0.25),
                .init(color: Color.bloomAzure.opacity(0.14 * presence), location: min(1, 1 + drift * 0.3)),
            ]), startPoint: CGPoint(x: 0, y: h), endPoint: CGPoint(x: w, y: h)))
        }

        let lineW = max(1.4, slot * 0.34)
        for i in 0..<n {
            let cx = (Double(i) + 0.5) * slot, bh = lineHeights[i]
            let rect = CGRect(x: cx - lineW / 2, y: h - 2 - bh, width: lineW, height: bh)
            let a = presence * (0.22 + 0.26 * min(1, bh / region)) * (1 + 0.12 * beat)
            ctx.fill(Path(roundedRect: rect, cornerRadius: lineW / 2, style: .continuous),
                     with: .linearGradient(Gradient(stops: [
                        .init(color: Color.bloomHighlight.opacity(0), location: 0),
                        .init(color: Color.bloomPeriwinkle.opacity(a * 0.7), location: 0.55),
                        .init(color: Color.bloomHighlight.opacity(a), location: 1),
                     ]), startPoint: CGPoint(x: cx, y: rect.minY), endPoint: CGPoint(x: cx, y: h)))
        }
    }

    private static func wave(_ heights: [Double], width w: Double, base h: Double) -> Path {
        let slot = w / Double(heights.count)
        var pts = [CGPoint(x: 0, y: h - heights[0])]
        for (i, y) in heights.enumerated() { pts.append(CGPoint(x: (Double(i) + 0.5) * slot, y: h - y)) }
        pts.append(CGPoint(x: w, y: h - heights[heights.count - 1]))
        var path = Path()
        path.move(to: CGPoint(x: 0, y: h)); path.addLine(to: pts[0])
        for k in 0..<(pts.count - 1) {
            let p0 = pts[max(k - 1, 0)], p1 = pts[k], p2 = pts[k + 1], p3 = pts[min(k + 2, pts.count - 1)]
            path.addCurve(to: p2,
                          control1: CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6),
                          control2: CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6))
        }
        path.addLine(to: CGPoint(x: w, y: h)); path.closeSubpath()
        return path
    }
}

private final class SpectrumSmoother {
    private var level = 0.0, bass = 0.0, treble = 0.0, mid = 0.0
    private var bars: [Double] = []
    private var last: Date?, barsLast: Date?

    func stepBars(_ targets: [Double], at now: Date) -> [Double] {
        if bars.count != targets.count { bars = [Double](repeating: 0, count: targets.count) }
        let dt = min(max(barsLast.map { now.timeIntervalSince($0) } ?? 1.0 / 60, 0), 0.1)
        barsLast = now
        for i in targets.indices {
            let t = targets[i].isFinite ? clamp01(targets[i]) : 0
            bars[i] += (t - bars[i]) * (1 - exp(-dt / (t > bars[i] ? 0.008 : 0.075)))
        }
        return bars
    }

    func step(level l: Double, bass b: Double, treble tr: Double, mid m: Double, at now: Date) -> (Double, Double, Double, Double) {
        let dt = min(max(last.map { now.timeIntervalSince($0) } ?? 1.0 / 60, 0), 0.1)
        last = now
        func ema(_ v: inout Double, _ t: Double, _ r: Double, _ f: Double) {
            let c = t.isFinite ? clamp01(t) : 0
            v += (c - v) * (1 - exp(-dt / (c > v ? r : f)))
        }
        ema(&level, l, 0.012, 0.07); ema(&bass, b, 0.012, 0.08)
        ema(&treble, tr, 0.010, 0.05); ema(&mid, m, 0.010, 0.06)
        return (level, bass, treble, mid)
    }
}
