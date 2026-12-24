import Foundation
import AppKit
import ImageIO
import Observation

struct NowItem: Equatable, Identifiable {
    enum Kind: Equatable { case video, music }
    var id: String { app + "|" + title }
    var title: String
    var source: String
    var app: String
    var kind: Kind
    var live: Bool
    var held: Bool
    var artURL: URL? = nil
}

@MainActor
@Observable
final class NowPlayingMonitor {
    static let shared = NowPlayingMonitor()

    private nonisolated static let maxArtBytes = 4 * 1024 * 1024
    private static let browserTTL: TimeInterval = 12
    private static let scriptable = [
        (bundleID: "com.spotify.client", app: "Spotify", source: "Spotify"),
        (bundleID: "com.apple.Music", app: "Music", source: "Music"),
    ]

    private(set) var browser: [NowItem] = []
    private(set) var apps: [NowItem] = []
    private(set) var art: [URL: NSImage] = [:]
    var defersBackgroundWork = false

    @ObservationIgnored private var browserAt: Date = .distantPast
    @ObservationIgnored private var artInFlight: [URL: Task<Void, Never>] = [:]
    @ObservationIgnored private var artOrder: [URL] = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var playerRevision = 0
    /// The poll's current wait. Spotify and Music announce every track and
    /// play/pause change; the announcement cuts the wait short, so the row
    /// updates at once without asking the players every couple of seconds.
    @ObservationIgnored private var napTask: Task<Void, Never>?
    @ObservationIgnored private var playerTokens: [NSObjectProtocol] = []
    private static let playerChanged = ["com.spotify.client.PlaybackStateChanged", "com.apple.Music.playerInfo"]
    private let queryPlayers: (@MainActor () async -> [NowItem])?

    private let fetchArtwork: @Sendable (URL) async -> CGImage?

    init(queryPlayers: (@MainActor () async -> [NowItem])? = nil,
         fetchArtwork: @escaping @Sendable (URL) async -> CGImage? = NowPlayingMonitor.thumbnail) {
        self.queryPlayers = queryPlayers
        self.fetchArtwork = fetchArtwork
    }

    func playerDidChange() {
        playerRevision &+= 1
        napTask?.cancel()
    }

    var items: [NowItem] {
        let fresh = Date().timeIntervalSince(browserAt) < Self.browserTTL ? browser : []
        return (fresh + apps).enumerated().sorted { a, b in
            a.element.held != b.element.held ? a.element.held : a.offset < b.offset
        }.map(\.element)
    }

    var anyHeld: Bool {
        Date().timeIntervalSince(browserAt) < Self.browserTTL && browser.contains { $0.held }
    }

    func artwork(_ url: URL?) -> NSImage? { url.flatMap { art[$0] } }

