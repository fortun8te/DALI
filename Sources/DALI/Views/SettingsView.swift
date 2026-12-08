// DALI — Settings window: sidebar and grouped preference panes.

import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @State private var section: Section = Self.initialSection

    private static var initialSection: Section {
        guard DALIStore.isPreview,
              let tab = ProcessInfo.processInfo.environment["DALI_PREVIEW_TAB"],
              let s = Section.allCases.first(where: { $0.rawValue.lowercased() == tab }) else { return .general }
        return s
    }

    enum Section: String, CaseIterable {
        case general = "General", room = "Room", engine = "Sound"
        var icon: String {
            switch self {
            case .general: "gearshape"
            case .room: "hifispeaker.2"
            case .engine: "waveform"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Section.allCases, id: \.self) { s in
                    SidebarItem(title: s.rawValue, icon: s.icon, selected: section == s) { section = s }
                }
                Spacer()
            }
            .padding(Space.s).frame(width: 148)

            Rectangle().fill(Color.white.opacity(0.08)).frame(width: 0.5).ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    Text(section.rawValue).font(.emphasis).foregroundStyle(Color.paper).padding(.leading, Space.m)
                    switch section {
                    case .general: GeneralSettings()
                    case .room: RoomSettings()
                    case .engine: EngineSettings()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, Space.l).padding(.bottom, Space.l)
            }
            .scrollIndicators(.automatic)
            .modifier(NoScrollEdgeEffect())
        }
        .frame(width: 520, height: 400)
        .background(Color.ink.ignoresSafeArea())
        .background(WindowConfigurator())
        .preferredColorScheme(.dark)
    }
}

private struct SidebarItem: View {
    let title: String, icon: String, selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let label = HStack(spacing: Space.s) {
            Image(systemName: icon).font(.system(size: 12)).frame(width: 16)
            Text(title).font(.body13)
            Spacer(minLength: 0)
        }
        .foregroundStyle(selected ? Color.paper : Color.paper62)
        .padding(.horizontal, Space.s).frame(height: 28)
        .background(Capsule().fill(Color.white.opacity(hovering && !selected ? 0.05 : 0)))
        .contentShape(Capsule())

        Button(action: action) {
            if selected { label.glassPill() } else { label }
        }
        .buttonStyle(.plain).onHover { hovering = $0 }.animation(Motion.fade, value: hovering)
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
                    Text(detail).font(.caption).foregroundStyle(Color.paper38).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Space.s)
            trailing()
        }
    }
}

struct GeneralSettings: View {
    @AppStorage("dali.launchAtLogin") private var launchAtLogin = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            SettingsGroup {
                SettingLine(title: "Launch at login") {
                    Toggle("Launch at login", isOn: $launchAtLogin)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(.accentBlue)
                        .onChange(of: launchAtLogin) { _, on in
                            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                            catch { launchAtLogin = !on }
                        }
                }
            }
            SettingsGroup {
                SettingLine(title: "Setup guide") {
                    Button("Open") { openWindow(id: "setup") }.buttonStyle(SecondaryButtonStyle(accent: true))
                }
            }
        }
    }
}

struct RoomSettings: View {
    @Environment(DALIStore.self) private var store
    @AppStorage("dali.showFineTuning") private var showFineTuning = false

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: Space.xl) {
            SettingsGroup(title: "Speakers", footer: "Front and Back set the room picture.") {
                if store.speakers.isEmpty {
                    Text("No speakers found yet. Check their power and Wi-Fi.").font(.body13).foregroundStyle(Color.paper62)
                }
                ForEach(store.speakers) { SpeakerControlRow(speaker: $0) }
                HStack {
                    if let message = store.discoveryMessage { Text(message).font(.caption).foregroundStyle(Color.paper62) }
                    Spacer()
                    Button("Look again") { Task { await store.refreshSpeakers() } }
                        .buttonStyle(SecondaryButtonStyle(accent: true)).disabled(store.isDiscovering)
                }
            }

            SettingsGroup(title: "Room plan") {
                SettingLine(title: "Front") { placementPicker(.front, excluding: store.backName) }
                SettingLine(title: "Back") { placementPicker(.back, excluding: store.frontName) }
                SettingLine(title: "Test each corner", detail: store.speakerTestCorner?.title) {
                    Button(store.isSpeakerTesting ? "Stop" : "Play") { store.toggleSpeakerTest() }
                        .buttonStyle(SecondaryButtonStyle(accent: true))
                        .disabled(!store.canTestSpeakers && !store.isSpeakerTesting)
                        .help(store.canTestSpeakers ? "Play a sound from each corner in turn." : "Press Play in the DALI window first.")
                }
                SettingLine(title: "Send a sound around the room") {
                    Button(store.circleStartedAt != nil ? "Stop" : "Play") { store.toggleCircleTest() }
                        .buttonStyle(SecondaryButtonStyle(accent: true))
                        .disabled(!store.canTestSpeakers && !store.isSpeakerTesting)
                }
            }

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
                        SliderRow(value: $store.volumeLimit, readout: "\(safeInt(store.volumeLimit))%", labelWidth: 96) {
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
                                              readout: "\(safeInt((sp.gain * 100).rounded()))%", labelWidth: 96) {
                                        Text(sp.name).font(.body13).foregroundStyle(Color.paper)
                                            .lineLimit(1).help("\(sp.name) loudness adjustment")
                                    }
                                    .accessibilityLabel("\(sp.name) loudness")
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
                Spacer()
                Button(store.syncCheck == .listening ? "Checking…" : "Check") { store.checkSync() }
                    .buttonStyle(SecondaryButtonStyle()).font(.caption).disabled(!store.canCheckSync)
                    .help("Plays four short chirps and times them with the Mac's microphone, then sets Lip sync. The room is quiet for about five seconds.")
                if trim != 0 {
                    Button("Reset") { store.delayTrimMs = 0 }.buttonStyle(SecondaryButtonStyle(accent: true)).font(.caption)
                }
                Text(trim == 0 ? store.roomDelayLabel : "\(trim > 0 ? "+" : "")\(trim) ms · \(store.roomDelayLabel)")
                    .font(.readout).foregroundStyle(Color.paper62)
                    .contentTransition(.numericText()).animation(Motion.fade, value: trim)
            }
            DALISlider(value: Binding(get: { (store.delayTrimMs + 400) / 800 * 100 },
                                      set: { store.delayTrimMs = ($0 / 100 * 800 - 400).rounded() }))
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

struct EngineSettings: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            SettingsGroup(title: "Video sync") {
                SettingLine(title: "Automatic video sync") {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentBlue)
                }
                LipSyncTrim()
            }
            SettingsGroup(footer: "DALI \(Self.appVersion) (\(Self.appBuild)) · OwnTone 29.2") {
                SettingLine(title: "Sound engine", detail: "Restart it if speakers stop responding.") {
                    HStack(spacing: Space.l) {
                        Button("Open log") {
                            let log = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                                .appendingPathComponent("DALI/engine/var/owntone.log")
                            NSWorkspace.shared.open(log)
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        Button("Restart") { store.restartEngine() }
                            .buttonStyle(SecondaryButtonStyle(accent: true))
                            .help("Restart the sound engine")
                    }
                }
            }
        }
    }

    static var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }
    static var appBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" }
}

private struct NoScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) { content.scrollEdgeEffectHidden(true, for: .all) } else { content }
    }
}
