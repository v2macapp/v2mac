import SwiftUI
import V2MacCore

struct ProxyServersRequest: Identifiable {
    let id = UUID()
    let profileIDs: [UUID]
}

/// Adds one pinned proxy per chosen server to the Proxy Manager, on consecutive free ports (spec 12.13).
struct ProxyServersSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: ProxyServersRequest
    @AppStorage("proxyServersFirstPort") private var firstPort = 20800
    @AppStorage("proxyServersAllowLAN") private var allowLAN = false
    @State private var username = ""
    @State private var password = ""

    private var servers: [ActiveServer] {
        request.profileIDs.compactMap { model.profile(id: $0) }.compactMap(ActiveServer.init)
            .filter { server in !model.proxies.endpoints.contains { $0.target == .server(server.id) } }
    }

    /// Only one of the two set: the proxy would silently ask for nothing.
    private var halfCredentials: Bool { username.isEmpty != password.isEmpty }

    var body: some View {
        let servers = servers
        let ports = model.proxies.plannedPorts(count: servers.count, from: firstPort, allowLAN: allowLAN)
        VStack(alignment: .leading, spacing: 16) {
            Text("Create Proxy Servers").font(.title2.weight(.semibold))
            Text("Each server gets its own local proxy (SOCKS5 and HTTP on one port), beside the main connection. All traffic through a proxy goes to its server. Change them later in the Proxy Manager.")
                .font(.callout).foregroundStyle(.secondary)
            Form {
                TextField("First port", value: $firstPort, format: .number.grouping(.never))
                Toggle("Allow other devices on the network", isOn: $allowLAN)
                if allowLAN {
                    TextField("Username (optional)", text: $username)
                    SecureField("Password (optional)", text: $password)
                    if halfCredentials {
                        Text("Set both a username and a password, or neither.").font(.caption).foregroundStyle(.red)
                    } else if username.isEmpty {
                        Label("Anyone on your network can use this proxy. Set a username and password.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            if servers.isEmpty {
                Text("The chosen servers already have proxies.").foregroundStyle(.secondary)
            } else {
                List(Array(zip(servers, ports)), id: \.0.id) { server, port in
                    HStack {
                        Text(server.name).lineLimit(1)
                        Spacer()
                        Text(verbatim: "\(allowLAN ? "0.0.0.0" : "127.0.0.1"):\(port)")
                            .font(.callout.monospaced()).foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 120)
                if ports.count < servers.count {
                    Text("Not enough free ports from \(String(firstPort)).").font(.callout).foregroundStyle(.red)
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(servers.count == 1 ? "Create Proxy" : "Create \(servers.count) Proxies") {
                    model.proxies.addPinned(servers, firstPort: firstPort, allowLAN: allowLAN, username: username, password: password)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(servers.isEmpty || ports.count < servers.count || (allowLAN && halfCredentials))
            }
        }
        .padding(24)
        .frame(width: 480, height: 520)
    }
}

/// A proxy as one line: state, name, address, copy and stop.
struct ProxyServerRow: View {
    let proxy: ProxyEndpoint
    let state: ProxyManager.State
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            ProxyStateDot(state: state)
            Text(verbatim: proxy.name).lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: proxy.address).font(.callout.monospaced()).foregroundStyle(.secondary)
            CopyButton("Copy address") { proxy.address }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy address")
            Button(action: stop) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Stop this proxy").accessibilityLabel("Stop this proxy")
        }
    }
}

/// Green running, orange starting or waiting, red failed, grey off; the help says which.
struct ProxyStateDot: View {
    let state: ProxyManager.State

    var body: some View {
        Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(color)
            .help(state.title).accessibilityLabel(state.title)
    }

    private var color: Color {
        switch state {
        case .running: .green
        case .failed: .red
        case .off: .secondary
        case .starting, .waiting: .orange
        }
    }
}

extension ProxyManager.State {
    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .waiting: String(localized: "Waits for the main connection")
        case .starting: String(localized: "Starting…")
        case .running: String(localized: "Running")
        case .failed(let message): message.isEmpty ? String(localized: "Failed") : message
        }
    }
}
