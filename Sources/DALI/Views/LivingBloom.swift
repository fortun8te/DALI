// DALI — the glow that listens, under the controls of the room card.
//
// It reads only the store's delayed level path, the sample the speakers are playing
// now, so the light moves with what is heard. Drawing lives in LightEngine.swift.

import SwiftUI

struct LivingBloom: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var pointer: CGPoint?
    /// Whether the window this glow sits in is on screen.
    var visible = true

    private var active: Bool { (store.phase == .streaming && !store.roomIsQuiet) || store.phase == .starting }

    var body: some View {
        // Pointer changes already wake the renderer until the glow settles.
        BloomLight(store: store, running: !reduceMotion && visible && active, calm: reduceMotion, pointer: pointer)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Light easing on the four levels and the bars: a fast rise so a hit shows at once, a
/// short fall so the shape still settles instead of flickering.
final class SpectrumSmoother {
    private var level = 0.0, bass = 0.0, treble = 0.0, mid = 0.0
    private var bars: [Double] = []
    private var last: Date?
    private var barsLast: Date?

    /// Each bar rises at once and falls back in well under a tenth of a second.
    func stepBars(_ targets: [Double], at now: Date) -> [Double] {
        if bars.count != targets.count { bars = [Double](repeating: 0, count: targets.count) }
        let dt = min(max(barsLast.map { now.timeIntervalSince($0) } ?? 1.0 / 60, 0), 0.1)
        barsLast = now
        for i in targets.indices {
            let target = targets[i].isFinite ? min(max(targets[i], 0), 1) : 0
            let tau = target > bars[i] ? 0.008 : 0.075
            bars[i] += (target - bars[i]) * (1 - exp(-dt / tau))
        }
        return bars
    }

    func step(level l: Double, bass b: Double, treble t: Double, mid m: Double,
              at now: Date) -> (Double, Double, Double, Double) {
        let dt = min(max(last.map { now.timeIntervalSince($0) } ?? 1.0 / 60, 0), 0.1)
        last = now
        func ema(_ v: inout Double, _ target: Double, rise: Double, fall: Double) {
            let target = target.isFinite ? min(max(target, 0), 1) : 0
            let tau = target > v ? rise : fall
            v += (target - v) * (1 - exp(-dt / tau))
        }
        ema(&level, l, rise: 0.012, fall: 0.07)
        ema(&bass, b, rise: 0.012, fall: 0.08)
        ema(&treble, t, rise: 0.010, fall: 0.05)
        ema(&mid, m, rise: 0.010, fall: 0.06)
        return (level, bass, treble, mid)
    }
}
