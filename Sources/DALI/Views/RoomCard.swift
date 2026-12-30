// DALI — room card, bloom, pair/speaker rows, now-playing slot, and error card.

import SwiftUI

struct RoomCard: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointer: CGPoint?
    /// The menu bar panel's card: the same glass, glow and rows without the
    /// room drawing, sized by its rows instead of filling the window.
    var compact = false

    private var showsSurround: Bool { store.back != nil }

    var body: some View {
        VStack(spacing: 0) {
            if store.hasRoomPlan {
                if compact {
                    NowPlayingSlot(collapsesWhenEmpty: true)
                        .padding(.horizontal, Space.m + 2).padding(.top, Space.s)
                } else {
                    RoomCanvas().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay { SpeakerTestOverlay() }
                    NowPlayingSlot().padding(.horizontal, Space.m + 2)
                }
                VStack(spacing: 0) {
                    if compact, store.roomMaster != nil { MasterRow() }
                    if let front = store.front { PairRow(speaker: front, title: "Front") }
                    if let back = store.back { PairRow(speaker: back, title: "Back") }
                    if showsSurround { SurroundRow() }
                }
                .frame(height: compact ? nil : PanelMetrics.rowHeight * CGFloat(showsSurround ? 3 : 2), alignment: .top)
                .padding(.horizontal, Space.m + 2).padding(.bottom, compact ? 18 : 20)
            } else {
                SpeakerList().padding(Space.m)
                    .frame(maxWidth: .infinity, maxHeight: compact ? 240 : .infinity, alignment: .top)
            }
        }
        .background {
            WindowVisibilityReader(isVisible: Binding(
                get: { compact ? store.menuPanelVisible : store.roomCanvasVisible },
                set: { if compact { store.menuPanelVisible = $0 } else { store.roomCanvasVisible = $0 } }))
                .frame(width: 0, height: 0)
            if contrast != .increased, store.hasRoomPlan {
                ZStack {
                    RoomBloom(lit: store.phase == .streaming).equatable()
                    LivingBloom(pointer: $pointer, visible: compact ? store.menuPanelVisible : store.roomCanvasVisible)
                }
            }
        }
        .onContinuousHover { phase in
            guard !reduceMotion, contrast != .increased, store.hasRoomPlan else { return }
            if case .active(let pt) = phase {
                // Coalesce mouse motion without invalidating the slider rows.
                let next = CGPoint(x: (pt.x / 3).rounded() * 3, y: (pt.y / 6).rounded() * 6)
                if pointer != next { pointer = next }
            } else { pointer = nil }
        }
        .onDisappear {
            if compact { store.menuPanelVisible = false } else { store.roomCanvasVisible = false }
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .glass(RoundedRectangle(cornerRadius: Radius.card, style: .continuous), clear: true, tint: Color.black.opacity(0.52))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .fill(RadialGradient(colors: [.white.opacity(0.035), .white.opacity(0.012), .clear],
                                     center: .center, startRadius: 0, endRadius: 190))
                .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(LinearGradient(stops: [
                    .init(color: .white.opacity(0.18), location: 0),
                    .init(color: .white.opacity(0.025), location: 0.3),
                    .init(color: .clear, location: 0.65),
                    .init(color: .white.opacity(0.07), location: 1),
                ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }
}

struct RoomBloom: View, Equatable {
    var lit = false

    private static let rim = Gradient(stops: [
        .init(color: .bloomDeep.opacity(0), location: 0),
        .init(color: .bloomDeep.opacity(0.10), location: 0.30),
        .init(color: .bloomDeep.opacity(0.26), location: 0.55),
        .init(color: .bloomMid.opacity(0.46), location: 0.78),
        .init(color: .bloomPeriwinkle.opacity(0.66), location: 1),
    ])
    private static let swell = Gradient(stops: [
        .init(color: .bloomSwell.opacity(0.42), location: 0),
        .init(color: .bloomSwell.opacity(0.17), location: 0.5),
        .init(color: .bloomSwell.opacity(0), location: 1),
    ])
    private static let core = Gradient(stops: [
        .init(color: .bloomHighlight.opacity(0), location: 0),
        .init(color: .bloomHighlight.opacity(0.30), location: 0.5),
        .init(color: .bloomHighlight.opacity(0), location: 1),
    ])

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height * 0.44
            ZStack(alignment: .bottom) {
                Rectangle().fill(LinearGradient(gradient: Self.rim, startPoint: .top, endPoint: .bottom)).frame(height: h)
                Rectangle().fill(RadialGradient(gradient: Self.swell, center: .bottom, startRadius: 0, endRadius: w * 0.62))
                    .frame(width: w * 1.4, height: w * 0.7)
                Circle().fill(Color.bloomViolet.opacity(0.26)).frame(width: w * 0.8, height: w * 0.8)
                    .blur(radius: w * 0.16).offset(x: -w * 0.36, y: w * 0.30)
                Circle().fill(Color.bloomAzure.opacity(0.30)).frame(width: w * 0.7, height: w * 0.7)
                    .blur(radius: w * 0.15).offset(x: w * 0.40, y: w * 0.30)
                Rectangle().fill(LinearGradient(gradient: Self.core, startPoint: .leading, endPoint: .trailing)).frame(height: 1.5)
                GrainOverlay().frame(height: h)
                    .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .init(x: 0.5, y: 0.7)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .opacity(lit ? 0.9 : 0.58).animation(Motion.fade, value: lit)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct GrainOverlay: View {
    private static let tile: Image = {
        let side = 96
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        for i in 0..<(side * side) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let v = UInt8((seed >> 33) & 0xFF)
            // Premultiplied white: every channel must be bounded by alpha.
            // Non-premultiplied RGB here blew out the blue under the sliders.
            let alpha = v / 32
            bytes[i * 4] = alpha; bytes[i * 4 + 1] = alpha
            bytes[i * 4 + 2] = alpha; bytes[i * 4 + 3] = alpha
        }
        let img = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                          space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                          provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                          shouldInterpolate: false, intent: .defaultIntent)!
        return Image(decorative: img, scale: 2)
    }()

    var body: some View { Self.tile.resizable(resizingMode: .tile).allowsHitTesting(false).blendMode(.plusLighter) }
}

// MARK: - Pair, Balance & Surround Rows

// A live pair can be locked on. Keep its status bright even though
// disconnecting the last speaker requires stopping the room first.
private struct PairButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.62 : 1)
    }
}

