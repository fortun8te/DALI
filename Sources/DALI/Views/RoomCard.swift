// DALI — room card, bloom, pair/speaker rows, now-playing slot, and error card.

import SwiftUI

struct RoomCard: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var pointer: CGPoint?

    private var showsSurround: Bool { store.back != nil }

    var body: some View {
        VStack(spacing: 0) {
            if store.hasRoomPlan {
                RoomCanvas().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay { SpeakerTestOverlay() }
                NowPlayingSlot().padding(.horizontal, Space.m + 2)
                VStack(spacing: 0) {
                    if let front = store.front { PairRow(speaker: front, title: "Front") }
                    if let back = store.back { PairRow(speaker: back, title: "Back") }
                    if showsSurround { SurroundRow() }
                }
                .frame(height: PanelMetrics.rowHeight * (showsSurround ? 3 : 2), alignment: .top)
                .padding(.horizontal, Space.m + 2).padding(.bottom, Space.s)
            } else {
                SpeakerList().padding(Space.m).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .background {
            WindowVisibilityReader(isVisible: Binding(get: { store.roomCanvasVisible }, set: { store.roomCanvasVisible = $0 }))
                .frame(width: 0, height: 0)
            if !reduceTransparency && contrast != .increased {
                ZStack {
                    RoomBloom(lit: store.phase == .streaming).equatable()
                    LivingBloom(pointer: pointer)
                }
            }
        }
        .onContinuousHover { phase in
            if case .active(let pt) = phase { pointer = pt } else { pointer = nil }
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
            .opacity(lit ? 1 : 0.88).animation(Motion.fade, value: lit)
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
            bytes[i * 4] = v; bytes[i * 4 + 1] = v; bytes[i * 4 + 2] = v; bytes[i * 4 + 3] = UInt8(v / 22)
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

struct PairRow: View {
    @Environment(DALIStore.self) private var store
    let speaker: RoomSpeaker
    let title: String

    var body: some View {
        HStack(spacing: Space.m) {
            Button { store.toggle(speaker) } label: {
                HStack(spacing: Space.s) {
                    StatusDot(tone: store.tone(for: speaker), pulsing: speaker.enabled && speaker.health == .connecting)
                    Text(title).font(.body13Medium).foregroundStyle(speaker.enabled ? Color.paper : Color.paper38)
                }
                .frame(width: 64, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(speaker.available ? "Turn \(speaker.name) \(speaker.enabled ? "off" : "on")" : "\(speaker.name) is unavailable")
            .accessibilityLabel("\(title) speakers").accessibilityValue(speaker.enabled ? "On" : "Off")

            DALISlider(value: Binding(get: { speaker.relVolume }, set: { store.setRelVolume($0, for: speaker) }),
                       live: store.isLit(speaker), enabled: speaker.enabled)
                .accessibilityLabel("\(title) volume")

            Text("\(safeInt(speaker.relVolume))")
                .font(.readout).foregroundStyle(speaker.enabled ? Color.paper62 : Color.paper38)
                .contentTransition(.numericText(value: speaker.relVolume))
                .animation(Motion.fade, value: safeInt(speaker.relVolume))
                .frame(width: 28, alignment: .trailing)
        }
        .frame(height: PanelMetrics.rowHeight)
        .animation(Motion.fade, value: speaker.enabled)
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
            Text("Surround").font(.body13Medium).foregroundStyle(store.surround ? Color.paper : Color.paper62)
            Spacer(minLength: 0)
            GlassSwitch(title: "Surround", isOn: $store.surround)
        }
        .padding(.leading, 6 + Space.s).frame(height: PanelMetrics.rowHeight)
        .animation(Motion.fade, value: store.surround)
        .help("Give the back speakers their own mix.")
    }
}

// MARK: - Now Playing

struct NowPlayingSlot: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        let items = visibleItems
        ScrollView(.vertical) {
            VStack(spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    NowPlayingRow(item: item).transition(.opacity.combined(with: .offset(y: 4)))
                }
            }
            .animation(Motion.swap, value: items.map(\.title))
        }
        .scrollDisabled(items.count <= 2)
        .frame(height: items.count > 1 ? 68 : 36)
        .frame(maxWidth: .infinity, alignment: .leading)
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

        HStack(spacing: 7) {
            Group {
                if let art = store.nowPlaying.artwork(item.artURL) {
                    Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: item.kind == .video ? "play.rectangle" : "music.note")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.paper62)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.white.opacity(0.05))
                }
            }
            .frame(width: 24, height: 24).clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.captionMedium).foregroundStyle(Color.paper).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(Color.paper62).lineLimit(1)
            }
            .contentTransition(.opacity).animation(Motion.swap, value: item.title)
            .frame(maxWidth: .infinity, alignment: .leading)

            if !trailing.isEmpty { Text(trailing).font(.caption).foregroundStyle(Color.paper38).lineLimit(1) }
            if item.held {
                Image(systemName: "equal").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.accentBlue.opacity(0.75))
                    .help("The picture is held back to match the room")
            }
        }
        .frame(height: 32).help(item.title)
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
                    Text("Turn on your AirPlay speakers and join them to this Mac's network.")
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

    private var mustKeepPlaying: Bool {
        store.phase.isOn && speaker.enabled && speaker.available && store.speakers.filter { $0.enabled && $0.available }.count <= 1
    }

    private var status: String {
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
                    Text(status).font(.caption).foregroundStyle(speaker.available ? Color.paper38 : Color.amber)
                }
                Spacer(minLength: Space.xs)
                GlassSwitch(title: speaker.name,
                            isOn: Binding(get: { speaker.enabled }, set: { if $0 != speaker.enabled { store.toggle(speaker) } }))
                    .disabled(store.phase == .starting || mustKeepPlaying || (!speaker.available && !speaker.enabled))
                    .help(mustKeepPlaying ? "Stop the room to switch off the last speaker" : "Use this speaker")
            }
            if speaker.enabled {
                SliderRow(value: Binding(get: { speaker.relVolume }, set: { store.setRelVolume($0, for: speaker) }),
                          live: store.isLit(speaker), enabled: speaker.available,
                          readout: "\(safeInt(speaker.relVolume))", labelWidth: 48) {
                    Text("Volume").font(.caption).foregroundStyle(Color.paper38)
                }
                .accessibilityLabel("\(speaker.name) volume")
            }
        }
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
                    Button("Try again") { store.retryAfterError() }.buttonStyle(SecondaryButtonStyle(accent: true))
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
    @Environment(DALIStore.self) private var store

    var body: some View {
        GeometryReader { geo in
            if let started = store.circleStartedAt {
                TimelineView(.animation(minimumInterval: 1.0 / 60)) { tl in
                    let elapsed = tl.date.timeIntervalSince(started)
                    if elapsed >= 0 {
                        let angle = 2 * .pi * elapsed / SpeakerTestSignal.circleSeconds
                        let me = RoomLayout.listener.scaled(to: geo.size)
                        Circle().fill(Color.bloomHighlight).frame(width: 7, height: 7)
                            .shadow(color: Color.bloomPeriwinkle, radius: 9)
                            .position(x: me.x + sin(angle) * geo.size.width * 0.33,
                                      y: me.y - cos(angle) * geo.size.height * 0.30)
                    }
                }
            } else if store.isSpeakerTesting {
                Text(store.speakerTestCorner?.title ?? "Listen").font(.body13Medium)
                    .foregroundStyle(store.speakerTestCorner == nil ? Color.paper38 : Color.paper)
                    .contentTransition(.opacity)
                    .position(x: RoomLayout.listener.x * geo.size.width, y: RoomLayout.listener.y * geo.size.height + 34)
            }
        }
        .animation(Motion.fade, value: store.speakerTestCorner).allowsHitTesting(false)
    }
}
