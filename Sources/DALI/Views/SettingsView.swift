// DALI — Settings window: one page. Volume, switches and other rooms live in the main window.

import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        ScrollViewReader { page in
            ScrollView {
                SettingsPage().padding(.horizontal, Space.l).padding(.top, Space.s).padding(.bottom, Space.l)
            }
            .scrollIndicators(.automatic)
            .modifier(NoScrollEdgeEffect())
            // The window is short: bring the test into view when it opens.
            .onChange(of: store.isSpeakerTesting) { _, open in
                if open { withAnimation(Motion.spring) { page.scrollTo(SpeakerTest.anchor, anchor: .center) } }
            }
        }
        .frame(width: 400, height: 512)
        .background(Color.ink.ignoresSafeArea())
        .background(WindowConfigurator())
        .preferredColorScheme(.dark)
    }
}

struct SettingsPage: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            SettingsGroup(title: "Speakers") {
                SettingLine(title: "Front") { placementPicker(.front, excluding: store.backName) }
                SettingLine(title: "Back") { placementPicker(.back, excluding: store.frontName) }
                SpeakerTest().id(SpeakerTest.anchor)
            }

            SettingsGroup(title: "Video") {
                LipSyncTrim()
                SettingLine(title: "Browser") {
                    HStack(spacing: 6) {
                        StatusDot(tone: store.browserExtensionVersion != nil ? .live : .idle)
                        Text(store.browserExtensionVersion == nil ? "Not detected" : (store.videoInSync ? "Delaying video" : "Connected"))
                            .font(.captionMedium).foregroundStyle(Color.paper62)
                    }
                    .help(store.browserExtensionVersion.map { "DALI Video Sync \($0)" } ?? "Open a browser with DALI Video Sync enabled.")
                }
            }

            SettingsGroup(title: "App") {
                LaunchAtLogin()
                SettingLine(title: "Sound engine") {
                    Button("Restart") { store.restartEngine() }
                        .buttonStyle(SecondaryButtonStyle(accent: true))
                        .help("Restart it if speakers stop responding")
                }
            }

            FineTuning()
            AboutLine()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .visibleTask(id: 0) {
            while !Task.isCancelled { await store.refreshSpeakers(); try? await Task.sleep(for: .seconds(4)) }
        }
    }

    private func placementPicker(_ kind: RoomSpeaker.Kind, excluding other: String) -> some View {
        // Found speakers sorted, then saved ones that are offline right now at the end.
        var names = Array(Set(store.speakers.map(\.name))).sorted()
        for saved in [store.frontName, store.backName] where !saved.isEmpty && !names.contains(saved) {
            names.append(saved)
        }
        let binding = Binding(get: { kind == .front ? store.frontName : store.backName },
                              set: { name in store.setPlacement(kind, for: store.speakers.first { $0.name == name }) })
        return Picker(kind == .front ? "Front" : "Back", selection: binding) {
            Text("None").tag("")
            ForEach(names.filter { $0 != other }, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden().frame(width: 180)
    }
}

private struct SettingLine<Trailing: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body13).foregroundStyle(Color.paper)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(Color.paper62).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Space.s)
            trailing()
        }
    }
}

private struct LaunchAtLogin: View {
    // macOS owns this: it can also be switched in System Settings, so read it instead of remembering it.
    @State private var status = SMAppService.mainApp.status
    @State private var loginMessage: String?

    private var isOn: Bool { status == .enabled || status == .requiresApproval }

    var body: some View {
        SettingLine(title: "Launch at login", detail: loginMessage) {
            GlassSwitch(title: "Launch at login", isOn: Binding(get: { isOn }, set: { changeLoginItem($0) }))
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        status = SMAppService.mainApp.status
        loginMessage = status == .requiresApproval
            ? "Allow DALI in System Settings › General › Login Items." : nil
    }

    private func changeLoginItem(_ enabled: Bool) {
        guard enabled != isOn, !DALIStore.isPreview else { return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            refresh()
        } catch {
            refresh()
            loginMessage = "Couldn’t change launch at login. Check Login Items in System Settings."
        }
    }
}

private struct AboutLine: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let info = Bundle.main.infoDictionary
        HStack(spacing: Space.m) {
            Text("DALI \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))")
                .font(.caption).foregroundStyle(Color.paper38)
            Spacer()
            Button("Setup guide") { openWindow(id: "setup") }
            Button("Open log") {
                NSWorkspace.shared.open(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("DALI/engine/var/owntone.log"))
            }
        }
        .buttonStyle(SecondaryButtonStyle()).padding(.horizontal, Space.m)
    }
}