    /// The window and menu can ask for the same cover. One request serves
    /// both, and revisiting a cached cover keeps it near the front of the cache.
    func requestArtwork(_ url: URL?) {
        guard let url, !defersBackgroundWork else { return }
        if art[url] != nil {
            artOrder.removeAll { $0 == url }
            artOrder.append(url)
            return
        }
        guard artInFlight[url] == nil else { return }
        artInFlight[url] = Task { [weak self, fetchArtwork] in
            defer { if !Task.isCancelled { self?.artInFlight[url] = nil } }
            for attempt in 0...2 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(attempt == 1 ? 450 : 1600)) }
                guard !Task.isCancelled, self?.defersBackgroundWork == false else { return }
                guard let thumbnail = await fetchArtwork(url) else { continue }
                guard !Task.isCancelled, let self else { return }
                if self.artOrder.count >= 12 { self.art[self.artOrder.removeFirst()] = nil }
                self.artOrder.append(url)
                self.art[url] = NSImage(cgImage: thumbnail, size: .zero)
                return
            }
        }
    }

    private func cancelObsoleteArtwork() {
        guard !artInFlight.isEmpty else { return }
        let current = Set((browser + apps).compactMap(\.artURL))
        for url in artInFlight.keys where !current.contains(url) {
            artInFlight.removeValue(forKey: url)?.cancel()
        }
    }

    /// Decode at icon size off the main actor. ImageIO can downsample without
    /// first allocating a full-size bitmap for a high-resolution album cover.
    nonisolated static func thumbnail(_ url: URL) async -> CGImage? {
        let file: URL
        if url.isFileURL {
            file = url
        } else {
            guard url.scheme == "https" else { return nil }
            var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 5)
            req.httpShouldHandleCookies = false
            guard let (download, response) = try? await URLSession.shared.download(for: req) else { return nil }
            file = download
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url?.scheme == "https" else {
                try? FileManager.default.removeItem(at: download)
                return nil
            }
        }
        defer { if !url.isFileURL { try? FileManager.default.removeItem(at: file) } }
        guard !Task.isCancelled,
              let bytes = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes > 0, bytes <= maxArtBytes,
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 96
        ] as CFDictionary)
    }

    func browserReport(json payload: String) {
        guard let data = payload.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        var seen = Set<String>()
        var out: [NowItem] = []
        for o in arr {
            guard let raw = o["t"] as? String else { continue }
            let title = String(Self.cleanTitle(String(raw.prefix(300))).prefix(200))
            guard !title.isEmpty, seen.insert(title).inserted else { continue }
            let host = String((o["h"] as? String ?? "").prefix(200)).lowercased()
            let art = (o["a"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
            out.append(NowItem(title: title, source: Self.sourceName(host: host), app: "Chrome",
                               kind: .video, live: (o["l"] as? Int ?? 0) != 0,
                               held: (o["k"] as? Int ?? 0) != 0, artURL: art))
        }
        let next = Array(out.prefix(3))
        browserAt = Date()
        if next != browser { browser = next; cancelObsoleteArtwork() }
        armExpiry()
    }

    private func armExpiry() {
        // Heartbeats extend the deadline without allocating a new timer per report.
        guard expiryTask == nil, !browser.isEmpty else { return }
        expiryTask = Task { [weak self] in
            defer { self?.expiryTask = nil }
            while let at = self?.browserAt, !Task.isCancelled {
                let left = Self.browserTTL - Date().timeIntervalSince(at)
                if left <= 0 {
                    self?.browser = []
                    self?.cancelObsoleteArtwork()
                    return
                }
                try? await Task.sleep(for: .seconds(min(left, Self.browserTTL)))
            }
        }
    }

    private static func cleanTitle(_ t: String) -> String {
        var s = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: #"^\(\d+\)\s*"#, options: .regularExpression) { s.removeSubrange(r) }
        for suffix in [" - YouTube", " - Twitch", " – YouTube", " | Twitch", " - Netflix", " - Vimeo"] {
            if s.hasSuffix(suffix) { s = String(s.dropLast(suffix.count)) }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sourceName(host: String) -> String {
        if host.contains("youtube") || host.contains("youtu.be") { return "YouTube" }
        if host == "tiktok.com" || host.hasSuffix(".tiktok.com") { return "TikTok" }
        if host == "instagram.com" || host.hasSuffix(".instagram.com") { return "Instagram" }
        if host.contains("twitch") { return "Twitch" }
        if host.contains("netflix") { return "Netflix" }
        if host.contains("vimeo") { return "Vimeo" }
        if host.contains("kick.com") { return "Kick" }
        let h = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return h.isEmpty ? "Chrome" : h
    }

    func setActive(_ on: Bool) {
        if on {
            guard pollTask == nil else { return }
            for name in Self.playerChanged where queryPlayers == nil {
                playerTokens.append(DistributedNotificationCenter.default().addObserver(
                    forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.playerDidChange() }
                    })
            }
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if self.defersBackgroundWork {
                        try? await Task.sleep(for: .seconds(1))
                        continue
                    }
                    let revision = self.playerRevision
                    let found = if let query = self.queryPlayers { await query() } else { await Self.askApps() }
                    guard !Task.isCancelled else { return }
                    // Notifications during an in-flight lookup cannot cancel
                    // a nap that hasn't started. Coalesce them into one reread.
                    guard revision == self.playerRevision else { continue }
                    if found != self.apps {
                        self.apps = found
                        self.cancelObsoleteArtwork()
                    }
                    let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(8)) }
                    self.napTask = nap
                    await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
                    if !Task.isCancelled { self.napTask = nil }
                }
            }
        } else {
            if defersBackgroundWork { defersBackgroundWork = false }
            pollTask?.cancel(); pollTask = nil
            napTask?.cancel(); napTask = nil
            playerTokens.forEach(DistributedNotificationCenter.default().removeObserver)
            playerTokens = []
            if !apps.isEmpty { apps = [] }
            cancelObsoleteArtwork()
            if queryPlayers == nil { Self.clearCoverFiles() }
        }
    }

    private static func askApps() async -> [NowItem] {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let targets = scriptable.filter { running.contains($0.bundleID) }
        guard !targets.isEmpty else { return [] }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                var out: [NowItem] = []
                for t in targets {
                    let src = t.app == "Spotify" ? """
                    tell application id "\(t.bundleID)"
                        if player state is playing then return (name of current track) & linefeed & (artist of current track) & linefeed & (artwork url of current track)
                    end tell
                    return ""
                    """ : """
                    tell application id "\(t.bundleID)"
                        if player state is playing then
                            set tr to current track
                            set p to ""
                            try
                                set p to (POSIX path of (path to temporary items)) & "dali-cover-" & (database ID of tr) & ".img"
                                set present to true
                                try
                                    (POSIX file p) as alias
                                on error
                                    set present to false
                                end try
                                if not present then
                                    set d to raw data of artwork 1 of tr
                                    set f to open for access POSIX file p with write permission
                                    set eof f to 0
                                    write d to f
                                    close access f
                                end if
                            on error
                                set p to ""
                            end try
                            return (name of tr) & linefeed & (artist of tr) & linefeed & p
                        end if
                    end tell
                    return ""
                    """
                    guard let result = runOSAScript(src, timeout: 2.5), !result.isEmpty else { continue }
                    let parts = result.components(separatedBy: "\n")
                    let title = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
                    let artist = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
                    let artRaw = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespaces) : ""
                    let art: URL? = artRaw.isEmpty ? nil : (artRaw.hasPrefix("/") ? URL(fileURLWithPath: artRaw) : URL(string: artRaw))
                    guard !title.isEmpty else { continue }
                    out.append(NowItem(title: artist.isEmpty ? title : "\(title) · \(artist)",
                                       source: t.source, app: t.app, kind: .music, live: false, held: false, artURL: art))
                }
                cont.resume(returning: out)
            }
        }
    }

    private static func clearCoverFiles() {
        DispatchQueue.global(qos: .utility).async {
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("TemporaryItems")
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
            for name in names where name.hasPrefix("dali-cover-") && name.hasSuffix(".img") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    nonisolated private static func runOSAScript(_ source: String, timeout: TimeInterval) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", source]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let pid = task.processIdentifier
        let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
        let hardKill = DispatchWorkItem { if task.isRunning { kill(pid, SIGKILL) } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout + 1, execute: hardKill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        watchdog.cancel(); hardKill.cancel()
        try? out.fileHandleForReading.close()
        guard task.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension DALIStore {
    var nowPlaying: NowPlayingMonitor { NowPlayingMonitor.shared }
}
