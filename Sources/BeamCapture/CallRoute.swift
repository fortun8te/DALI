import CoreAudio
import Foundation

/// The room plays about 0.9 s late, which is fine for music and useless for talking. While a call runs
/// the Mac therefore plays straight to a direct output, and goes back to the room afterwards.
public struct CallRoute: Sendable, Equatable {
    /// `wired`: the front speakers over USB-C. `personal`: headphones, AirPods or any other output he picked himself.
    public enum Output: Sendable, Equatable { case room, wired, personal }
    public enum Action: Sendable, Equatable { case enterWired, leaveWired, pauseRoom, startRoom }

    public private(set) var current = Output.room
    public private(set) var resumeRoom = false
    /// Set when the direct output failed or he pressed play: this call stays in the room.
    public private(set) var declined = false
    public init() {}

    public mutating func step(inCall: Bool, roomOn: Bool, wiredActive: Bool, choice: Output) -> [Action] {
        guard inCall else { defer { declined = false }; return leave(roomOn: roomOn, wiredActive: wiredActive) }
        switch current {
        case .room:
            guard !declined, choice != .room, !(choice == .wired && wiredActive) else { return [] }
            resumeRoom = roomOn; current = choice
            if choice == .wired { return [.enterWired] }
            return roomOn ? [.pauseRoom] : []
        case .wired, .personal:
            if roomOn {                                                     // he pressed play during the call
                declined = true; resumeRoom = false
                return leave(roomOn: true, wiredActive: wiredActive)
            }
            if current == .wired, !wiredActive {                            // cable out, or he picked another output
                if choice == .personal { current = .personal; return [] }
                declined = true
                return leave(roomOn: false, wiredActive: false)
            }
            if current == .personal, choice != .personal {                  // AirPods back in the case
                if choice == .wired { current = .wired; return [.enterWired] }
                return leave(roomOn: false, wiredActive: wiredActive)
            }
            return []
        }
    }

    /// The front speakers did not take the wire, so this call would be silent there.
    public mutating func wiredFailed(roomOn: Bool, wiredActive: Bool) -> [Action] {
        guard current == .wired else { return [] }
        declined = true
        return leave(roomOn: roomOn, wiredActive: wiredActive)
    }

    private mutating func leave(roomOn: Bool, wiredActive: Bool) -> [Action] {
        guard current != .room else { return [] }
        var out: [Action] = []
        if current == .wired, wiredActive { out.append(.leaveWired) }
        if resumeRoom, !roomOn { out.append(.startRoom) }
        current = .room; resumeRoom = false
        return out
    }
}

/// Decides that a call has started or ended, without reacting to a short blip or a muted microphone.
public struct CallPresence: Sendable {
    public static let knownAppAfter = 0.9, otherAppAfter = 2.9, releaseAfter = 15.0, mutedAtMost = 1800.0
    public private(set) var app: String?
    private var candidate: (app: String, since: Double)?
    private var lastSeen = -Double.infinity, lastMic = -Double.infinity
    public init() {}
    public var inCall: Bool { app != nil }

    public mutating func update(live: String?, appStillPlays: (String) -> Bool = { _ in false }, now: Double) {
        if let live {
            lastSeen = now; lastMic = now
            if app != nil { app = live; return }
            if candidate?.app != live { candidate = (live, now) }
            let wait = CallAudio.isCallApp(bundleID: live) ? Self.knownAppAfter : Self.otherAppAfter
            if let c = candidate, now - c.since >= wait { app = live; candidate = nil }
        } else {
            candidate = nil
            guard let a = app else { return }
            if CallAudio.isCallApp(bundleID: a), appStillPlays(a), now - lastMic < Self.mutedAtMost { lastSeen = now }   // muted, still in the call
            if now - lastSeen >= Self.releaseAfter { app = nil }
        }
    }
}

extension CallAudio {
    /// An app and its helpers are one: one helper may hold the microphone while another plays.
    public static func appID(_ bundleID: String?) -> String {
        let id = bundleID?.lowercased() ?? ""
        return id.range(of: ".helper").map { String(id[..<$0.lowerBound]) } ?? id
    }

    /// Dictation, sound tools and the system itself also open the microphone. Those are not calls.
    static func canBeCall(bundleID: String?) -> Bool {
        if isCallApp(bundleID: bundleID) { return !appID(bundleID).hasPrefix("com.openai.codex.system-audio-spectrum") }
        let id = appID(bundleID)
        guard !id.isEmpty, !id.hasPrefix("com.fortun8te."), !id.hasPrefix("com.obsproject") else { return false }
        return !id.hasPrefix("com.apple.") || id.hasPrefix("com.apple.webkit") || id.hasPrefix("com.apple.safari")
    }

    /// The app that listens and plays at the same moment, which is what a call does.
    public static func liveCall(in processes: [Process], ownPID: pid_t) -> String? {
        processes.first { mic in
            mic.isRunningInput && mic.pid != ownPID && canBeCall(bundleID: mic.bundleID)
                && processes.contains { $0.isRunningOutput && appID($0.bundleID) == appID(mic.bundleID) }
        }.map { appID($0.bundleID) }
    }

    /// Cheap question first: is any real or virtual microphone running at all?
    public static func anyMicrophoneRuns() -> Bool {
        (HAL.objectList(kAudioHardwarePropertyDevices) ?? []).contains { dev in
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: 0)
            var size = UInt32(0)
            guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0,
                  HAL.prop(dev, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeAggregate else { return false }
            return HAL.prop(dev, kAudioDevicePropertyDeviceIsRunningSomewhere) == UInt32(1)
        }
    }

    /// Headphones, AirPods, or any output other than the MacBook's own speakers. Virtual devices do not count.
    public static func isPersonalOutput(transport: UInt32, dataSource: UInt32) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeThunderbolt: return true
        case kAudioDeviceTransportTypeBuiltIn: return dataSource == 0x6864_706E   // 'hdpn'
        default: return false
        }
    }

    public static func defaultOutputIsPersonal() -> Bool {
        guard let dev: AudioObjectID = HAL.prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              let transport: UInt32 = HAL.prop(dev, kAudioDevicePropertyTransportType) else { return false }
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
        var src = UInt32(0), size = UInt32(4)
        if AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &src) != noErr { src = 0 }
        return isPersonalOutput(transport: transport, dataSource: src)
    }
}