struct PairRow: View {
    @Environment(DALIStore.self) private var store
    let speaker: RoomSpeaker
    let title: String

    var body: some View {
        HStack(spacing: Space.m) {
            let blocked = store.toggleBlockReason(for: speaker)
            let adjustable = speaker.enabled && speaker.available
            Button { store.toggle(speaker) } label: {
                HStack(spacing: Space.s) {
                    StatusDot(tone: store.tone(for: speaker), pulsing: speaker.enabled && speaker.health == .connecting)
                    Text(title).font(.body13Medium).foregroundStyle(speaker.enabled ? Color.paper : Color.paper38)
                }
                .frame(width: 64, height: 28, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(PairButtonStyle())
            .disabled(blocked != nil)
            .help(blocked ?? "Turn \(speaker.name) \(speaker.enabled ? "off" : "on")")
            .accessibilityLabel("\(title) speakers")
            .accessibilityValue(!speaker.available ? "Unavailable" : (speaker.enabled ? "On" : "Off"))
            .accessibilityAddTraits(.isToggle)

            DALISlider(value: Binding(get: { speaker.relVolume }, set: { store.setRelVolume($0, for: speaker) }),
                       live: store.isLit(speaker), enabled: adjustable, onCommit: store.finishVolumeEdit)
                .opacity(adjustable ? 1 : 0.48)
                .accessibilityLabel("\(title) volume")

            Group {
                if !speaker.available {
                    Image(systemName: "wifi.slash").font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.amber).accessibilityLabel("Unavailable")
                        .help("\(speaker.name) is unavailable")
                } else {
                    Text("\(safeInt(speaker.relVolume.rounded()))")
                        .font(.readout).foregroundStyle(Color.paper.opacity(adjustable ? 0.82 : 0.45))
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 28, alignment: .trailing)
        }
        .frame(height: PanelMetrics.rowHeight)
        .animation(Motion.fade, value: speaker.enabled)
    }
}

/// The room master, shown in the menu bar panel: Mac volume drives the whole
/// room in mirror mode, through the same plan (curve, limit, per-speaker
/// trim) as the keyboard volume keys.
struct MasterRow: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        HStack(spacing: Space.m) {
            Text("Master").font(.body13Medium).foregroundStyle(Color.paper)
                .padding(.leading, 6 + Space.s)
                .frame(width: 64, alignment: .leading)
            DALISlider(value: Binding(get: { store.desiredSystemVolume * 100 }, set: { store.setSystemVolume($0 / 100) }),
                       live: store.phase == .streaming, enabled: true, onCommit: store.finishVolumeEdit)
                .accessibilityLabel("Master volume")
            Text("\(safeInt((store.desiredSystemVolume * 100).rounded()))")
                .font(.readout).foregroundStyle(Color.paper.opacity(0.82))
                .accessibilityHidden(true)
                .frame(width: 28, alignment: .trailing)
        }
        .frame(height: PanelMetrics.rowHeight)
        .help("Mac volume drives the room")
    }
}

