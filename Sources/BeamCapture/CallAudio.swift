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

    public struct Process: Equatable, Sendable {
        public let object: AudioObjectID, pid: pid_t, bundleID: String?, isRunningInput: Bool
        public init(object: AudioObjectID, pid: pid_t, bundleID: String?, isRunningInput: Bool) {
            self.object = object; self.pid = pid; self.bundleID = bundleID; self.isRunningInput = isRunningInput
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
                           isRunningInput: HAL.prop(obj, kAudioProcessPropertyIsRunningInput) == UInt32(1))
        }
    }

    public static func micInUseByOtherApps(source: ProcessTap.Source = .system) -> Bool {
        keepCallsOnMac && micInUse(in: currentProcesses(), ownPID: getpid(), source: source)
    }

    public static func isCallProcess(_ obj: AudioObjectID) -> Bool {
        keepCallsOnMac && isCallApp(bundleID: HAL.string(obj, kAudioProcessPropertyBundleID))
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
