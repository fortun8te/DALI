// DALI — menu bar panel. The main window without the room drawing: the same
// header, big button, glass card (glow, now playing, volume rows) and footer,
// built from the window's own views so the two cannot drift apart.

import SwiftUI

struct MenuBarPanel: View {
    @Environment(DALIStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        GlassGroup {
            VStack(spacing: 0) {
                Button(action: openMainWindow) {
                    PanelHeader().frame(height: PanelMetrics.headerHeight).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open DALI")
                .accessibilityValue(store.statusText)
                .help("Open the DALI window")
                .padding(.bottom, Space.m)
                RoomButton().keyboardShortcut("s", modifiers: [.command, .shift])
                    .padding(.bottom, Space.m)

                Group {
                    if let message = store.errorMessage { ErrorCard(message: message).frame(height: 200).transition(.opacity) }
                    else { RoomCard(compact: true).transition(.opacity) }
                }
                .animation(Motion.swap, value: store.isError)

                PanelFooter(inMenuBar: true).padding(.top, Space.m)
            }
            .padding(Space.l)
        }
        .frame(width: PanelMetrics.width)
        .background(RoomBackdrop())
        .clipShape(RoundedRectangle(cornerRadius: Radius.card + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card + 2, style: .continuous)
                .strokeBorder(Color.hairline, lineWidth: 1).allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
        .onDisappear { store.menuPanelVisible = false }
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SetupMenuBarPanel: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("DALI").font(.wordmark(22)).foregroundStyle(Color.paper)
            Text("Finish setup to choose your speakers.")
                .font(.body13).foregroundStyle(Color.paper62)
                .fixedSize(horizontal: false, vertical: true)
            Button("Continue DALI setup") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(PrimaryButtonStyle())
            HStack {
                Spacer(minLength: 0)
                Button("Quit DALI") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.captionMedium).foregroundStyle(Color.paper62)
            }
        }
        .padding(Space.l)
        .frame(width: PanelMetrics.width)
        .background(
            RoundedRectangle(cornerRadius: Radius.card + 2, style: .continuous)
                .fill(Color.ink)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card + 2, style: .continuous)
                        .strokeBorder(Color.hairline, lineWidth: 1)
                )
        )
        .preferredColorScheme(.dark)
    }
}