private struct FineTuning: View {
    @Environment(DALIStore.self) private var store
    @AppStorage("dali.showFineTuning") private var showFineTuning = false

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: Space.s) {
            Button { withAnimation(Motion.spring) { showFineTuning.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(showFineTuning ? 90 : 0))
                    Text("Fine tuning")
                }
            }
            .buttonStyle(SecondaryButtonStyle()).padding(.leading, Space.m)

            if showFineTuning {
                let active = store.speakers.filter { $0.kind != .extra || $0.enabled }
                SettingsGroup {
                    SliderRow(value: $store.volumeLimit, readout: "\(safeInt(store.volumeLimit.rounded()))%", labelWidth: 96, title: "Volume limit", onCommit: store.finishVolumeEdit) {
                        Text("Volume limit").font(.body13).foregroundStyle(Color.paper)
                    }
                    Text("100% leaves speaker loudness unchanged.").font(.caption).foregroundStyle(Color.paper62)
                    ForEach(active) { sp in
                        if sp.levelCurve != nil {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: Space.s) {
                                    Text(sp.name).font(.body13).foregroundStyle(Color.paper).lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text("\(safeInt((store.effectiveGain(sp) * 100).rounded()))% now")
                                        .font(.readout).foregroundStyle(Color.paper62)
                                }
                                BalanceTrimControl(speaker: sp)
                                Text("Use − and + to match the other speaker.").font(.caption).foregroundStyle(Color.paper62)
                            }
                        } else {
                            HStack(spacing: Space.s) {
                                SliderRow(value: Binding(get: { (sp.gain - 0.25) / 3.75 * 100 },
                                                         set: { store.setGain(0.25 + $0 / 100 * 3.75, for: sp) }),
                                          readout: "\(safeInt((sp.gain * 100).rounded()))%", labelWidth: 96, title: "\(sp.name) loudness", onCommit: store.finishVolumeEdit) {
                                    Text(sp.name).font(.body13).foregroundStyle(Color.paper)
                                        .lineLimit(1).help("\(sp.name) loudness adjustment")
                                }
                                if sp.gain != 1 {
                                    Button("Reset") { store.setGain(1, for: sp) }
                                        .buttonStyle(SecondaryButtonStyle()).accessibilityLabel("Reset \(sp.name) loudness")
                                }
                            }
                        }
                    }
                    ForEach(active) { SpeakerCurveEditor(speaker: $0) }
                }
            }
        }
    }
}

/// Every speaker on its own, or anything in between. The faders rest in the middle,
/// where the room plays exactly as set.
struct SpeakerTest: View {
    static let anchor = "speaker-test"
    @Environment(DALIStore.self) private var store

    var body: some View {
        let open = store.isSpeakerTesting
        VStack(alignment: .leading, spacing: Space.m) {
            SettingLine(title: "Speaker test") {
                Button(open ? "Stop" : "Start") { open ? store.stopFaderTest() : store.startFaderTest() }
                    .buttonStyle(SecondaryButtonStyle(accent: true))
                    .disabled(!open && !store.canTestSpeakers)
                    .help(open || store.canTestSpeakers ? "" : "Press Play in the DALI window first.")
            }
            if open { controls.transition(.opacity) }
        }
        .animation(Motion.fade, value: open)
        .onDisappear { store.stopFaderTest() }
        .background(WindowCloseReader { store.stopFaderTest() }.frame(width: 0, height: 0))
    }

    private var controls: some View {
        let fader = store.roomFader ?? RoomFader()
        return VStack(spacing: Space.m) {
            Group {
                Grid(horizontalSpacing: Space.s, verticalSpacing: Space.s) {
                    GridRow { only(.frontLeft); only(.frontRight) }
                    GridRow { only(.backLeft); only(.backRight) }
                }
                row("Front", "Back", \.frontBack, fader)
                row("Left", "Right", \.leftRight, fader)
            }
            .allowsHitTesting(!store.isCircleTesting).opacity(store.isCircleTesting ? 0.35 : 1)
            .animation(Motion.fade, value: store.isCircleTesting)
            HStack(spacing: Space.s) {
                Button(store.isCircleTesting ? "Going round…" : "Go round") { store.toggleCircleTest() }
                    .buttonStyle(SecondaryButtonStyle(accent: true))
                    .help("Moves the test sound round the room twice")
                Spacer()
                Text("Use my music").font(.body13).foregroundStyle(Color.paper62)
                GlassSwitch(title: "Use my music", isOn: Binding(get: { fader.sound == .music }, set: { set(\.sound, $0 ? .music : .noise) }))
                    .disabled(store.isCircleTesting)
            }
        }
    }

