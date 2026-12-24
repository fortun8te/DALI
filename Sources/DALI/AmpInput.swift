import CoreAudio
import AudioToolbox
import Foundation
import Network

/// The front amp (BluOS) does not notice sound on its USB-C input by itself, so it has to be told.
struct AmpInput: Sendable {
    let endpoint: NWEndpoint
    struct Status: Equatable, Sendable { var volume: Int?; var muted = false; var service = "", inputID = "" }
    static let headroomDB: Float32 = 14, headroomSteps = 20   // measured on this amp: 0.7 dB per volume step

    /// The BluOS player on this network that has a USB input. `only` narrows it to one name (tests use it).
    static func find(only: String? = nil, timeout: Double = 3) async -> AmpInput? {
        let browser = NWBrowser(for: .bonjour(type: "_musc._tcp", domain: nil), using: .tcp)
        defer { browser.cancel() }
        browser.start(queue: .global())
        let end = Date().addingTimeInterval(timeout)
        var tried: Set<NWEndpoint> = []
        while Date() < end, !Task.isCancelled {
            for r in browser.browseResults where tried.insert(r.endpoint).inserted {
                if let only, case .service(let name, _, _, _) = r.endpoint, name != only { continue }
                let amp = AmpInput(endpoint: r.endpoint)
                if await amp.usbURL() != nil { return amp }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    func get(_ path: String, timeout: Double = 2) async -> String? {
        let c = NWConnection(to: endpoint, using: .tcp)
        let once = Once()
        return await withCheckedContinuation { k in
            @Sendable func finish(_ s: String?) { if once.first() { c.cancel(); k.resume(returning: s) } }
            @Sendable func read(_ got: Data) {
                c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, done, err in
                    let all = got + (d ?? Data())
                    if done || err != nil || all.count > 1 << 20 {
                        let s = String(decoding: all, as: UTF8.self)
                        finish(s.hasPrefix("HTTP/") && s.contains(" 200 ") ? s : nil)
                    } else { read(all) }
                }
            }
            c.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    c.send(content: Data("GET \(path) HTTP/1.0\r\nHost: amp\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                    read(Data())
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            c.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private final class Once: @unchecked Sendable {
        private let l = NSLock(); private var done = false
        func first() -> Bool { l.withLock { defer { done = true }; return !done } }
    }

    static func tag(_ name: String, in xml: String) -> String? {
        guard let a = xml.range(of: "<\(name)>"), let b = xml.range(of: "</\(name)>", range: a.upperBound..<xml.endIndex) else { return nil }
        return String(xml[a.upperBound..<b.lowerBound])
    }

    /// The input's address exactly as the amp writes it (already escaped) and its id.
    static func usbInput(in xml: String) -> (url: String, id: String)? {
        for item in xml.components(separatedBy: "<item ").dropFirst() where item.contains("inputType=\"usb\"") {
            func attr(_ n: String) -> String? { item.components(separatedBy: " \(n)=\"").dropFirst().first?.components(separatedBy: "\"").first }
            if let u = attr("URL"), !u.isEmpty { return (u, attr("id") ?? "") }
        }
        return nil
    }

    func usbURL() async -> (url: String, id: String)? { await get("/RadioBrowse?service=Capture").flatMap(Self.usbInput) }

    func status() async -> Status? {
        guard let x = await get("/Status") else { return nil }
        return Status(volume: Self.tag("volume", in: x).flatMap(Int.init), muted: Self.tag("mute", in: x) == "1",
                      service: Self.tag("service", in: x) ?? "", inputID: Self.tag("inputId", in: x) ?? "")
    }

    /// Switches to USB and proves it. The room stream needs a moment to let go, so it tries for several seconds.
    func takeUSB(attempts: Int = 8, while wanted: @MainActor @Sendable () -> Bool = { true }) async -> Bool {
        guard let usb = await usbURL() else { return false }
        for i in 0..<attempts {
            if Task.isCancelled { return false }
            guard await wanted() else { return false }
            _ = await get("/Play?url=\(usb.url)")
            try? await Task.sleep(for: .milliseconds(i == 0 ? 400 : 700))
            if let s = await status(), s.service.lowercased() == "capture", s.inputID.isEmpty || s.inputID == usb.id { return true }
        }
        return false
    }

    /// Same loudness as the room had. With headroom the Mac's volume keys can also go up: the Mac's side goes down first,
    /// the amp follows with the same amount, so it can never jump louder.
    func matchLoudness(to before: Int, device: AudioObjectID, setDevice: (AudioObjectID, Float32) -> Bool = { AmpInput.setVolume($0, dB: $1) }) async {
        let base = min(max(before, 10), 60)                                   // a call has to be audible, and never blast
        let room = setDevice(device, -Self.headroomDB)
        let level = room ? base + Self.headroomSteps : base
        _ = await get("/Volume?level=\(level)")
        if await status()?.muted == true { _ = await get("/Volume?mute=0") }
    }

    func restore(volume: Int) async { _ = await get("/Volume?level=\(min(max(volume, 0), 100))") }

    /// True only when the device really took the level.
    static func setVolume(_ dev: AudioObjectID, dB: Float32) -> Bool {
        var ok = false
        for ch in UInt32(0)...2 {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeDecibels, mScope: kAudioObjectPropertyScopeOutput, mElement: ch)
            var can = DarwinBoolean(false), v = dB, got = Float32(0), size = UInt32(4)
            guard AudioObjectHasProperty(dev, &a), AudioObjectIsPropertySettable(dev, &a, &can) == noErr, can.boolValue else { continue }
            guard AudioObjectSetPropertyData(dev, &a, 0, nil, 4, &v) == noErr,
                  AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &got) == noErr, abs(got - dB) < 1.5 else { return false }
            ok = true
            if ch == 0 { break }
        }
        return ok
    }
}
