// DALI — main window, footer, AppKit window plumbing, and store presentation helpers.

import SwiftUI
import AppKit

// MARK: - Main Panel

struct PanelView: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassGroup {
            VStack(spacing: 0) {
                header.frame(height: PanelMetrics.headerHeight).padding(.bottom, Space.m)
                Button { store.bigButtonTapped() } label: {
                    Text(store.primaryVerb).contentTransition(.opacity)
                        .animation(Motion.swap, value: store.primaryVerb)
                }
                .buttonStyle(PrimaryButtonStyle())
                .overlay { if store.phase == .starting && !reduceMotion { ConnectingSheen().transition(.opacity) } }
                .animation(Motion.swap, value: store.phase == .starting)
                .disabled(store.isError)
                .padding(.bottom, Space.m)

                Group {
                    if let message = store.errorMessage ?? Self.previewError { ErrorCard(message: message).transition(.opacity) }
                    else { RoomCard().transition(.opacity) }
                }
                .frame(maxHeight: .infinity)
                .animation(Motion.swap, value: store.isError)

                PanelFooter().padding(.top, Space.m)
            }
            .padding(.horizontal, Space.l)
            .padding(.top, PanelMetrics.titlebar)
            .padding(.bottom, Space.l)
        }
        .frame(width: PanelMetrics.width, height: PanelMetrics.height)
        .background(RoomBackdrop().ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            await store.refreshSpeakers()
            await store.loadLibrary()
        }
    }

    private static var previewError: String? {
        DALIStore.isPreview ? ProcessInfo.processInfo.environment["DALI_PREVIEW_ERROR"] : nil
    }

    private var header: some View {
        HStack(alignment: .center) {
            Text("DALI").font(.wordmark(22)).foregroundStyle(Color.paper)
            Spacer()
            HStack(spacing: 6) {
                StatusDot(tone: store.statusTone, pulsing: store.statusPulsing)
                Text(store.statusText)
                    .font(.caption).foregroundStyle(Color.paper62)
                    .contentTransition(.opacity)
                    .animation(Motion.swap, value: store.statusText)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Status: \(store.statusText)")
        }
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }
}

private struct RoomBackdrop: View {
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.ink
                LinearGradient(stops: [
                    .init(color: .ink, location: 0),
                    .init(color: Color(white: 4 / 255), location: 0.48),
                    .init(color: Color(white: 5 / 255), location: 1),
                ], startPoint: .top, endPoint: .bottom)
                RadialGradient(stops: [
                    .init(color: .white.opacity(0.025), location: 0),
                    .init(color: .white.opacity(0.008), location: 0.42),
                    .init(color: .clear, location: 1),
                ], center: .init(x: 0.5, y: 0.78), startRadius: 0, endRadius: geo.size.width * 0.9)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Footer

struct PanelFooter: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: Space.xs) {
            if store.mode == .mirror { SourcePicker() }
            Spacer(minLength: 0)
            DelayLabel()
            if store.hasRoomPlan { ExtrasButton() }
            Button { openSettings() } label: {
                Image(systemName: "gearshape").symbolRenderingMode(.hierarchical)
                    .font(.system(size: 13, weight: .regular))
            }
            .buttonStyle(IconButtonStyle(glass: false))
            .help("Settings").accessibilityLabel("Settings")
        }
        .padding(.horizontal, 6)
        .frame(height: PanelMetrics.footerHeight)
        .glassPill()
    }
}

struct SourcePicker: View {
    @Environment(DALIStore.self) private var store
    @State private var apps: [(pid: pid_t, name: String)] = []
    @State private var hovering = false

    var body: some View {
        Menu {
            Button { store.source = .system } label: {
                if store.source == .system { Label("All audio", systemImage: "checkmark") } else { Text("All audio") }
            }
            Divider()
            ForEach(apps, id: \.pid) { app in
                Button { store.source = .app(pid: app.pid, name: app.name) } label: {
                    if case .app(let pid, _) = store.source, pid == app.pid { Label(app.name, systemImage: "checkmark") }
                    else { Text(app.name) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(store.source.label).font(.body13).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .medium))
            }
            .foregroundStyle(hovering ? Color.paper : Color.paper62)
            .padding(.horizontal, 10).frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help("Choose all audio or one app").accessibilityLabel("Audio source")
        .onHover { over in hovering = over; if over { refreshApps() } }
        .animation(Motion.fade, value: hovering)
        .onAppear { refreshApps() }
    }

    private func refreshApps() {
        let me = ProcessInfo.processInfo.processIdentifier
        apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
            .compactMap { app in app.localizedName.map { (app.processIdentifier, $0) } }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }
}

struct DelayLabel: View {
    @Environment(DALIStore.self) private var store
    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        let synced = store.videoInSync
        Button { showing.toggle() } label: {
            Text("Video in sync")
                .font(.caption).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(Color.accentBlue.opacity(hovering || showing ? 0.95 : 0.7))
                .padding(.horizontal, 6).frame(height: 28)
                .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .opacity(synced ? 1 : 0).allowsHitTesting(synced).accessibilityHidden(!synced)
        .buttonStyle(.plain).onHover { hovering = $0 }
        .animation(Motion.fade, value: hovering).animation(Motion.fade, value: synced)
        .help("About video sync")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            Text("The browser companion delays the picture to match the speakers.")
                .font(.body13).foregroundStyle(Color.paper62)
                .fixedSize(horizontal: false, vertical: true).padding(Space.m).frame(width: 248)
        }
    }
}

