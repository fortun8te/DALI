// DALI — design tokens and shared UI components.

import SwiftUI

// MARK: - Tokens

extension Color {
    private init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    static let ink = Color(hex: 0x030304)
    static let surface = Color(hex: 0x141518)
    static let raised = Color(hex: 0x1B1C20)
    static let accentBlue = Color(hex: 0x4C8DFF)
    static let amber = Color(hex: 0xF5A524)

    static let bloomDeep = Color(hex: 0x1E3A8A)
    static let bloomMid = Color(hex: 0x4A70D0)
    static let bloomPeriwinkle = Color(hex: 0x7FA6FF)
    static let bloomSwell = Color(hex: 0x3F6FE8)
    static let bloomHighlight = Color(hex: 0xA9C3FF)
    static let bloomViolet = Color(hex: 0x5B4BE0)
    static let bloomAzure = Color(hex: 0x4FA3FF)

    static let paper = Color(hex: 0xF4F5F7)
    static let paper62 = paper.opacity(0.62)
    static let paper38 = paper.opacity(0.38)
    static let hairline = Color.white.opacity(0.08)
    static let warmWhite = Color(hex: 0xF2EDE3)

    // Legacy aliases (VideoMode.swift)
    static let paper60 = paper62
    static let paper35 = paper38
}

extension NSColor {
    static let daliInk = NSColor(srgbRed: 3 / 255, green: 3 / 255, blue: 4 / 255, alpha: 1)
}

enum Radius {
    static let card: CGFloat = 14
    static let control: CGFloat = 10
    static let small: CGFloat = 6
}

enum Space {
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 24
}

enum PanelMetrics {
    static let width: CGFloat = 328
    static let height: CGFloat = 508
    static let titlebar: CGFloat = 4
    static let headerHeight: CGFloat = 28
    static let buttonHeight: CGFloat = 40
    static let rowHeight: CGFloat = 32
    static let footerHeight: CGFloat = 32
}

extension Font {
    static let caption = Font.system(size: 11, weight: .regular)
    static let captionMedium = Font.system(size: 11, weight: .medium)
    static let body13 = Font.system(size: 13, weight: .regular)
    static let body13Medium = Font.system(size: 13, weight: .medium)
    static let emphasis = Font.system(size: 15, weight: .semibold)
    static let section = Font.system(size: 22, weight: .semibold)
    static let readout = Font.system(size: 13, weight: .regular).monospacedDigit()

    private static let wordmarkFace = ["Tiempos Headline", "NewYork"].first { NSFont(name: $0, size: 22) != nil }
    static func wordmark(_ size: CGFloat = 22) -> Font {
        wordmarkFace.map { .custom($0, size: size) } ?? .system(size: size, weight: .regular, design: .serif)
    }

    static let bodyBase = body13
    static let badge = caption
}

func safeInt(_ x: Double) -> Int {
    x.isFinite ? Int(min(max(x, -1e9), 1e9)) : 0
}

enum Motion {
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.86)
    static let fade = Animation.easeOut(duration: 0.16)
    static let press = Animation.easeOut(duration: 0.12)
    /// Text and card swaps: slow enough to read as a change, not a flicker.
    static let swap = Animation.easeInOut(duration: 0.22)
    static let grab = Animation.spring(response: 0.24, dampingFraction: 0.7)
    static let pulse = Animation.easeInOut(duration: 1.2).repeatForever(autoreverses: true)
    static func respecting(_ reduce: Bool, _ animation: Animation = spring) -> Animation? { reduce ? nil : animation }
}

// MARK: - Glass & Surfaces

struct EdgeLight: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: .white.opacity(0.14), location: 0),
            .init(color: .white.opacity(0.07), location: 0.4),
            .init(color: .white.opacity(0.05), location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }
}

extension View {
    @ViewBuilder
    func glass<S: Shape>(_ shape: S, clear: Bool = false, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            var g: Glass = clear ? .clear : .regular
            let _ = { if let tint { g = g.tint(tint) }; if interactive { g = g.interactive() } }()
            self.glassEffect(g, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.fill(tint ?? .clear).allowsHitTesting(false))
        }
    }

    func glassCard(radius: CGFloat = Radius.card) -> some View {
        glass(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    func glassPill(clear: Bool = true, tint: Color? = nil, interactive: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        return background(shape.fill(Color.white.opacity(0.06)))
            .glass(shape, clear: clear, tint: tint ?? Color.black.opacity(0.35), interactive: interactive)
    }

    func card(padding: CGFloat = Space.m) -> some View {
        self.padding(padding).glassCard()
    }
}

struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 0
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(macOS 26.0, *) { GlassEffectContainer(spacing: spacing) { content() } }
        else { content() }
    }
}

