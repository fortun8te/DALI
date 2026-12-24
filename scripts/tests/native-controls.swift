import AppKit
import SwiftUI

/// Inspect the real controls in a private, never-presented hosting window.
/// No app launch, live preferences, accessibility permission or sound device.
@main
struct NativeControls {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        let suite = "DALI.Controls.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let store = DALIStore(defaults: prefs, backendEnabled: false)
        store.applyPreviewState()
        store.speakers[0].relVolume = 74
        store.speakers[1].available = false
        store.speakers[1].health = .trouble
        do {
            try verify(PanelView(), labels: ["Front volume", "Back volume"], store: store)
            try verify(MenuBarPanel(), labels: ["Master volume", "Front volume", "Back volume"], store: store)
            print("PASS: native window and menu slider roles, labels, values, unavailable state and isolated adjustments")
        } catch {
            print("FAIL: \(error.localizedDescription)")
            prefs.removePersistentDomain(forName: suite)
            exit(1)
        }
    }

    @MainActor static func verify<V: View>(_ view: V, labels: [String], store: DALIStore) throws {
        func check(_ matches: Bool, _ reason: String) throws {
            if !matches { throw NSError(domain: "DALI.Controls", code: 1, userInfo: [NSLocalizedDescriptionKey: reason]) }
        }
        let host = NSHostingView(rootView: view.environment(store).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(store.preferences))
        let rect = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        _ = host.accessibilityChildren()
        // SwiftUI exposes Objective-C accessibility attributes on some
        // children that do not formally conform to NSAccessibilityProtocol.
        var sliders: [NSObject] = []
        func visit(_ item: Any) {
            guard let element = item as? NSObject else { return }
            if element.responds(to: NSSelectorFromString("accessibilityRole")),
               element.value(forKey: "accessibilityRole") as? String == NSAccessibility.Role.slider.rawValue {
                sliders.append(element)
            }
            guard element.responds(to: NSSelectorFromString("accessibilityChildren")) else { return }
            for child in element.value(forKey: "accessibilityChildren") as? [Any] ?? [] { visit(child) }
        }
        let deadline = Date().addingTimeInterval(2)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            sliders.removeAll()
            visit(window)
        } while sliders.count < labels.count && Date() < deadline
        let actual = sliders.compactMap { $0.value(forKey: "accessibilityLabel") as? String }
        try check(actual == labels, "Expected \(labels) in order, got \(actual)")
        let front = sliders[sliders.count - 2], back = sliders[sliders.count - 1]
        try check(front.value(forKey: "accessibilityEnabled") as? Bool == true && back.value(forKey: "accessibilityEnabled") as? Bool == false,
                  "Only the available pair can be adjusted")
        let current = store.front!.relVolume
        let exposed = (front.value(forKey: "accessibilityValue") as? NSNumber)?.doubleValue ?? -1
        try check(abs(exposed - current) < 0.01, "Front slider value is out of sync")
        try check(front.responds(to: NSSelectorFromString("setAccessibilityValue:")), "Slider is not adjustable")
        front.setValue(NSNumber(value: current + 1), forKey: "accessibilityValue")
        if back.responds(to: NSSelectorFromString("setAccessibilityValue:")) {
            back.setValue(NSNumber(value: 50), forKey: "accessibilityValue")
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        try check(abs(store.front!.relVolume - current - 1) < 0.01, "Adjustment did not reach the enabled speaker")
        try check(store.back!.relVolume == 100, "A disabled accessibility action changed the back volume")
        try check(store.preferences.double(forKey: "dali.vol.MICHAEL D") == store.front!.relVolume,
                  "Slider did not save its value in the isolated store")
    }
}