struct BalanceTrimControl: View {
    @Environment(DALIStore.self) private var store
    let speaker: RoomSpeaker
    static let step = 2.0

    static func label(_ trim: Double) -> String {
        let v = Int(trim.rounded())
        return "Loudness match \(v > 0 ? "+" : "")\(v)%"
    }

    var body: some View {
        let low = speaker.balanceTrim <= RoomVolumePolicy.trimRange.lowerBound
        let high = speaker.balanceTrim >= RoomVolumePolicy.trimRange.upperBound
        HStack(spacing: Space.s) {
            Text(Self.label(speaker.balanceTrim)).font(.caption).foregroundStyle(Color.paper62)
                .help("Adjust \(speaker.name) to match the other speaker")
            Spacer(minLength: 0)
            if speaker.balanceTrim != 0 {
                Button("Reset") { store.setBalanceTrim(0, for: speaker) }
                    .buttonStyle(.plain).font(.captionMedium).foregroundStyle(Color.paper)
                    .padding(.horizontal, 8).frame(height: 18)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .accessibilityLabel("Reset \(speaker.name) balance")
            }
            HStack(spacing: 0) {
                Button("\u{2212}") { store.setBalanceTrim(speaker.balanceTrim - Self.step, for: speaker) }
                    .buttonStyle(.plain).font(.captionMedium).foregroundStyle(low ? Color.paper38 : Color.paper)
                    .disabled(low).accessibilityLabel("Lower \(speaker.name) balance")
                    .frame(width: 24, height: 18).contentShape(Rectangle())
                Rectangle().fill(Color.white.opacity(0.12)).frame(width: 0.5, height: 10)
                Button("+") { store.setBalanceTrim(speaker.balanceTrim + Self.step, for: speaker) }
                    .buttonStyle(.plain).font(.captionMedium).foregroundStyle(high ? Color.paper38 : Color.paper)
                    .disabled(high).accessibilityLabel("Raise \(speaker.name) balance")
                    .frame(width: 24, height: 18).contentShape(Rectangle())
            }
            .background(Capsule().fill(Color.white.opacity(0.08)))
        }
        .frame(height: 20)
    }
}

struct SurroundRow: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        @Bindable var store = store
        HStack(spacing: Space.m) {
            Text("Surround").font(.body13Medium).foregroundStyle(Color.paper.opacity(store.surround ? 1 : 0.83))
            Spacer(minLength: 0)
            GlassSwitch(title: "Surround", isOn: $store.surround)
        }
        .padding(.leading, 6 + Space.s).frame(height: PanelMetrics.rowHeight)
        .animation(Motion.fade, value: store.surround)
        .help("Moves the ambience of a song to the back. Bass and front/back balance stay as you set them.")
    }
}

// MARK: - Now Playing

struct NowPlayingSlot: View {
    @Environment(DALIStore.self) private var store
    /// The menu bar panel gives the row no space while nothing plays.
    var collapsesWhenEmpty = false

    var body: some View {
        let items = visibleItems
        let rows = VStack(spacing: 2) {
            ForEach(items) { item in
                NowPlayingRow(item: item).transition(.opacity)
            }
        }
        Group {
            if items.count > 2 {
                ScrollView(.vertical) { rows }.scrollIndicators(.never)
            } else {
                rows
            }
        }
        .animation(Motion.swap, value: items.map(\.id))
        .frame(height: items.count > 1 ? 68 : (items.isEmpty && collapsesWhenEmpty ? 0 : 36))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, items.isEmpty ? 0 : 4)
    }

    private var visibleItems: [NowItem] {
        if DALIStore.isPreview, ProcessInfo.processInfo.environment["DALI_PREVIEW_NOWPLAYING"] == "1" {
            return [NowItem(title: "A Walk · Tycho", source: "Spotify", app: "Spotify", kind: .music, live: false, held: false),
                    NowItem(title: "Live session", source: "YouTube", app: "Chrome", kind: .video, live: true, held: true)]
        }
        return store.audibleNowPlaying
    }
}