struct CardBackground: View {
    var radius: CGFloat = Radius.card
    var body: some View { Color.clear.glassCard(radius: radius) }
}

// MARK: - Buttons & Switches

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { BodyView(configuration: configuration) }
    private struct BodyView: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            configuration.label
                .font(.body13Medium)
                .foregroundStyle(Color.paper.opacity(enabled ? 1 : 0.38))
                .frame(maxWidth: .infinity, minHeight: PanelMetrics.buttonHeight, maxHeight: PanelMetrics.buttonHeight)
                .background(shape.fill(Color.white.opacity(enabled && hovering ? 0.045 : 0)))
                .contentShape(shape)
                .glassPill(interactive: true)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .onHover { hovering = $0 }
                .animation(Motion.press, value: configuration.isPressed)
                .animation(Motion.fade, value: hovering)
                .animation(Motion.fade, value: enabled)
        }
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var accent = false
    func makeBody(configuration: Configuration) -> some View { BodyView(configuration: configuration, accent: accent) }
    private struct BodyView: View {
        let configuration: Configuration
        let accent: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            let fg: Color = !enabled ? .paper38 : (accent ? .accentBlue.opacity(hovering ? 1 : 0.9) : (hovering ? .paper : .paper62))
            configuration.label
                .font(.body13).foregroundStyle(fg)
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(Motion.fade, value: hovering)
        }
    }
}

struct IconButtonStyle: ButtonStyle {
    var glass = true
    func makeBody(configuration: Configuration) -> some View { BodyView(configuration: configuration, glass: glass) }
    private struct BodyView: View {
        let configuration: Configuration
        let glass: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            let base = configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? (hovering ? Color.paper : Color.paper.opacity(0.8)) : Color.paper38)
                .frame(minWidth: 28, minHeight: 28)
                .padding(.horizontal, glass ? 4 : 0)
                .background(RoundedRectangle(cornerRadius: Radius.small + 2, style: .continuous)
                    .fill(Color.white.opacity(!glass && enabled && hovering ? 0.07 : 0)))
                .contentShape(Capsule())
            Group { if glass { base.glassPill(interactive: true) } else { base } }
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
                .onHover { hovering = $0 }
                .animation(Motion.fade, value: hovering)
                .animation(Motion.press, value: configuration.isPressed)
        }
    }
}

struct GlassSwitch: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: { EmptyView() }
            .buttonStyle(Style(isOn: isOn))
            .accessibilityLabel(title)
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
    }

    private struct Style: ButtonStyle {
        let isOn: Bool
        func makeBody(configuration: Configuration) -> some View {
            Thumb(isOn: isOn, pressed: configuration.isPressed)
        }
    }

    private struct Thumb: View {
        let isOn: Bool
        let pressed: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        private static let springy = Animation.spring(response: 0.34, dampingFraction: 0.68)

        var body: some View {
            let track = Capsule()
            let thumbW: CGFloat = 20 + (pressed && !reduceMotion ? 6 : 0)
            let travel = (38 - thumbW) / 2 - 3
            ZStack {
                track.fill(Color.accentBlue.opacity(isOn ? 0.55 : 0)).blur(radius: 9).scaleEffect(x: 1.05, y: 1.1).allowsHitTesting(false)
                track.fill(Color.accentBlue.opacity(isOn ? 0.62 : 0)).frame(width: 38, height: 22)
                    .glass(track, clear: true, tint: isOn ? Color.accentBlue.opacity(0.7) : Color.white.opacity(hovering ? 0.12 : 0.07))
                track.strokeBorder(LinearGradient(colors: [.white.opacity(isOn ? 0.38 : 0.24), .white.opacity(0.03)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 0.5)
                    .frame(width: 38, height: 22).allowsHitTesting(false)
                track.fill(LinearGradient(colors: [.white, Color(white: 0.86)], startPoint: .top, endPoint: .bottom))
                    .overlay(track.strokeBorder(.white.opacity(0.65), lineWidth: 0.5))
                    .frame(width: thumbW, height: 16)
                    .shadow(color: .black.opacity(0.32), radius: 2.5, y: 1)
                    .offset(x: isOn ? travel : -travel)
            }
            .frame(width: 38, height: 22).contentShape(track)
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : Self.springy, value: isOn)
            .animation(reduceMotion ? nil : Self.springy, value: pressed)
            .animation(Motion.fade, value: hovering)
        }
    }
}

