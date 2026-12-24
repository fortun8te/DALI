import Foundation
import CoreAudio
import AudioToolbox

final class SystemVolumeObserver: @unchecked Sendable {
    private typealias Listener = @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

    private var onChange: (@Sendable (Double, Double) -> Void)?
    private let state = NSLock()
    private let queue = DispatchQueue(label: "dali.sysvol")
    private var _lastVolume: Double = 0.5
    private var cachedVolume: Double?
    private var knownMuted = false
    private var pendingVolume: Double?
    private var intentRevision: UInt64 = 0
    private var writeScheduled = false
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var lastScalarVolume: Double?
    private var lastDeviceMute: Bool?
    private var muteRetry: DispatchWorkItem?
    private var started = false
    private var volumeBlock: Listener!
    private var defaultBlock: Listener!

    private static func addr(_ selector: AudioObjectPropertySelector,
                             _ scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func volumeAddr() -> AudioObjectPropertyAddress { addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume) }
    private static func muteAddr() -> AudioObjectPropertyAddress { addr(kAudioDevicePropertyMute) }
    private static func defaultAddr() -> AudioObjectPropertyAddress { addr(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal) }

    init() {
        volumeBlock = { [weak self] _, _ in self?.refreshVolume() }
        defaultBlock = { [weak self] _, _ in self?.attachToDefaultDevice() }
    }

    func start(onChange: @escaping @Sendable (Double, Double) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.onChange = onChange
            var d = Self.defaultAddr()
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &d, self.queue, self.defaultBlock)
            self.attachToDefaultDevice()
        }
    }

    deinit {
        let queue = queue, dev = deviceID, started = started
        let defaultBlock = defaultBlock!, volumeBlock = volumeBlock!
        queue.async {
            guard started else { return }
            var d = Self.defaultAddr()
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &d, queue, defaultBlock)
            Self.detach(from: dev, queue: queue, block: volumeBlock)
        }
    }

    private static func detach(from dev: AudioObjectID, queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
        guard dev != kAudioObjectUnknown else { return }
        var v = Self.volumeAddr()
        AudioObjectRemovePropertyListenerBlock(dev, &v, queue, block)
        var m = Self.muteAddr()
        AudioObjectRemovePropertyListenerBlock(dev, &m, queue, block)
    }

    private func attachToDefaultDevice() {
        muteRetry?.cancel(); muteRetry = nil
        Self.detach(from: deviceID, queue: queue, block: volumeBlock)
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var d = Self.defaultAddr()
        let ok = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &d, 0, nil, &size, &dev) == noErr
        let next = ok ? dev : AudioObjectID(kAudioObjectUnknown)
        if next != deviceID { lastScalarVolume = nil; lastDeviceMute = nil }
        deviceID = next
        guard ok, dev != kAudioObjectUnknown else {
            state.lock()
            let fallback = knownMuted ? 0 : cachedVolume ?? 0.5, previous = _lastVolume
            cachedVolume = fallback; _lastVolume = fallback
            state.unlock()
            onChange?(fallback, previous)
            return
        }
        var v = Self.volumeAddr()
        AudioObjectAddPropertyListenerBlock(dev, &v, queue, volumeBlock)
        var m = Self.muteAddr()
        if AudioObjectHasProperty(dev, &m) { AudioObjectAddPropertyListenerBlock(dev, &m, queue, volumeBlock) }
        refreshVolume()
        writePendingVolume()
    }

    func current() -> Double? {
        state.lock(); defer { state.unlock() }
        return cachedVolume
    }

    func setVolume(_ v: Double) {
        guard v.isFinite else { return }
        let vol = Double(Float32(min(max(v, 0), 1)))
        state.lock()
        pendingVolume = vol
        intentRevision &+= 1
        cachedVolume = knownMuted ? 0 : vol
        _lastVolume = cachedVolume!
        let schedule = !writeScheduled
        writeScheduled = true
        state.unlock()
        if schedule { queue.async { [weak self] in self?.writePendingVolume() } }
    }

    private func writePendingVolume() {
        state.lock()
        guard deviceID != kAudioObjectUnknown, let pending = pendingVolume else {
            writeScheduled = false; state.unlock(); return
        }
        pendingVolume = nil
        let revision = intentRevision
        state.unlock()
        var vol = Float32(pending)
        var a = Self.volumeAddr()
        AudioObjectSetPropertyData(deviceID, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
        refreshVolume(expectedRevision: revision)
        state.lock()
        let again = pendingVolume != nil
        writeScheduled = again
        state.unlock()
        if again { queue.async { [weak self] in self?.writePendingVolume() } }
    }

    private func readVolume() -> Double? {
        var vol = Float32(0), size = UInt32(MemoryLayout<Float32>.size), a = Self.volumeAddr()
        guard deviceID != kAudioObjectUnknown,
              AudioObjectGetPropertyData(deviceID, &a, 0, nil, &size, &vol) == noErr,
              vol.isFinite else { return nil }
        return Double(vol)
    }

    private func readMuted() -> Bool? {
        var a = Self.muteAddr()
        guard deviceID != kAudioObjectUnknown, AudioObjectHasProperty(deviceID, &a) else { return false }
        var muted: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &a, 0, nil, &size, &muted) == noErr else { return nil }
        return muted != 0
    }

    private func refreshVolume(expectedRevision: UInt64? = nil, retries: Int = 3) {
        muteRetry?.cancel(); muteRetry = nil
        guard deviceID != kAudioObjectUnknown else { return }
        state.lock()
        let revision = expectedRevision ?? intentRevision
        state.unlock()
        if let volume = readVolume() { lastScalarVolume = volume }
        let volume = lastScalarVolume ?? 0.5
        // A transient read error is not an unmute. Never borrow another
        // device's mute state when the output route changes.
        if let mute = readMuted() {
            lastDeviceMute = mute
        } else if retries > 0 {
            // HAL may not send another change event once the route settles.
            let retry = DispatchWorkItem { [weak self] in self?.refreshVolume(retries: retries - 1) }
            muteRetry = retry
            queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: retry)
        }
        let muted = lastDeviceMute ?? true
        state.lock()
        knownMuted = muted
        guard revision == intentRevision, pendingVolume == nil else {
            cachedVolume = muted ? 0 : pendingVolume ?? cachedVolume
            state.unlock(); return
        }
        let effective = muted ? 0 : volume, previous = _lastVolume
        cachedVolume = effective; _lastVolume = effective
        state.unlock()
        onChange?(effective, previous)
    }
}
