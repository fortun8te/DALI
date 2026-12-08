import Foundation
import SwiftUI
import Observation
import CoreAudio
import AudioToolbox

struct WiredOutputDevice: Equatable, Identifiable, Sendable {
    let id: AudioObjectID
    let name: String
    let uid: String
}

enum WiredOutput {
    static let deviceNameNeedles = ["powernode"]

    private static func globalAddr(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func outputDevices() -> [WiredOutputDevice] {
        var addr = globalAddr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown),
                                  count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap { id in
            guard id != AudioObjectID(kAudioObjectUnknown), hasOutputStreams(id), let uid = uid(of: id) else { return nil }
            return WiredOutputDevice(id: id, name: name(of: id) ?? uid, uid: uid)
        }
    }

    static func firstMatching(_ needles: [String] = deviceNameNeedles) -> WiredOutputDevice? {
        outputDevices().first { dev in
            let hay = dev.name.lowercased()
            return needles.contains { hay.contains($0.lowercased()) }
        }
    }

    static func device(uid wanted: String) -> WiredOutputDevice? {
        outputDevices().first { $0.uid == wanted }
    }

    static func defaultOutput() -> WiredOutputDevice? {
        var addr = globalAddr(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr,
              device != AudioObjectID(kAudioObjectUnknown), let uid = uid(of: device) else { return nil }
        return WiredOutputDevice(id: device, name: name(of: device) ?? uid, uid: uid)
    }

    static func setDefaultOutput(_ device: AudioObjectID) -> OSStatus {
        var addr = globalAddr(kAudioHardwarePropertyDefaultOutputDevice)
        var id = device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioObjectID>.size), &id)
    }

    static func name(of device: AudioObjectID) -> String? { cfString(device, kAudioObjectPropertyName) }
    static func uid(of device: AudioObjectID) -> String? { cfString(device, kAudioDevicePropertyDeviceUID) }

    private static func cfString(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = globalAddr(selector)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(device, &addr, 0, nil, &size, $0) }
        guard status == noErr else { return nil }
        let s = value as String
        return s.isEmpty ? nil : s
    }

    private static func hasOutputStreams(_ device: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return false }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .contains { $0.mNumberChannels > 0 }
    }

    static func describe(_ status: OSStatus) -> String {
        let bytes = [UInt8((status >> 24) & 0xFF), UInt8((status >> 16) & 0xFF),
                     UInt8((status >> 8) & 0xFF), UInt8(status & 0xFF)]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }), let fourCC = String(bytes: bytes, encoding: .ascii) {
            return "'\(fourCC)' (\(status))"
        }
        return "\(status)"
    }
}

@MainActor
@Observable
final class VideoModeState {
    static let shared = VideoModeState()

    private static let previousUIDKey = "dali.videoMode.previousOutputUID"
    private static let activeKey = "dali.videoMode.active"
    private static let restorePendingKey = "dali.videoMode.restorePending"

    struct Hardware {
        var firstMatching: @MainActor () -> WiredOutputDevice?
        var defaultOutput: @MainActor () -> WiredOutputDevice?
        var device: @MainActor (String) -> WiredOutputDevice?
        var setDefaultOutput: @MainActor (AudioObjectID) -> OSStatus

        static var live: Hardware {
            Hardware(firstMatching: { WiredOutput.firstMatching() },
                     defaultOutput: { WiredOutput.defaultOutput() },
                     device: { WiredOutput.device(uid: $0) },
                     setDefaultOutput: { WiredOutput.setDefaultOutput($0) })
        }
    }

    private let defaults: UserDefaults
    private let hardware: Hardware
    private var refreshPending = false

    private(set) var wiredDevice: WiredOutputDevice?
    private(set) var isActive: Bool = false
    private(set) var lastError: String?

    var wiredDeviceName: String? { wiredDevice?.name }
    var isAvailable: Bool { wiredDevice != nil }

    private var restorePending: Bool {
        get { defaults.bool(forKey: Self.restorePendingKey) }
        set { defaults.set(newValue, forKey: Self.restorePendingKey) }
    }
    private var previousOutputUID: String? {
        get { defaults.string(forKey: Self.previousUIDKey) }
        set { defaults.set(newValue, forKey: Self.previousUIDKey) }
    }

    init(defaults: UserDefaults = .standard, hardware: Hardware? = nil, observeDevices: Bool = true) {
        self.defaults = defaults
        self.hardware = hardware ?? .live
        isActive = defaults.bool(forKey: Self.activeKey)
        refresh()
        if observeDevices { Self.installDeviceListListener() }
    }

