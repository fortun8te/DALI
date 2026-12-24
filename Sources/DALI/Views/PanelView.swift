// DALI — main window, footer, AppKit window plumbing, and store presentation helpers.

import SwiftUI
import AppKit

// MARK: - Main Panel

struct PanelView: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        GlassGroup {
            VStack(spacing: 0) {
                PanelHeader().frame(height: PanelMetrics.headerHeight).padding(.bottom, Space.m)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                RoomButton().padding(.bottom, Space.m)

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
}

/// Wordmark and room status. Shared by the window and the menu bar panel.
struct PanelHeader: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        HStack(alignment: .center) {
            Text("DALI").font(.wordmark(22)).tracking(0.35).foregroundStyle(Color.paper)
            Spacer()
            HStack(spacing: 6) {
                StatusDot(tone: store.statusTone, pulsing: store.statusPulsing)
                Text(store.statusText)
                    .font(.captionMedium)
                    .foregroundStyle(store.statusTone == .trouble ? Color.amber : Color.paper.opacity(0.74))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(Motion.swap, value: store.statusText)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Status: \(store.statusText)")
        }
    }
}

/// The one big button. Shared by the window and the menu bar panel.
struct RoomButton: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if store.isError { store.retryAfterError() }
            else { store.bigButtonTapped() }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: store.primarySymbol)
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
                Text(store.primaryVerb)
            }
            .contentTransition(.opacity)
            .animation(Motion.respecting(reduceMotion, Motion.swap), value: store.primaryVerb)
        }
        .buttonStyle(PrimaryButtonStyle())
        .overlay { if store.phase == .starting && !reduceMotion { ConnectingSheen().transition(.opacity) } }
        .animation(Motion.swap, value: store.phase == .starting)
        .accessibilityLabel(store.primaryVerb)
    }
}

struct RoomBackdrop: View {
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
    @Environment(\.openWindow) private var openWindow
    var inMenuBar = false

    var body: some View {
        HStack(spacing: Space.xs) {
            if store.mode == .mirror { SourcePicker().layoutPriority(1) }
            Spacer(minLength: 0)
            if store.videoInSync { DelayLabel().transition(.opacity) }
            if store.hasRoomPlan { ExtrasButton() }
            if inMenuBar {
                Menu {
                    Button("Open DALI") {
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    Button("Settings…") {
                        openSettings()
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    Divider()
                    Button("Quit DALI") { NSApp.terminate(nil) }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.paper.opacity(0.82))
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .help("DALI options").accessibilityLabel("DALI options")
            } else {
                Button { openSettings() } label: {
                    Image(systemName: "gearshape").symbolRenderingMode(.hierarchical)
                        .font(.system(size: 13, weight: .regular))
                }
                .buttonStyle(IconButtonStyle(glass: false))
                .help("Settings").accessibilityLabel("Settings")
            }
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
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .medium)).accessibilityHidden(true)
            }
            .foregroundStyle(Color.paper.opacity(hovering ? 1 : 0.78))
            .padding(.horizontal, 8).frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help("Audio source: \(store.source.label)").accessibilityLabel("Audio source").accessibilityValue(store.source.label)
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

/// A quiet status, not a control: it only says the picture is being held
/// back to match the speakers. The explanation lives in its tooltip.
struct DelayLabel: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        Image(systemName: "play.rectangle.on.rectangle")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color.bloomHighlight)
            .frame(width: 24, height: 28)
            .accessibilityLabel("Video delay active")
            .accessibilityValue(store.roomDelayLabel)
            .help("The browser is delaying video by \(store.roomDelayLabel) to match the room.")
    }
}

struct ExtrasButton: View {
    @Environment(DALIStore.self) private var store
    @State private var showing = false

    var body: some View {
        let count = store.enabledExtras.count
        Button { showing.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: count > 0 ? "hifispeaker.2.fill" : "hifispeaker.2")
                    .font(.system(size: 12, weight: .medium)).contentTransition(.symbolEffect(.replace))
                if count > 0 { Text("\(count)").font(.captionMedium.monospacedDigit()).transition(.opacity) }
            }
            .foregroundStyle(count > 0 ? Color.bloomHighlight : Color.paper.opacity(0.8))
            .animation(Motion.fade, value: count)
        }
        .buttonStyle(IconButtonStyle(glass: false))
        .help("Other rooms").accessibilityLabel("Other rooms").accessibilityValue(count > 0 ? "\(count) playing" : "None playing")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ExtrasList().task { await store.refreshSpeakers() }
        }
    }
}

