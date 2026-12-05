import SwiftUI
import V2MacCore

/// Spec 8.6: the routing mode and region packs. The rules themselves are edited in the Rules window.
struct RoutingSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Picker("Mode", selection: Binding(
                get: { model.connection.routingMode },
                set: { model.connection.setRoutingMode($0) }
            )) {
                ForEach(RoutingMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            ScenesSection()
            Section("Bypass regions") {
                if model.regionPacks.packs.isEmpty {
                    Text("No region packs are bundled.").foregroundStyle(.secondary)
                }
                ForEach(model.regionPacks.packs) { pack in
                    SettingsPackRow(pack: pack)
                }
            }
            Section {
                Button("Open Rules…", systemImage: "arrow.triangle.branch") { model.openRules(openWindow) }
            } footer: {
                Text("Your rules, Block QUIC and where traffic that matches no rule goes are in the Rules window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ResetSettingsSection(tab: .routing)
        }
        .formStyle(.grouped)
    }
}

/// Spec 8.6, Scenes: a routing mode per Wi-Fi network, applied at connect and on network changes.
private struct ScenesSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage("scenes") private var stored = ""
    private let access = WiFiAccess.shared

    private var scenes: Binding<Scenes> {
        Binding { Scenes.decode(stored) } set: { stored = $0.encoded }
    }

    var body: some View {
        Section {
            ForEach(scenes.scenes) { $scene in
                HStack {
                    TextField("Wi-Fi name", text: $scene.wifi, prompt: Text("Wi-Fi name"))
                        .labelsHidden()
                    Picker("Mode", selection: $scene.mode) {
                        ForEach(RoutingMode.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button("Remove", systemImage: "minus.circle") { scenes.wrappedValue.scenes.removeAll { $0.id == scene.id } }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            Picker("On other networks", selection: scenes.other) {
                Text("Keep the current mode").tag(RoutingMode?.none)
                ForEach(RoutingMode.allCases) { Text($0.title).tag(Optional($0)) }
            }
            Button("Add Wi-Fi Network", systemImage: "plus") {
                if !access.isAllowed { access.request() }
                let name = access.currentSSID ?? ""
                let taken = scenes.wrappedValue.scenes.contains { $0.wifi == name && !name.isEmpty }
                scenes.wrappedValue.scenes.append(.init(wifi: taken ? "" : name, mode: model.connection.routingMode))
            }
            if !scenes.wrappedValue.isEmpty, !access.isAllowed {
                HStack {
                    Label("Scenes need Location access to read the Wi-Fi name. Until then the mode is not changed.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(access.isDenied ? "Open System Settings…" : "Allow…") { access.request() }
                }
            }
        } header: {
            Text("Scenes")
        } footer: {
            Text("The routing mode changes by itself when you connect and whenever the Mac joins another network. Adding a network fills in the Wi-Fi you are on.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .flashTarget("scenes")
    }
}
