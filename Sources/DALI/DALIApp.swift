import Observation
import SwiftUI

@main
struct DALIApp: App {
    @State private var session = DALIApplicationSession.shared
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("DALI", id: "main") {
            Group {
                if session.onboarding.isPresented {
                    OnboardingHost(session: session, state: session.onboarding) { session.completeSetup() }
                } else if let store = session.store {
                    PanelView().environment(store)
                }
            }
            .background(WindowConfigurator())
            .background(PreviewHooks())
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.center)

        Settings {
            if let store = session.store {
                SettingsView().environment(store)
            } else {
                Text("Finish setup in the DALI window to choose your speakers.")
                    .font(.body13).foregroundStyle(Color.paper62)
                    .padding(Space.xl).frame(width: 330)
                    .background(Color.ink)
            }
        }

        Window("DALI setup", id: "setup") {
            OnboardingGuide(session: session).background(WindowConfigurator())
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.center)

        MenuBarExtra {
            if let store = session.store, !session.onboarding.isPresented {
                MenuBarPanel().environment(store)
            } else {
                SetupMenuBarPanel()
            }
        } label: {
            Image(systemName: session.store?.phase.isOn == true ? "hifispeaker.2.fill" : "hifispeaker.2")
        }
    }
}

private struct OnboardingHost: View {
    let session: DALIApplicationSession
    let state: OnboardingState
    let finish: () -> Void

    var body: some View {
        OnboardingView(
            state: state,
            speakers: (session.store?.speakers ?? []).map {
                OnboardingSpeaker(id: $0.id, name: $0.name,
                                  detail: $0.available ? $0.type : "Not available on this network",
                                  selected: $0.enabled, available: $0.available)
            },
            discoveryError: discoveryError,
            discover: {
                session.ensureStore()
                Task { await session.store?.refreshSpeakers() }
            },
            toggleSpeaker: { id in
                guard let store = session.store,
                      let speaker = store.speakers.first(where: { $0.id == id }) else { return }
                store.toggle(speaker)
            },
            finish: finish
        )
        .visibleTask(id: state.step) {
            guard state.step == .speakers else { return }
            session.ensureStore()
            while !Task.isCancelled {
                await session.store?.refreshSpeakers()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var discoveryError: String? {
        if let store = session.store, case .error(let message) = store.phase { return message }
        return session.store?.discoveryMessage
    }
}

private struct OnboardingGuide: View {
    let session: DALIApplicationSession
    @State private var state = OnboardingState(preview: .welcome)
    @Environment(\.dismissWindow) private var dismissWindow
    var body: some View { OnboardingHost(session: session, state: state) { dismissWindow(id: "setup") } }
}

private struct SetupMenuBarPanel: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Continue DALI setup") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Divider()
        Button("Quit DALI") { NSApp.terminate(nil) }
    }
}

private struct MenuBarPanel: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(store.roomChrome.menuLabel)
            .lineLimit(2)
        Divider()
        Button(store.isError ? "Fix the issue in DALI" : store.primaryVerb) {
            store.bigButtonTapped()
        }
        .keyboardShortcut("s", modifiers: [.command, .shift])
        .disabled(store.isError)
        if store.isError {
            Button("Try again") { store.retryAfterError() }
        }
        Button("Open DALI") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        SettingsLink { Text("Settings…") }.keyboardShortcut(",", modifiers: [.command])
        Divider()
        Button("Quit DALI") { NSApp.terminate(nil) }
    }
}

/// UI harness only (`DALI_PREVIEW=1`): `DALI_PREVIEW_OPEN=settings|setup`
/// opens that window on launch so it can be screenshotted. Inert otherwise.
private struct PreviewHooks: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear.frame(width: 0, height: 0).task {
            guard DALIStore.isPreview else { return }
            switch ProcessInfo.processInfo.environment["DALI_PREVIEW_OPEN"] {
            case "settings": openSettings()
            case "setup": openWindow(id: "setup")
            default: break
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            let main = sender.windows.first { ($0.identifier?.rawValue ?? "").hasPrefix("main") }
            if let w = main ?? sender.windows.first(where: { $0.canBecomeKey }) {
                w.makeKeyAndOrderFront(nil)
                return false
            }
        }
        return true
    }
}
