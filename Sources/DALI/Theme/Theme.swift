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
        Sheen()
            .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    /// The band slides in the screen's own time; the app does nothing per frame.
    private struct Sheen: NSViewRepresentable {
        func makeNSView(context: Context) -> SheenView { SheenView() }
        func updateNSView(_ view: SheenView, context: Context) {}
    }

    private final class SheenView: NSView {
        private let band = CAGradientLayer()
        private var token: NSObjectProtocol?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            let light = NSColor(Color.bloomHighlight).withAlphaComponent(0.13)
            band.colors = [light.withAlphaComponent(0).cgColor, light.cgColor, light.withAlphaComponent(0).cgColor]
            band.startPoint = CGPoint(x: 0, y: 0.5); band.endPoint = CGPoint(x: 1, y: 0.5)
            layer?.addSublayer(band)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); apply() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = window.map { NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: $0, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            } }
            apply()
        }

        private func apply() {
            let size = bounds.size, w = size.width * 0.55
            band.removeAnimation(forKey: "sheen")
            CATransaction.begin(); CATransaction.setDisableActions(true)
            band.frame = CGRect(x: -w, y: 0, width: w, height: size.height)
            CATransaction.commit()
            guard size.width > 1, window?.occlusionState.contains(.visible) == true else { return }
            let a = CABasicAnimation(keyPath: "position.x")
            a.fromValue = -w / 2; a.toValue = size.width + w / 2
            a.duration = 1.7; a.repeatCount = .infinity
            a.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            band.add(a, forKey: "sheen")
        }
    }
}

// MARK: - Status, Sliders & Settings Group

/// A slow breath that the screen itself plays, so the app sleeps while it runs.
/// The same thing as a repeating SwiftUI animation redrew the whole window at the
/// screen's full rate, a fifth of a core, also while covered, and could outlive its state.
private struct Breathing<Content: View>: NSViewRepresentable {
    let on: Bool, from: Double, to: Double, delay: Double
    let content: Content

    func makeNSView(context: Context) -> BreathingView<Content> { BreathingView(rootView: content) }
    func updateNSView(_ view: BreathingView<Content>, context: Context) {
        view.rootView = content
        view.breath = on ? .init(from: from, to: to, delay: delay) : nil
    }
}

private final class BreathingView<Content: View>: NSHostingView<Content> {
    struct Breath: Equatable { let from: Double, to: Double, delay: Double }
    var breath: Breath? { didSet { if breath != oldValue { apply() } } }
    private var token: NSObjectProtocol?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let token { NotificationCenter.default.removeObserver(token) }
        token = window.map { NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: $0, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        } }
        clipsToBounds = false
        apply()
    }

    /// Nothing breathes in a window nobody can see.
    private func apply() {
        wantsLayer = true
        layer?.removeAnimation(forKey: "breath")
        guard let breath, let layer, window?.occlusionState.contains(.visible) == true else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = breath.from; a.toValue = breath.to
        a.duration = 1.2; a.autoreverses = true; a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        a.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + breath.delay
        a.fillMode = .backwards
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
        layer.add(a, forKey: "breath")
    }
}

extension View {
    /// Fills the space it is given, so give a small view its own frame.
    func breathing(_ on: Bool, from: Double, to: Double, delay: Double = 0) -> some View {
        Breathing(on: on, from: from, to: to, delay: delay, content: self)
    }
}

struct StatusDot: View {
    enum Tone: Equatable { case live, idle, trouble }
    var tone: Tone
    var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color: Color = tone == .live ? .accentBlue : tone == .trouble ? .amber : .paper38
        Circle().fill(color).frame(width: 6, height: 6)
            .shadow(color: tone == .idle ? .clear : color.opacity(0.52), radius: 3)
            .animation(Motion.fade, value: tone)
            .breathing(pulsing && !reduceMotion, from: 1, to: 0.4)
            .frame(width: 6, height: 6)
            .accessibilityHidden(true)
    }
}

struct DALISlider: View {
    @Binding var value: Double
    var live = false
    var enabled = true
    var onCommit: () -> Void = {}
    var spokenValue: String? = nil
    /// Fills from the middle, for a control that rests at the centre.
    var centered = false
    @GestureState private var grab: CGFloat?
    @FocusState private var focused: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    private let knob: CGFloat = 14
    private var active: Bool { enabled && environmentEnabled }
    private var tracking: Bool { active && (grab != nil || hovering || (focused && appearsActive)) }