struct NowPlayingRow: View {
    @Environment(DALIStore.self) private var store
    let item: NowItem

    var body: some View {
        let split = item.kind == .music ? item.title.range(of: " · ", options: .backwards) : nil
        let title = split.map { String(item.title[..<$0.lowerBound]) } ?? item.title
        let detail = split.map { String(item.title[$0.upperBound...]) } ?? item.source
        let trailing = item.kind == .music ? (split == nil ? "" : item.source) : (item.live ? "Live" : "")

        HStack(spacing: 9) {
            Group {
                if let art = store.nowPlaying.artwork(item.artURL) {
                    Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: item.kind == .video ? "play.rectangle" : "music.note")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.bloomHighlight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.white.opacity(0.05))
                }
            }
            .frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
            .task(id: store.nowPlaying.defersBackgroundWork ? nil : item.artURL) {
                store.nowPlaying.requestArtwork(item.artURL)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.paper).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(Color.paper62).lineLimit(1)
            }
            .contentTransition(.opacity).animation(Motion.swap, value: item.title)
            .frame(maxWidth: .infinity, alignment: .leading)

            if !trailing.isEmpty { Text(trailing).font(.captionMedium).foregroundStyle(Color.paper62).lineLimit(1).fixedSize() }
            if item.held {
                Image(systemName: "link").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.bloomHighlight)
                    .help("The picture is held back to match the room")
            }
        }
        .frame(height: 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.title), \(item.source)")
        .accessibilityValue(item.held ? "Video delay active" : (item.live ? "Live" : ""))
        .help(item.title)
    }
}

// MARK: - Speaker List, Error & Test Overlay

struct SpeakerList: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack {
                Text("Your speakers").font(.emphasis).foregroundStyle(Color.paper)
                Spacer()
                Button { Task { await store.refreshSpeakers() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(IconButtonStyle()).disabled(store.isDiscovering)
                    .help("Look for speakers again").accessibilityLabel("Refresh speakers")
            }
            if store.speakers.isEmpty {
                VStack(spacing: Space.m) {
                    SpeakerIcon(kind: .pair)
                    Text("Turn on your AirPlay speakers and connect them to this Mac’s network.")
                        .font(.caption).foregroundStyle(Color.paper62).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView { VStack(spacing: Space.l) { ForEach(store.speakers) { SpeakerControlRow(speaker: $0) } } }
                    .scrollIndicators(.never)
            }
            if let message = store.discoveryMessage { Text(message).font(.caption).foregroundStyle(Color.paper62) }
        }
    }
}

struct SpeakerControlRow: View {
    @Environment(DALIStore.self) private var store
    let speaker: RoomSpeaker

    private var status: String {
        let detail = connectionStatus
        switch speaker.kind {
        case .front: return "Front · \(detail)"
        case .back: return "Back · \(detail)"
        case .extra: return detail
        }
    }

    private var connectionStatus: String {
        guard speaker.available else { return "Unavailable" }
        guard speaker.enabled else { return "Off" }
        switch speaker.health {
        case .off: return "Selected"
        case .connecting: return "Connecting"
        case .live: return store.effectiveVolume(speaker) == 0 || store.captureMasterGain == 0 ? "Muted" : "Connected"
        case .trouble: return "Needs attention"
        }
    }

    var body: some View {
        VStack(spacing: Space.s) {
            HStack(spacing: Space.m) {
                SpeakerIcon(kind: .compact, active: speaker.enabled && speaker.health == .live)
                VStack(alignment: .leading, spacing: 2) {
                    Text(speaker.name).font(.body13Medium).foregroundStyle(Color.paper).lineLimit(1).help(speaker.name)
                    Text(status).font(.caption).foregroundStyle(speaker.available ? Color.paper62 : Color.amber)
                }
                Spacer(minLength: Space.xs)
                GlassSwitch(title: speaker.name,
                            isOn: Binding(get: { speaker.enabled }, set: {
                                guard $0 != speaker.enabled else { return }
                                store.toggle(speaker)
                            }))
                    .disabled(store.toggleBlockReason(for: speaker) != nil)
                    .help(store.toggleBlockReason(for: speaker) ?? "Use this speaker")
            }
            if speaker.enabled {
                SliderRow(value: Binding(get: { speaker.relVolume }, set: { store.setRelVolume($0, for: speaker) }),
                          live: store.isLit(speaker), enabled: speaker.available,
                          readout: "\(safeInt(speaker.relVolume.rounded()))", labelWidth: 48, title: "\(speaker.name) volume", onCommit: store.finishVolumeEdit) {
                    Text("Volume").font(.caption).foregroundStyle(Color.paper62)
                }
            }
        }
    }
}

