import CoreAudio
import Foundation

public enum CallAudio {
    public static let keepCallsOnMac = false

    public static let callAppBundleIDs: [String] = [
        "com.apple.FaceTime", "com.apple.avconferenced", "com.apple.telephonyutilities.callservicesd",
        "com.apple.mobilephone", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "org.whispersystems.signal-desktop", "us.zoom.xos", "com.microsoft.teams2",
        "com.microsoft.teams", "net.whatsapp.WhatsApp", "desktop.WhatsApp",
        "com.hnc.Discord", "com.tinyspeck.slackmacgap", "Cisco-Systems.Spark",
        "com.skype.skype", "com.cisco.webexmeetingsapp", "com.openai.chat", "com.openai.codex",
    ]

    public static func isCallApp(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return false }
        return callAppBundleIDs.contains { let k = $0.lowercased(); return id == k || id.hasPrefix(k + ".") }
    }

    /// Clean Mic (~/Projects/clean-mic) writes the echo-free microphone to a virtual device.
    /// Capturing it would mute the call's microphone and play it in the room.
    public static let neverCaptured: Set<String> = ["com.fortun8te.cleanmic"]

    public static func isNeverCaptured(bundleID: String?) -> Bool {
        bundleID.map { neverCaptured.contains($0.lowercased()) } ?? false
    }

    /// Everything the system tap leaves alone, besides DALI itself.
    public static func leftOutObjects(in processes: [Process], keepCalls: Bool = keepCallsOnMac) -> [AudioObjectID] {
        processes.filter { isNeverCaptured(bundleID: $0.bundleID) || (keepCalls && isCallApp(bundleID: $0.bundleID)) }.map(\.object)
    }

    public struct Process: Equatable, Sendable {
        public let object: AudioObjectID, pid: pid_t, bundleID: String?, isRunningInput: Bool, isRunningOutput: Bool
        public init(object: AudioObjectID, pid: pid_t, bundleID: String?, isRunningInput: Bool, isRunningOutput: Bool = false) {
            self.object = object; self.pid = pid; self.bundleID = bundleID
            self.isRunningInput = isRunningInput; self.isRunningOutput = isRunningOutput
        }
    }

    public static func callProcessObjects(in processes: [Process]) -> [AudioObjectID] {
        processes.filter { isCallApp(bundleID: $0.bundleID) }.map(\.object)
    }

    public static func micInUse(in processes: [Process], ownPID: pid_t, source: ProcessTap.Source = .system) -> Bool {
        if case .process(let selectedPID) = source,
           processes.contains(where: { $0.pid == selectedPID && isCallApp(bundleID: $0.bundleID) }) { return false }
        return processes.contains {
            guard $0.isRunningInput, $0.pid != ownPID, isCallApp(bundleID: $0.bundleID) else { return false }
            let b = $0.bundleID?.lowercased() ?? ""
            if b == "com.openai.codex.system-audio-spectrum" || b.hasPrefix("com.openai.codex.system-audio-spectrum.") { return false }
            if case .process(let selectedPID) = source, $0.pid == selectedPID { return false }
            return true
        }
    }

    public static func currentProcesses() -> [Process] {
        (HAL.objectList(kAudioHardwarePropertyProcessObjectList) ?? []).compactMap { obj in
            guard obj != kAudioObjectUnknown, let pid: pid_t = HAL.prop(obj, kAudioProcessPropertyPID) else { return nil }
            return Process(object: obj, pid: pid, bundleID: HAL.string(obj, kAudioProcessPropertyBundleID),
                           isRunningInput: HAL.prop(obj, kAudioProcessPropertyIsRunningInput) == UInt32(1),
                           isRunningOutput: HAL.prop(obj, kAudioProcessPropertyIsRunningOutput) == UInt32(1))
        }
    }

    public static func micInUseByOtherApps(source: ProcessTap.Source = .system) -> Bool {
        keepCallsOnMac && micInUse(in: currentProcesses(), ownPID: getpid(), source: source)
    }

    /// True when the system tap leaves this process out, so its sound says nothing about the room.
    public static func isLeftOut(_ obj: AudioObjectID) -> Bool {
        let id = HAL.string(obj, kAudioProcessPropertyBundleID)
        return isNeverCaptured(bundleID: id) || (keepCallsOnMac && isCallApp(bundleID: id))
    }
}

public struct CallDuck: Sendable {
    public static let duckedGain = 0.1
    public static let releaseAfter = 3.0
    public private(set) var isDucked = false
    private var lastMicAt = -Double.infinity
    public init() {}
    public var gain: Double { isDucked ? Self.duckedGain : 1 }

    public mutating func update(micInUse: Bool, now: Double) -> Bool {
        let was = isDucked
        if micInUse { lastMicAt = now; isDucked = true }
        else if isDucked, now - lastMicAt >= Self.releaseAfter { isDucked = false }
        return was != isDucked
    }
}
