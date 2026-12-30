import AppKit
import SwiftUI

struct PrivilegedHelperSection: View {
    @Environment(AppModel.self) private var model
    private let helper = PrivilegedHelperService.shared
    @State private var working = false

    var body: some View {
        Section {
            if helper.isSupported {
                LabeledContent("Status") { Text(status) }
                if helper.status == .unavailable {
                    Text("Allow V2Mac in System Settings → General → Login Items & Extensions, then retry. Until then, macOS may ask for your password each session.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Retry Helper") {
                        working = true
                        Task {
                            await helper.retry()
                            working = false
                        }
                    }
                    .disabled(working)
                } else if helper.status != .installed {
                    Button(helper.status == .outdated ? "Update Helper…" : "Enable Helper…") {
                        working = true
                        Task {
                            await helper.install()
                            working = false
                        }
                    }
                    .disabled(working)
                }
                if helper.status != .notInstalled {
                    Button("Remove Helper") {
                        working = true
                        Task {
                            await model.connection.shutdown()
                            await helper.remove()
                            working = false
                        }
                    }
                    .disabled(working)
                }
            } else {
                Text("This build uses the macOS administrator dialog each session. The managed helper requires an Apple-signed build.")
                    .foregroundStyle(.secondary)
            }
            if let error = helper.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Privileged helper")
        } footer: {
            Text("Handles TUN mode, DNS changes, the system proxy and the kill switch. macOS asks for your password once to install it, and it stays installed across app restarts. V2Mac never collects your administrator password. Removing it stops the current connection.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { helper.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in helper.refresh() }
    }

    private var status: LocalizedStringKey {
        switch helper.status {
        case .installed: "Enabled"
        case .unavailable: "Installed, unavailable"
        case .outdated: "Needs an update"
        case .notInstalled: "Not enabled"
        }
    }
}
