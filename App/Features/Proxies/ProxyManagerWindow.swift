import SwiftData
import SwiftUI
import V2MacCore

/// The Proxy Manager (spec 12.13): local proxies, each with its own port, target and rule profile.
struct ProxyManagerWindow: View {
    static let windowID = "proxies"
    @Environment(AppModel.self) private var model
    @State private var editing: ProxyEndpoint?
    @State private var isNew = false
    @State private var selection: UUID?

    var body: some View {
        let manager = model.proxies
        Group {
            if manager.endpoints.isEmpty {
                ContentUnavailableView {
                    Label("No Proxies", systemImage: "server.rack")
                } description: {
                    Text("A proxy is a local port with its own server and rules: point a browser extension, Telegram or a second browser at it, and its traffic follows those rules instead of the main ones.")
                } actions: {
                    Button("Add Proxy") { add() }
                }
            } else {
                List(selection: $selection) {
                    ForEach(manager.endpoints) { endpoint in
                        ProxyManagerRow(endpoint: endpoint) { editing = endpoint; isNew = false }
                            .tag(endpoint.id)
                            .contextMenu {
                                Button("Edit…") { editing = endpoint; isNew = false }
                                CopyButton("Copy address") { endpoint.address }
                                Divider()
                                Button("Delete", role: .destructive) { manager.remove(endpoint.id) }
                            }
                    }
                }
                .onDeleteCommand { if let selection { manager.remove(selection) } }
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Add Proxy", systemImage: "plus") { add() }
            }
        }
        .navigationTitle("Proxy Manager")
        .frame(minWidth: 640, minHeight: 320)
        .sheet(item: $editing) { endpoint in
            ProxyEditor(endpoint: endpoint, isNew: isNew)
        }
    }

    private func add() {
        let port = model.proxies.nextFreePort()
        isNew = true
        editing = ProxyEndpoint(name: String(localized: "Proxy \(model.proxies.endpoints.count + 1)"), port: port)
    }
}

/// One proxy: switch, name, address, target, profile and mode, state and traffic.
private struct ProxyManagerRow: View {
    @Environment(AppModel.self) private var model
    let endpoint: ProxyEndpoint
    let edit: () -> Void