    static func position(_ value: Double, width: CGFloat, knob: CGFloat) -> CGFloat {
        CGFloat(min(max(value.isFinite ? value : 0, 0), 100) / 100) * max(0, width - knob)
    }

    static func dragValue(at x: CGFloat, offset: CGFloat, width: CGFloat, knob: CGFloat) -> Double? {
        guard x.isFinite, offset.isFinite, width.isFinite, width > knob else { return nil }
        return 100 * Double(min(max((x + offset - knob / 2) / (width - knob), 0), 1))
    }

    private func step(_ delta: Double) -> KeyPress.Result {
        guard active else { return .ignored }
        value = min(100, max(0, value + delta))
        onCommit()
        return .handled
    }

    var body: some View {
        let fill: Color = !active ? .paper38 : (live ? .bloomHighlight : .paper)
        GeometryReader { geo in
            let width = geo.size.width
            let x = Self.position(value, width: width, knob: knob)
            let center = x + knob / 2
            let height: CGFloat = tracking && !reduceMotion ? 5 : 4
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(contrast == .increased ? 0.36 : 0.18)).frame(height: height)
                Capsule().fill(fill.opacity(tracking || !live ? 1 : 0.86))
                    .frame(width: centered ? abs(center - width / 2) : center, height: height)
                    .offset(x: centered ? min(center, width / 2) : 0)
                Circle().fill(Color.white.opacity(active ? 1 : 0.45))
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.38), radius: 2, y: 1)
                    .overlay {
                        if focused && active && appearsActive {
                            Circle().strokeBorder(Color.bloomHighlight, lineWidth: 1.5).padding(-3)
                        }
                    }
                    .scaleEffect(reduceMotion || !active ? 1 : (grab != nil ? 1.13 : (hovering ? 1.06 : 1)))
                    .offset(x: x)
            }
            .frame(width: width, height: geo.size.height, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($grab) { g, offset, _ in
                    guard active, offset == nil else { return }
                    let delta = center - g.startLocation.x
                    offset = abs(delta) <= knob / 2 + 3 ? delta : 0
                }
                .onChanged { g in
                    guard active else { return }
                    let delta = center - g.startLocation.x
                    let offset = grab ?? (abs(delta) <= knob / 2 + 3 ? delta : 0)
                    if let next = Self.dragValue(at: g.location.x, offset: offset, width: width, knob: knob) {
                        value = next
                    }
                }
                .onEnded { _ in if active { onCommit() } })
            .onHover { hovering = $0 }
            .animation(Motion.respecting(reduceMotion, Motion.grab), value: grab != nil)
            .animation(Motion.respecting(reduceMotion, Motion.fade), value: hovering)
        }
        .frame(height: 24).animation(Motion.fade, value: live).animation(Motion.fade, value: active)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { value }, set: { next in
                guard active, next.isFinite else { return }
                value = min(100, max(0, next))
                onCommit()
            }), in: 0...100, step: 1)
            .accessibilityValue(spokenValue ?? "\(safeInt(value.rounded())) percent")
            .disabled(!active)
        }
        .focusable(active).focused($focused).focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .downArrow, .rightArrow, .upArrow]) { press in
            step(press.key == .leftArrow || press.key == .downArrow ? -1 : 1)
        }
        .disabled(!enabled)
    }
}

struct SliderRow<Label: View>: View {
    @Binding var value: Double
    var live = false, enabled = true
    var readout: String
    var labelWidth: CGFloat = 72
    var title: String
    var onCommit: () -> Void = {}
    @ViewBuilder var label: () -> Label

    var body: some View {
        HStack(spacing: Space.m) {
            label().frame(width: labelWidth, alignment: .leading).accessibilityHidden(true)
            DALISlider(value: $value, live: live, enabled: enabled, onCommit: onCommit, spokenValue: readout)
                .accessibilityLabel(title)
            Text(readout).font(.readout).foregroundStyle(enabled ? Color.paper62 : Color.paper38)
                .frame(minWidth: 30, alignment: .trailing).accessibilityHidden(true)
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