    /// Tap a speaker to hear only that one, tap it again for all of them.
    private func only(_ corner: DALIStore.SpeakerCorner) -> some View {
        let on = store.soloCorner == corner
        return Button { on ? store.setFader(RoomFader(sound: store.roomFader?.sound ?? .noise)) : store.playOnly(corner) } label: {
            Text(corner.title).font(.body13).foregroundStyle(on ? Color.paper : Color.paper62)
                .frame(maxWidth: .infinity).frame(height: 30)
                .background(Capsule().fill(on ? Color.accentBlue.opacity(0.55) : Color.white.opacity(0.06)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).animation(Motion.fade, value: on)
        .accessibilityAddTraits(on ? .isSelected : [])
        .help(on ? "Play all speakers" : "Play only this speaker")
    }

    private func set<Value>(_ key: WritableKeyPath<RoomFader, Value>, _ value: Value) {
        guard var next = store.roomFader else { return }
        next[keyPath: key] = value
        store.setFader(next)
    }

    private func row(_ first: String, _ second: String, _ key: WritableKeyPath<RoomFader, Double>, _ fader: RoomFader) -> some View {
        let levels = StereoFader.levels(fader[keyPath: key])
        func end(_ name: String, _ level: Double, _ side: Alignment) -> some View {
            Text(name).font(.body13).foregroundStyle(Color.paper.opacity(0.3 + 0.7 * level))
                .frame(width: 36, alignment: side).accessibilityHidden(true)
        }
        return HStack(spacing: Space.m) {
            end(first, levels.first, .leading)
            DALISlider(value: Binding(get: { (fader[keyPath: key] + 1) * 50 }, set: {
                // A small catch in the middle, so equal is easy to find again.
                set(key, abs($0 - 50) < 2 ? 0 : $0 / 50 - 1)
            }), live: true, onCommit: store.finishVolumeEdit,
                spokenValue: "\(first) \(safeInt((levels.first * 100).rounded())), \(second) \(safeInt((levels.second * 100).rounded()))",
                centered: true)
                .accessibilityLabel("\(first) to \(second)")
            end(second, levels.second, .trailing)
        }
    }
}

/// SwiftUI keeps a closed Settings window alive, so closing it needs its own signal.
private struct WindowCloseReader: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> CloseView { CloseView(onClose: onClose) }
    func updateNSView(_ view: CloseView, context: Context) {}

    final class CloseView: NSView {
        private let onClose: () -> Void
        init(onClose: @escaping () -> Void) { self.onClose = onClose; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewWillMove(toWindow next: NSWindow?) {
            super.viewWillMove(toWindow: next)
            NotificationCenter.default.removeObserver(self)
            guard let next else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(closing), name: NSWindow.willCloseNotification, object: next)
        }
        @objc private func closing() { onClose() }
    }
}

private struct SpeakerCurveEditor: View {
    @Environment(DALIStore.self) private var store
    let speaker: RoomSpeaker
    @State private var expanded = false
    @State private var step = 1
    @State private var rejected = false