struct ConnectingSheen: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { tl in
            GeometryReader { geo in
                let phase = (tl.date.timeIntervalSinceReferenceDate / 1.7).truncatingRemainder(dividingBy: 1)
                let band = geo.size.width * 0.55
                LinearGradient(colors: [.white.opacity(0), Color.bloomHighlight.opacity(0.13), .white.opacity(0)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: band)
                    .offset(x: -band + (geo.size.width + band) * phase)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

// MARK: - Status, Sliders & Settings Group

struct StatusDot: View {
    enum Tone: Equatable { case live, idle, trouble }
    var tone: Tone
    var pulsing = false
    @State private var dim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color: Color = tone == .live ? .accentBlue : tone == .trouble ? .amber : .paper38
        Circle().fill(color).frame(width: 6, height: 6).opacity(dim ? 0.4 : 1)
            .animation(Motion.fade, value: tone)
            .onChange(of: pulsing, initial: true) { _, now in
                withAnimation(now && !reduceMotion ? Motion.pulse : Motion.fade) { dim = now && !reduceMotion }
            }
            .accessibilityHidden(true)
    }
}

struct DALISlider: View {
    @Binding var value: Double
    var live = false
    var enabled = true
    @State private var grab: Double?
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let knob: CGFloat = 14

    var body: some View {
        let fill: Color = !enabled ? .paper38 : (live ? .paper.opacity(0.62) : .paper)
        GeometryReader { geo in
            let travel = max(geo.size.width - knob, 1)
            let x = CGFloat(min(max(value, 0), 100) / 100) * travel
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.16)).frame(height: 4)
                Capsule().fill(fill).frame(width: x + knob / 2, height: 4)
                Circle().fill(Color.white.opacity(enabled ? 1 : 0.45)).frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.35), radius: grab != nil ? 4 : 2, y: 1)
                    .scaleEffect(reduceMotion || !enabled ? 1 : (grab != nil ? 1.16 : (hovering ? 1.07 : 1)))
                    .offset(x: x)
            }
            .frame(height: geo.size.height).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard enabled else { return }
                    if grab == nil {
                        let c = x + knob / 2
                        grab = abs(g.startLocation.x - c) <= knob ? Double(c - g.startLocation.x) : .nan
                    }
                    let off = grab.flatMap { $0.isNaN ? nil : $0 } ?? 0
                    value = Double(min(max((g.location.x + off - knob / 2) / travel, 0), 1)) * 100
                }
                .onEnded { _ in grab = nil })
            .onHover { hovering = $0 }
            .animation(Motion.grab, value: grab != nil)
            .animation(Motion.fade, value: hovering)
        }
        .frame(height: 20).animation(Motion.fade, value: live).animation(Motion.fade, value: enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityValue("\(safeInt(value.rounded())) percent")
        .accessibilityAdjustableAction { dir in
            if dir == .increment { value = min(100, value + 5) }
            else if dir == .decrement { value = max(0, value - 5) }
        }
        .focusable(enabled).focusEffectDisabled()
        .onKeyPress(.leftArrow) { value = max(0, value - 1); return .handled }
        .onKeyPress(.rightArrow) { value = min(100, value + 1); return .handled }
    }
}

struct SliderRow<Label: View>: View {
    @Binding var value: Double
    var live = false, enabled = true
    var readout: String
    var labelWidth: CGFloat = 72
    @ViewBuilder var label: () -> Label

    var body: some View {
        HStack(spacing: Space.m) {
            label().frame(width: labelWidth, alignment: .leading)
            DALISlider(value: $value, live: live, enabled: enabled)
            Text(readout).font(.readout).foregroundStyle(enabled ? Color.paper62 : Color.paper38)
                .contentTransition(.numericText()).animation(Motion.fade, value: readout)
                .frame(minWidth: 30, alignment: .trailing)
        }
    }
}

struct SettingsGroup<Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let title { Text(title).font(.captionMedium).foregroundStyle(Color.paper62).padding(.leading, Space.m) }
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: content()) { rows in
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                        if i > 0 { Rectangle().fill(Color.hairline).frame(height: 0.5).padding(.leading, Space.m) }
                        row.padding(.horizontal, Space.m).padding(.vertical, 10)
                    }
                }
            }
            .glassCard(radius: Radius.card)
            if let footer {
                Text(footer).font(.caption).foregroundStyle(Color.paper38)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, Space.m)
            }
        }
    }
}