/// One other room on one line of fixed height, so switching never moves the others.
struct ExtraRow: View {
    @Environment(DALIStore.self) private var store
    let speaker: RoomSpeaker

    var body: some View {
        let usable = speaker.enabled && speaker.available, blocked = store.toggleBlockReason(for: speaker)
        let refused = store.refusedRooms.contains(speaker.name)
        let status = refused ? "Refused the connection" : !speaker.available ? "Unavailable" : !speaker.enabled ? nil
            : speaker.health == .connecting ? "Connecting" : speaker.health == .trouble ? "Needs attention" : nil
        HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: 1) {
                Text(speaker.shortName).font(.body13Medium).lineLimit(1)
                    .foregroundStyle(Color.paper.opacity(usable ? 1 : speaker.available ? 0.78 : 0.42)).help(speaker.name)
                if let status { Text(status).font(.caption).foregroundStyle(refused || (speaker.health == .trouble && speaker.enabled) ? Color.amber : .paper62).lineLimit(1)
                    .help(refused ? "It may only allow people in its Home. The owner can change that: Home app, Home Settings, Speakers & TV, Anyone on the Same Network." : "") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if usable {
                DALISlider(value: Binding(get: { speaker.relVolume }, set: { store.setRelVolume($0, for: speaker) }),
                           live: store.isLit(speaker), enabled: true, onCommit: store.finishVolumeEdit)
                    .frame(width: 96).accessibilityLabel("\(speaker.name) volume").transition(.opacity)
            }
            GlassSwitch(title: speaker.name, isOn: Binding(get: { speaker.enabled }, set: { if $0 != speaker.enabled { store.toggle(speaker) } }))
                .disabled(blocked != nil).help(blocked ?? "Play in \(speaker.shortName) too")
        }
        .frame(height: 38)
        .animation(Motion.fade, value: usable)
    }
}

struct ErrorCard: View {
    @Environment(DALIStore.self) private var store
    let message: String

    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 20)).foregroundStyle(Color.amber)
            Text(message).font(.body13).foregroundStyle(Color.paper62)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.horizontal, Space.l)
            VStack(spacing: Space.m) {
                if message.localizedCaseInsensitiveContains("permission") {
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
                    }
                    .buttonStyle(SecondaryButtonStyle(accent: true))
                }
                HStack(spacing: Space.l) {
                    Button("Restart engine") { store.restartEngine() }.buttonStyle(SecondaryButtonStyle())
                }
            }
            .lineLimit(1).fixedSize()
            .padding(.top, Space.xs)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glass(RoundedRectangle(cornerRadius: Radius.card, style: .continuous), clear: true, tint: Color.black.opacity(0.52))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Color.hairline, lineWidth: 0.5).allowsHitTesting(false)
        }
    }
}

struct SpeakerTestOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(DALIStore.self) private var store

    private func dot(_ side: Double, _ depth: Double, in size: CGSize) -> some View {
        let me = RoomLayout.listener.scaled(to: size)
        return Circle().fill(Color.bloomHighlight).frame(width: 7, height: 7)
            .shadow(color: Color.bloomPeriwinkle, radius: 9)
            .position(x: me.x + side * size.width * 0.33, y: me.y + depth * size.height * 0.30)
    }

    var body: some View {
        GeometryReader { geo in
            if let started = store.circleHeardAt {
                if !reduceMotion {
                    TimelineView(.animation(paused: !store.roomCanvasVisible)) { tl in
                        let angle = 2 * .pi * max(0, tl.date.timeIntervalSince(started)) / SpeakerTestSignal.circleSeconds
                        dot(sin(angle), -cos(angle), in: geo.size)
                    }
                }
            } else if let fader = store.roomFader, !store.isCircleTesting {
                dot(fader.leftRight, fader.frontBack, in: geo.size)
                    .animation(reduceMotion ? nil : .linear(duration: 0.1), value: fader)
            }
        }
        .allowsHitTesting(false)
    }
}