    private static let range: ClosedRange<Double> = 25...400
    private var values: [Double] { store.masterCurveValues(for: speaker) }
    private var current: Double { values[step - 1] }
    private var limited: Bool {
        speaker.relVolume * (Double(step) / 16) * (store.volumeLimit / 100) * (current / 100) >= store.volumeLimit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Button { withAnimation(Motion.spring) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text("\(speaker.name) · Mac volume").lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityHint(expanded ? "Hides the curve" : "Shows the curve")

            if expanded {
                SettingLine(title: "Mac volume") {
                    HStack(spacing: Space.s) {
                        Text("Step \(step) of 16").font(.readout).foregroundStyle(Color.paper62)
                        Stepper("Mac volume step", value: $step, in: 1...16).labelsHidden().accessibilityValue("Step \(step) of 16")
                    }
                }
                SettingLine(title: "Speaker level") {
                    let low = current <= Self.range.lowerBound, high = current >= Self.range.upperBound
                    HStack(spacing: Space.s) {
                        Text("\(safeInt(current))%").font(.readout).foregroundStyle(Color.paper62)
                            .contentTransition(.numericText()).animation(Motion.fade, value: current)
                        HStack(spacing: 0) {
                            Button("\u{2212}") { adjust(-5) }
                                .buttonStyle(.plain).font(.captionMedium).foregroundStyle(low ? Color.paper38 : Color.paper)
                                .disabled(low).accessibilityLabel("Lower \(speaker.name) level at step \(step)")
                                .frame(width: 24, height: 18).contentShape(Rectangle())
                            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 0.5, height: 10)
                            Button("+") { adjust(5) }
                                .buttonStyle(.plain).font(.captionMedium).foregroundStyle(high ? Color.paper38 : Color.paper)
                                .disabled(high).accessibilityLabel("Raise \(speaker.name) level at step \(step)")
                                .frame(width: 24, height: 18).contentShape(Rectangle())
                        }
                        .background(Capsule().fill(Color.white.opacity(0.08))).frame(height: 20)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Text(rejected ? "Adjust a nearby step first to keep volume rising evenly."
                                  : limited ? "Volume limit reached at this step." : "Applies to Mac audio. The volume limit still applies.")
                        .font(.caption).foregroundStyle(Color.paper62).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Space.s)
                    if speaker.masterCurve != nil {
                        Button("Reset") { store.resetMasterCurve(for: speaker); rejected = false }
                            .buttonStyle(SecondaryButtonStyle(accent: true))
                            .accessibilityLabel("Reset \(speaker.name) Mac volume curve")
                    }
                }
            }
        }
    }

    private func adjust(_ amount: Double) {
        var next = values
        next[step - 1] = min(Self.range.upperBound, max(Self.range.lowerBound, next[step - 1] + amount))
        rejected = !store.setMasterCurve(next, for: speaker)
    }
}

struct LipSyncTrim: View {
    @Environment(DALIStore.self) private var store
    private var trim: Int { safeInt(store.delayTrimMs.rounded()) }

    private var checkNote: String? {
        switch store.syncCheck {
        case .idle: return nil
        case .listening: return "Listening to the room…"
        case let .done(pictureMs, trimMs, clamped):
            let s = "\(trimMs > 0 ? "+" : "")\(trimMs) ms"
            return clamped ? "Measured \(pictureMs) ms, more than Lip sync can reach. Set to \(s)."
                           : "Measured \(pictureMs) ms. Lip sync set to \(s)."
        case let .failed(message): return message
        }
    }

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                Text("Lip sync").font(.body13).foregroundStyle(Color.paper)
                Text(trim == 0 ? store.roomDelayLabel : "\(trim > 0 ? "+" : "")\(trim) ms · \(store.roomDelayLabel)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Color.paper62)
                    .contentTransition(.numericText()).animation(Motion.fade, value: trim)
                Spacer()
                Button(store.syncCheck == .listening ? "Checking…" : "Check") { store.checkSync() }
                    .buttonStyle(SecondaryButtonStyle(accent: true)).font(.caption).disabled(!store.canCheckSync)
                    .help("Plays four short chirps and times them with the Mac's microphone, then sets Lip sync. The room is quiet for about five seconds.")
                if trim != 0 {
                    Button("Reset") { store.delayTrimMs = 0 }.buttonStyle(SecondaryButtonStyle(accent: true)).font(.caption).disabled(store.syncCheck == .listening)
                }
            }
            DALISlider(value: Binding(get: { (store.delayTrimMs + 400) / 800 * 100 },
                                      set: { store.delayTrimMs = ($0 / 100 * 800 - 400).rounded() }),
                       spokenValue: "\(trim) milliseconds", centered: true)
                .disabled(store.syncCheck == .listening)
                .accessibilityLabel("Lip sync trim")
                .help("Drag while a face is talking until the mouth matches the sound. Left shows the picture sooner.")
            if let checkNote {
                Text(checkNote).font(.caption).foregroundStyle(Color.paper62)
                    .fixedSize(horizontal: false, vertical: true).transition(.opacity)
            }
        }
        .animation(Motion.fade, value: store.syncCheck)
    }
}

private struct NoScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) { content.scrollEdgeEffectHidden(true, for: .all) } else { content }
    }
}
