import SwiftUI

/// The guide follows the real list and connection, including imports by paste, file or QR code.
struct SetupGuide: View {
    let needsServers: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showSetupGuide") private var showSetupGuide: Bool?

    var body: some View {
        if needsServers {
            ContentUnavailableView {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 80, height: 80)
                    .accessibilityHidden(true)
                Text("1. Add your servers").font(.title2.bold())
            } description: {
                Text("Use a subscription URL from your provider, or paste share links or Xray JSON with ⌘V.")
            } actions: {
                Button("Add Subscription") { add(.subscription) }.prominentButtonStyle()
                Button("Add Custom Configs") { add(.custom) }
                dismissButton
            }
        } else {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    if model.connection.phase == .connected {
                        Text("3. Choose which apps use V2Mac").font(.headline)
                        Text("Use System Proxy for apps that follow macOS settings, or TUN for system-wide routing. With both off, point individual apps at \(model.connection.localAddress).")
                        Button("Connection Doctor") { ConnectionDoctor.open(openWindow) }
                    } else {
                        Text("2. Connect to a server").font(.headline)
                        Text("Test the servers and double-click one that responds.")
                        if case .failed = model.connection.phase {
                            Button("Connection Doctor") { ConnectionDoctor.open(openWindow) }
                        } else {
                            Button("Test Real Delay") { model.testReal() }
                                .disabled(model.latency.isRunning || model.visibleProfileIDs.isEmpty)
                        }
                    }
                }
                Spacer(minLength: 0)
                dismissButton
            }
            .padding()
            .background(.bar)
        }
    }

    private var dismissButton: some View {
        Button(model.connection.phase == .connected ? "Done" : "Skip Setup") {
            showSetupGuide = false
        }
        .help("Reopen the setup guide from the Help menu.")
    }

    private func add(_ kind: AddDraft.Kind) {
        model.addDraft = AddDraft(kind: kind)
        model.showAddSheet = true
    }
}