    func refresh() {
        let found = hardware.firstMatching()
        if found != wiredDevice { wiredDevice = found }
        guard isActive else { return }
        if found == nil || restorePending {
            exit()
        } else if let current = hardware.defaultOutput(), current.uid != found?.uid {
            finish()
        }
    }

    @discardableResult
    func enter(beforeSwitch: () -> Void = {}, stopRoom: () -> Void) -> Bool {
        refresh()
        guard let wired = wiredDevice else {
            lastError = "The POWERNODE isn't connected. Plug it into the Mac with USB-C."
            return false
        }
        guard !isActive else { return true }
        let previous = hardware.defaultOutput()
        beforeSwitch()
        let status = hardware.setDefaultOutput(wired.id)
        guard status == noErr else {
            lastError = "macOS refused to switch output to \(wired.name). Error \(WiredOutput.describe(status))."
            return false
        }
        if previous?.uid != wired.uid { previousOutputUID = previous?.uid }
        setActive(true)
        if lastError != nil { lastError = nil }
        stopRoom()
        return true
    }

    @discardableResult
    func exit() -> Bool {
        guard isActive else { return true }
        guard let uid = previousOutputUID else { finish(); return true }
        guard let previous = hardware.device(uid) else {
            restorePending = true
            lastError = "The previous output device is gone. Reconnect it and retry, or choose an output in Sound settings."
            return false
        }
        let status = hardware.setDefaultOutput(previous.id)
        guard status == noErr else {
            restorePending = true
            lastError = "Couldn't switch back to \(previous.name). Error \(WiredOutput.describe(status))."
            return false
        }
        finish()
        return true
    }

    private func finish() {
        restorePending = false
        setActive(false)
        previousOutputUID = nil
        if lastError != nil { lastError = nil }
    }

    private func setActive(_ on: Bool) {
        if isActive != on { isActive = on }
        defaults.set(on, forKey: Self.activeKey)
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            self.refreshPending = false
            self.refresh()
        }
    }

    private nonisolated static func installDeviceListListener() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { _, _ in
            Task { @MainActor in VideoModeState.shared.scheduleRefresh() }
        }
    }
}

extension DALIStore {
    var videoMode: VideoModeState { VideoModeState.shared }
    var isVideoMode: Bool { videoMode.isActive }
    var wiredDeviceName: String? { videoMode.wiredDeviceName }
    var videoModeUnavailableReason: String? { videoMode.isAvailable ? nil : "Connect the POWERNODE by USB-C" }

    @discardableResult
    func enterVideoMode() -> Bool {
        let wasStreaming = phase == .streaming
        let result = videoMode.enter(beforeSwitch: { [syncBeacon] in
            syncBeacon.publish(streaming: false, delaySeconds: nil)
        }, stopRoom: {
            if phase.isOn { playerMode ? stopPlayback() : stopStream() }
        })
        if !result, wasStreaming, phase == .streaming {
            syncBeacon.publish(streaming: true, delaySeconds: roomDelaySec)
        }
        if let error = videoMode.lastError { dlog("video mode: \(error)") }
        return result
    }

    func exitVideoMode() {
        videoMode.exit()
        if let error = videoMode.lastError { dlog("video mode: \(error)") }
    }
}

struct VideoModeControl: View {
    @Environment(DALIStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(Color.hairline)
            Toggle("Desk mode (wired, lip-sync)", isOn: Binding(
                get: { store.isVideoMode },
                set: { if $0 { store.enterVideoMode() } else { store.exitVideoMode() } }))
                .font(.bodyBase)
                .foregroundStyle(store.videoMode.isAvailable ? Color.paper : Color.paper35)
                .toggleStyle(.switch).controlSize(.small).tint(.accentBlue)
                .disabled(!store.videoMode.isAvailable && !store.videoMode.isActive)
            Text(blurb)
                .font(.badge)
                .foregroundStyle(store.videoMode.lastError != nil ? Color.amber : Color.paper35)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { store.videoMode.refresh() }
    }

    private var blurb: String {
        if let error = store.videoMode.lastError { return error }
        if let reason = store.videoModeUnavailableReason { return "\(reason) to play at ~14 ms." }
        let name = store.wiredDeviceName ?? "the amp"
        return store.isVideoMode
            ? "Playing through \(name) over USB-C at ~14 ms. The Sonos is silent until you turn this off and press play."
            : "Sends everything to \(name) over USB-C at ~14 ms — real lip sync. Stops the stream; the back speakers go quiet."
    }
}