/// Every speaker outside the front and back pairs. Found ones first in a steady
/// order, so a row never jumps away under the pointer when it is switched.
struct ExtrasList: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        let found = store.extras.filter(\.available), missing = store.extras.filter { !$0.available }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Other rooms").font(.emphasis).foregroundStyle(Color.paper)
                Spacer()
                Button { Task { await store.refreshSpeakers() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(IconButtonStyle(glass: false)).disabled(store.isDiscovering)
                    .help("Look for speakers again").accessibilityLabel("Refresh speakers")
            }
            .padding(.horizontal, Space.l).padding(.top, Space.m).padding(.bottom, Space.xs)
            ScrollView {
                VStack(spacing: Space.xs) {
                    if store.extras.isEmpty {
                        Text("No other speakers found. Check their power and Wi-Fi.").font(.caption).foregroundStyle(Color.paper62)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(found) { ExtraRow(speaker: $0) }
                    ForEach(missing) { ExtraRow(speaker: $0) }
                    if let message = store.discoveryMessage { Text(message).font(.caption).foregroundStyle(Color.paper62) }
                }
                .padding(.horizontal, Space.l).padding(.top, Space.s).padding(.bottom, Space.l)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 300).frame(maxHeight: 340)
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
            .background(WindowVisibilityReader(isVisible: $visible).frame(width: 0, height: 0))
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
        case .starting: "Cancel"
        case .streaming: mode == .player ? (isPlaying ? "Pause" : "Resume") : "Stop"
        case .error: "Try again"
        }
    }

    var primarySymbol: String {
        switch phase {
        case .idle: "play.fill"
        case .starting: "xmark"
        case .streaming: playerMode ? (isPlaying ? "pause.fill" : "play.fill") : "stop.fill"
        case .error: "arrow.clockwise"
        }
    }

    var statusText: String {
        switch roomChrome {
        case .idle: "Ready"
        case .starting: "Connecting"
        case .live: "Live"
        case .paused: "Paused"
        case .muted: "Muted"
        case .catchingUp:
            // Only another room is still joining: the pairs already play, so say what is happening.
            joiningRooms.map { $0.count == 1 ? "Adding \($0[0].shortName)" : "Adding rooms" } ?? "Catching up"
        case .speakerOut:
            switch unreachable.map(\.kind) {
            case [.front]: front?.available == false ? "Front offline" : "Front reconnecting"
            case [.back]: back?.available == false ? "Back offline" : "Back reconnecting"
            case [.extra]: "\(unreachable[0].shortName) \(unreachable[0].available ? "reconnecting" : "offline")"
            default: "Speakers unavailable"
            }
        case .error: ptpDegraded && phase == .streaming ? "Sync limited" : "Needs attention"
        }
    }

    private var unreachable: [RoomSpeaker] { speakers.filter { $0.enabled && (!$0.available || $0.health == .trouble) } }
    private var joiningRooms: [RoomSpeaker]? {
        let joining = speakers.filter { $0.enabled && $0.health != .live }
        return joining.isEmpty || joining.contains { $0.kind != .extra } ? nil : joining
    }

    var statusTone: StatusDot.Tone {
        switch roomChrome {
        case .live, .catchingUp, .starting: .live
        case .idle, .paused, .muted: .idle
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

    var videoInSync: Bool {
        phase == .streaming && !playerMode && audibleNowPlaying.contains(where: \.held)
    }
    var hasRoomPlan: Bool { front != nil || back != nil }
    var enabledExtras: [RoomSpeaker] { extras.filter(\.enabled) }

    var audibleNowPlaying: [NowItem] {
        guard phase == .streaming else { return [] }
        let all = nowPlaying.items
        if case .app(_, let name) = source { return all.filter { name.localizedCaseInsensitiveContains($0.app) } }
        return all
    }

    func isLit(_ speaker: RoomSpeaker?) -> Bool {
        guard let speaker, speaker.enabled, speaker.available, phase == .streaming else { return false }
        return speaker.health == .live || speaker.health == .connecting
    }

    func tone(for speaker: RoomSpeaker) -> StatusDot.Tone {
        guard speaker.enabled else { return .idle }
        guard speaker.available else { return .trouble }
        guard phase.isOn else { return .idle }
        switch speaker.health {
        case .live, .connecting: return .live
        case .trouble: return .trouble
        case .off: return .idle
        }
    }
}