    var body: some View {
        let state = model.proxies.state(of: endpoint)
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { endpoint.enabled }, set: { on in model.proxies.setEnabled(endpoint.id, on) }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                .accessibilityLabel(Text(verbatim: endpoint.name))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    ProxyStateDot(state: state)
                    Text(verbatim: endpoint.name).fontWeight(.medium).lineLimit(1)
                    Text(verbatim: "\(endpoint.listenAddress):\(endpoint.port)")
                        .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if case .failed(let message) = state {
                    Text(verbatim: message).font(.caption).foregroundStyle(.red).lineLimit(2)
                } else if state == .waiting {
                    Text("Starts when the main connection does.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let rate = model.proxies.rates[endpoint.id] {
                VStack(alignment: .trailing, spacing: 2) {
                    Label(rateText(rate.downBytesPerSecond), systemImage: "arrow.down").labelStyle(.titleAndIcon)
                    Label(rateText(rate.upBytesPerSecond), systemImage: "arrow.up").labelStyle(.titleAndIcon)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            CopyButton("Copy address") { endpoint.address }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Copy address")
            Button("Edit…", action: edit).buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private var summary: String {
        [model.proxyTargetTitle(endpoint), model.ruleProfileTitle(endpoint.ruleProfile), endpoint.mode.title].joined(separator: " · ")
    }

    private func rateText(_ bytes: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: Int64(bytes)) + "/s"
    }
}

extension AppModel {
    /// "Active server", the server's name or the group's.
    func proxyTargetTitle(_ endpoint: ProxyEndpoint) -> String {
        switch endpoint.target {
        case .activeServer: String(localized: "Active server")
        case .server(let id): profile(id: id)?.name ?? (endpoint.targetName.isEmpty ? String(localized: "Missing server") : endpoint.targetName)
        case .group(let id): group(id: id).map { String(localized: "Fastest in \($0.displayName)") }
            ?? (endpoint.targetName.isEmpty ? String(localized: "Missing group") : endpoint.targetName)
        }
    }

    func ruleProfileTitle(_ id: UUID?) -> String {
        guard let id else { return String(localized: "Same as main") }
        return Prefs.ruleProfiles.first { $0.id == id }?.name ?? String(localized: "Same as main")
    }
}

/// Adds or changes a proxy. It only picks from what exists: servers and groups, rule profiles, modes.
struct ProxyEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \ServerGroup.sortIndex) private var groups: [ServerGroup]
    @State private var endpoint: ProxyEndpoint
    @State private var password: String
    let isNew: Bool
    private let original: ProxyEndpoint

    init(endpoint: ProxyEndpoint, isNew: Bool) {
        _endpoint = State(initialValue: endpoint)
        _password = State(initialValue: (try? Prefs.proxyEndpointPasswords())?[endpoint.passwordKey] ?? "")
        self.isNew = isNew
        original = endpoint
    }

    private var portProblem: String? { model.proxies.portProblem(endpoint.port, for: endpoint) }
    private var halfCredentials: Bool { endpoint.allowLAN && endpoint.username.isEmpty != password.isEmpty }
    private var profiles: [RuleProfileV2] { Prefs.ruleProfiles }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Add Proxy" : "Edit Proxy").font(.title2.weight(.semibold))
            Form {
                Section {
                    TextField("Name", text: $endpoint.name)
                    LabeledContent("Port") {
                        HStack {
                            TextField("Port", value: $endpoint.port, format: .number.grouping(.never)).labelsHidden().frame(width: 90)
                            if portProblem != nil {
                                Button("Use \(String(model.proxies.nextFreePort(from: endpoint.port, allowLAN: endpoint.allowLAN)))") {
                                    endpoint.port = model.proxies.nextFreePort(from: endpoint.port, allowLAN: endpoint.allowLAN)
                                }
                            }
                        }
                    }
                    if let portProblem {
                        Text(verbatim: portProblem).font(.caption).foregroundStyle(.red)
                    }
                }
                Section {
                    Picker("Server", selection: $endpoint.target) {
                        Text("Active server").tag(ProxyEndpoint.Target.activeServer)
                        ForEach(groups) { group in
                            let servers = group.profiles.filter { !$0.isStale }.sorted { $0.sortIndex < $1.sortIndex }
                            if !servers.isEmpty {
                                Section(group.displayName) {
                                    Text("Fastest in \(group.displayName)").tag(ProxyEndpoint.Target.group(group.id))
                                    ForEach(servers) { server in
                                        Text(verbatim: server.name).tag(ProxyEndpoint.Target.server(server.id))
                                    }
                                }
                            }
                        }
                        if !targetExists {
                            Text(verbatim: model.proxyTargetTitle(endpoint)).tag(endpoint.target)
                        }
                    }
                } footer: {
                    Text(endpoint.target.isPinned
                         ? "Runs on its own, also while the main connection is off. Its servers are let through the kill switch."
                         : "Runs inside the main connection and follows its server. Saving restarts the main connection once, which drops its open connections.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    HStack {
                        Picker("Rules", selection: $endpoint.ruleProfile) {
                            Text("Same as main").tag(UUID?.none)
                            ForEach(profiles) { Text(verbatim: $0.name).tag(UUID?.some($0.id)) }
                        }
                        Button("Edit Rules…") { model.openRules(openWindow) }
                    }
                    Picker("Mode", selection: $endpoint.mode) {
                        ForEach(RoutingMode.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Everything else", selection: $endpoint.unmatched) {
                        Text("As the mode says").tag(CustomRule.Action?.none)
                        Text("Proxy").tag(CustomRule.Action?.some(.proxy))
                        Text("Direct").tag(CustomRule.Action?.some(.direct))
                        Text("Block").tag(CustomRule.Action?.some(.block))
                    }
                } footer: {
                    Text("Block QUIC, Block STUN and local network traffic going direct apply to every proxy. The Rules window edits a profile when it is the active one.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Allow other devices on the network", isOn: $endpoint.allowLAN)
                    if endpoint.allowLAN {
                        TextField("Username (optional)", text: $endpoint.username)
                        SecureField("Password (optional)", text: $password)
                        if halfCredentials {
                            Text("Set both a username and a password, or neither.").font(.caption).foregroundStyle(.red)
                        } else if endpoint.username.isEmpty {
                            Label("Anyone on your network can use this proxy. Set a username and password.", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button("Delete", role: .destructive) {
                        model.proxies.remove(endpoint.id)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    endpoint.targetName = model.proxyTargetTitle(endpoint)
                    model.proxies.save(endpoint, password: endpoint.allowLAN ? password : nil)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(portProblem != nil || halfCredentials || endpoint.name.trimmingCharacters(in: .whitespaces).isEmpty
                          || (!isNew && endpoint == original && password == ((try? Prefs.proxyEndpointPasswords())?[endpoint.passwordKey] ?? "")))
            }
        }
        .padding(20)
        .frame(width: 520, height: 640)
    }

    private var targetExists: Bool {
        switch endpoint.target {
        case .activeServer: true
        case .server(let id): model.profile(id: id) != nil
        case .group(let id): model.group(id: id) != nil
        }
    }
}