struct ExtrasButton: View {
    @Environment(DALIStore.self) private var store
    @State private var showing = false

    var body: some View {
        let extras = store.extras
        let enabledCount = extras.filter(\.enabled).count
        Button { showing.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: "plus").symbolRenderingMode(.hierarchical).font(.system(size: 13))
                if enabledCount > 0 { Text("\(enabledCount)").font(.caption.monospacedDigit()) }
            }
        }
        .buttonStyle(IconButtonStyle(glass: false))
        .help("More speakers").accessibilityLabel("More speakers")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ScrollView {
                VStack(spacing: Space.l) {
                    if extras.isEmpty {
                        Text("No other speakers found. Check their power and Wi-Fi.").font(.caption).foregroundStyle(Color.paper62)
                    }
                    ForEach(extras) { SpeakerControlRow(speaker: $0) }
                    if let message = store.discoveryMessage { Text(message).font(.caption).foregroundStyle(Color.paper62) }
                    Button("Look again") { Task { await store.refreshSpeakers() } }
                        .buttonStyle(SecondaryButtonStyle(accent: true)).disabled(store.isDiscovering)
                }
                .padding(Space.l)
            }
            .scrollIndicators(.never).frame(width: 300).frame(maxHeight: 280)
            .task { await store.refreshSpeakers() }
        }
    }
}

// MARK: - Window Support

struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ConfiguratorView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ConfiguratorView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let w = self?.window else { return }
                    w.titlebarAppearsTransparent = true
                    w.titleVisibility = .hidden
                    w.titlebarSeparatorStyle = .none
                    w.styleMask.insert(.fullSizeContentView)
                    w.isOpaque = true
                    w.backgroundColor = .daliInk
                    w.hasShadow = true
                    w.appearance = NSAppearance(named: .darkAqua)
                    w.standardWindowButton(.zoomButton)?.isEnabled = false
                    w.isMovableByWindowBackground = false
                }
            }
        }
    }
}

struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.onChange = { if isVisible != $0 { isVisible = $0 } }
        return v
    }
    func updateNSView(_ nsView: ProbeView, context: Context) {}

    final class ProbeView: NSView {
        var onChange: ((Bool) -> Void)?
        nonisolated(unsafe) private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { onChange?(false); return }
            let winNames: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
            ]
            for name in winNames {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.report(closing: closing) }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            report()
        }

        private func report(closing: Bool = false) {
            guard !closing, let window else { onChange?(false); return }
            onChange?(window.isVisible && window.occlusionState.contains(.visible) && !window.isMiniaturized && !NSApp.isHidden)
        }

        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
    }
}

extension View {
    func visibleTask<ID: Equatable>(id: ID, _ action: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(VisibleTask(id: id, action: action))
    }
}

private struct VisibleTask<ID: Equatable>: ViewModifier {
    struct Key: Equatable { let id: ID; let visible: Bool }
    let id: ID
    let action: @MainActor @Sendable () async -> Void
    @State private var visible = true

    func body(content: Content) -> some View {
        content
            .background(WindowVisibilityReader(isVisible: $visible))
            .task(id: Key(id: id, visible: visible)) { if visible { await action() } }
    }
}

// MARK: - Store Presentation

extension DALIStore {
    var isError: Bool { if case .error = phase { return true }; return false }
    var errorMessage: String? { if case .error(let message) = phase { return message }; return nil }

    var primaryVerb: String {
        switch phase {
        case .idle: mode == .player ? "Play to room" : "Play everywhere"
        case .starting: "Connecting…"
        case .streaming: mode == .player ? (isPlaying ? "Pause" : "Resume") : "Stop"
        case .error: "Fix the issue below"
        }
    }

    var statusText: String {
        switch roomChrome {
        case .idle: "Ready"
        case .starting: "Connecting"
        case .live: "Live"
        case .muted: "Muted"
        case .catchingUp: "Catching up"
        case .speakerOut: "Speaker out"
        case .error: "Needs you"
        }
    }

    var statusTone: StatusDot.Tone {
        switch roomChrome {
        case .live, .catchingUp, .starting: .live
        case .idle, .muted: .idle
        case .speakerOut, .error: .trouble
        }
    }

    var statusPulsing: Bool { roomChrome == .starting || roomChrome == .catchingUp }

    var roomDelayMs: Int {
        phase == .streaming ? max(0, safeInt((roomDelaySec * 1000).rounded())) : currentStartBufferMs + 200
    }

    var roomDelayLabel: String {
        let ms = roomDelayMs
        return ms >= 1000 ? String(format: "%.1f s", Double(ms) / 1000) : "\(ms) ms"
    }

    var videoInSync: Bool { phase == .streaming && (browserExtensionVersion != nil || nowPlaying.anyHeld) }
    var hasRoomPlan: Bool { front != nil || back != nil }
    var enabledExtras: [RoomSpeaker] { extras.filter(\.enabled) }

    var audibleNowPlaying: [NowItem] {
        let all = nowPlaying.items
        if case .app(_, let name) = source { return all.filter { name.localizedCaseInsensitiveContains($0.app) } }
        return all
    }

    func isLit(_ speaker: RoomSpeaker?) -> Bool {
        guard let speaker, speaker.enabled, phase == .streaming else { return false }
        return speaker.health == .live || speaker.health == .connecting
    }

    func tone(for speaker: RoomSpeaker) -> StatusDot.Tone {
        guard speaker.enabled, phase.isOn else { return .idle }
        switch speaker.health {
        case .live, .connecting: return .live
        case .trouble: return .trouble
        case .off: return .idle
        }
    }
}
