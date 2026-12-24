// DALI — the room, live: the furniture and cabinets are pictures made once per size,
// the light between them comes from LightEngine.swift.

import SwiftUI

struct RoomCanvas: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var layers: RoomLayers?
    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let layers {
                    Image(nsImage: layers.furniture).resizable()
                }
                RoomLight(store: store, running: moving, cue: cue)
                if let layers {
                    cabinets(store.front, dark: layers.frontDark, lit: layers.frontLit)
                    cabinets(store.back, dark: layers.backDark, lit: layers.backLit)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(Motion.swap, value: store.phase == .starting)
            // No tap-to-toggle here: half the drawing was an invisible off
            // switch, so clicking the window to focus it silently turned a
            // speaker off and that choice was saved (2026-10-19). Speakers are
            // switched only from their labelled rows below.
            .onChange(of: geo.size, initial: true) { _, size in
                layers = RoomLayers.render(size: size, scale: displayScale)
            }
            // Dragged to a display with another backing scale: the cached
            // bitmaps are at the old one and would blur or pixelate.
            .onChange(of: displayScale) { _, scale in
                layers = RoomLayers.render(size: geo.size, scale: scale)
            }
        }
        .overlay(alignment: .bottom) { AlsoPlaying().offset(y: 3) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Room")
        .accessibilityValue(store.statusText)
    }

    // MARK: cabinets

    @ViewBuilder
    private func cabinets(_ speaker: RoomSpeaker?, dark: NSImage, lit: NSImage) -> some View {
        if let speaker {
            let on = store.isLit(speaker)
            Image(nsImage: dark).resizable()
                // Keep the cabinet visible when its pair is switched off.
                // The unlit artwork is intentionally dark, so 0.4 made it
                // disappear against the room background.
                .opacity(speaker.enabled ? 1 : 0.8)
            Image(nsImage: lit).resizable()
                .opacity(on ? 1 : 0)
                .animation(Motion.respecting(reduceMotion), value: on)
            // Connecting: the cabinets themselves glow up and down, back after front.
            if store.phase == .starting, speaker.enabled, !reduceMotion {
                WakingCabinet(image: lit, delay: speaker.kind == .back ? 0.6 : 0).transition(.opacity)
            }
        }
    }

    private var moving: Bool {
        !reduceMotion && store.roomCanvasVisible && (store.phase == .starting || (store.phase == .streaming && !store.roomIsQuiet))
    }

    /// Changes whenever a light should fade, so a paused room still settles.
    private var cue: Int {
        var h = Hasher()
        h.combine(store.isLit(store.front)); h.combine(store.isLit(store.back)); h.combine(store.surroundActive)
        h.combine(store.phase == .starting); h.combine(store.phase == .streaming)
        return h.finalize()
    }
}

/// Speakers elsewhere in the house: a line of text on the back wall, nothing more.
/// The room itself never moves for them.
private struct AlsoPlaying: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let names = store.isSpeakerTesting ? [] : store.enabledExtras.map(\.shortName)
        let text = names.count > 2 ? "\(names.count) other rooms" : names.formatted(.list(type: .and))
        Text(names.isEmpty ? " " : "Also in \(text)")
            .font(.captionMedium).foregroundStyle(Color.paper.opacity(0.58)).lineLimit(1).frame(maxWidth: 170)
            .contentTransition(.opacity).opacity(names.isEmpty ? 0 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.swap), value: text)
            .allowsHitTesting(false)
    }
}

/// The lit artwork breathing while the room connects.
private struct WakingCabinet: View {
    let image: NSImage
    let delay: Double
    @State private var up = false

    var body: some View {
        Image(nsImage: image).resizable()
            .opacity(up ? 0.6 : 0.08)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true).delay(delay)) { up = true }
            }
    }
}

// MARK: - cached layers

/// The room's static pixels, rendered once per canvas size.
struct RoomLayers {
    let furniture: NSImage
    let frontDark: NSImage, frontLit: NSImage
    let backDark: NSImage, backLit: NSImage

    @MainActor
    static func render(size: CGSize, scale: CGFloat) -> RoomLayers? {
        guard size.width > 1, size.height > 1, size.width.isFinite, size.height.isFinite else { return nil }
        // A scale of 0 (no window yet) would render every layer empty.
        let scale = scale.isFinite && scale >= 1 ? scale : 1
        func image(_ draw: @escaping (GraphicsContext, CGSize) -> Void) -> NSImage {
            let renderer = ImageRenderer(content:
                Canvas { ctx, s in draw(ctx, s) }.frame(width: size.width, height: size.height))
            renderer.scale = scale
            renderer.isOpaque = false
            return renderer.nsImage ?? NSImage(size: size)
        }
        return RoomLayers(
            furniture: image { RoomArt.drawFurniture($0, size: $1) },
            frontDark: image { RoomArt.drawPair($0, .opticon2, size: $1, lit: 0) },
            frontLit: image { RoomArt.drawPair($0, .opticon2, size: $1, lit: 1) },
            backDark: image { RoomArt.drawPair($0, .era100, size: $1, lit: 0) },
            backLit: image { RoomArt.drawPair($0, .era100, size: $1, lit: 1) })
    }
}
