import SwiftUI
import ElemelekCore

@main
struct ElemelekApp: App {
    @State private var model = AppModel()
    var body: some Scene {
        WindowGroup("Elemelek") {
            RootView().environment(model).task { await model.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 760)
        Settings { SettingsView().environment(model).environment(\.zoomFactor, CGFloat(model.zoom)) }
        .commands {
            CommandMenu("View") {
                Button("Zoom In") { model.zoomIn() }
                    .keyboardShortcut("+", modifiers: .command)
                    .disabled(model.zoom >= TextZoom.max)
                Button("Zoom Out") { model.zoomOut() }
                    .keyboardShortcut("-", modifiers: .command)
                    .disabled(model.zoom <= TextZoom.min)
                Button("Actual Size") { model.resetZoom() }
                    .keyboardShortcut("0", modifiers: .command)
                    .disabled(model.zoom == TextZoom.default)
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) var model
    @State private var confirmLogout = false
    var body: some View {
        Group {
            switch model.state {
            case .starting: ProgressView().frame(minWidth: 400, minHeight: 300).background(Theme.background)
            case .loggedOut: LoginView()
            case .syncing: MainView()
            case .failed(let message):
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32)).foregroundStyle(Theme.orange)
                    Text("Couldn't reconnect to your homeserver")
                        .font(Theme.font(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(message)
                        .font(Theme.font(size: 12)).foregroundStyle(Theme.dim)
                        .multilineTextAlignment(.center).lineLimit(4).frame(maxWidth: 380)
                    HStack(spacing: 10) {
                        Button("Try again") { Task { await model.retryStart() } }
                            .buttonStyle(KitButton(prominent: true)).keyboardShortcut(.defaultAction)
                        Button("Log out…") { confirmLogout = true }
                            .buttonStyle(KitButton(tint: Theme.red))
                    }
                }
                .padding(28)
                .frame(minWidth: 440, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
                .background(Theme.background)
                .confirmationDialog("Log out of Elemelek?", isPresented: $confirmLogout) {
                    Button("Log out", role: .destructive) { Task { await model.logout() } }
                } message: { Text("Signing in again creates a new session. Encrypted history needs your recovery key afterwards.") }
            }
        }
        .environment(\.zoomFactor, CGFloat(model.zoom))
    }
}

