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
                    Label("No Proxies", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("A proxy is a local port with its own server and rules: point a browser extension, Telegram or a second browser at it, and its traffic follows those rules instead of the main ones.")
                } actions: {
                    Button("Add Proxy") { add() }.buttonStyle(.borderedProminent)
                }
            } else {
                List(selection: $selection) {
                    DefaultProxyRow().selectionDisabled()
                    ForEach(manager.endpoints) { endpoint in
                        ProxyManagerRow(endpoint: endpoint) { edit(endpoint) }.tag(endpoint.id)
                    }
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    if let id = ids.first, let endpoint = manager.endpoint(id: id) {
                        Button("Edit…") { edit(endpoint) }
                        CopyButton("Copy address") { endpoint.address }
                        Divider()
                        Button("Delete", role: .destructive) { manager.remove(id) }
                    }
                } primaryAction: { ids in
                    if let id = ids.first, let endpoint = manager.endpoint(id: id) { edit(endpoint) }
                }
                .onDeleteCommand { if let selection { manager.remove(selection) } }
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Start All", systemImage: "play.fill") { manager.startAll() }
                    .disabled(!manager.endpoints.contains { !$0.enabled })
                    .help("Start All")
                Button("Stop All", systemImage: "stop.fill") { manager.stopAll() }
                    .disabled(manager.activeCount == 0)
                    .help("Stop All")
            }
            CompatToolbarSpacer()
            ToolbarItem {
                Button("Add Proxy", systemImage: "plus") { add() }.help("Add Proxy")
            }
        }
        .navigationTitle("Proxy Manager")
        .navigationSubtitle(manager.endpoints.isEmpty ? Text(verbatim: "") : Text("\(manager.running.count) of \(manager.endpoints.count) running"))
        .frame(minWidth: 560, minHeight: 320)
        .sheet(item: $editing) { endpoint in
            ProxyEditor(endpoint: endpoint, isNew: isNew)
        }
    }

    private func edit(_ endpoint: ProxyEndpoint) {
        isNew = false
        editing = endpoint
    }

    private func add() {
        let port = model.proxies.nextFreePort()
        isNew = true
        editing = ProxyEndpoint(name: String(localized: "Proxy \(model.proxies.endpoints.count + 1)"), port: port)
    }
}

/// The main connection's own port, always first. Its switch connects and disconnects the main
/// connection; its info button opens Settings → Proxy, where its port and access are set.
private struct DefaultProxyRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let connection = model.connection
        let inbound = Prefs.inbound
        let isOn = switch connection.phase { case .off, .failed: false; default: true }
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { isOn }, set: { on in if on != isOn { connection.toggle() } }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                .disabled(!isOn && connection.activeServer == nil)
                .help(connection.activeServer == nil ? String(localized: "Choose a server first.") : "")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Default proxy").font(.body.weight(.medium))
                    Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                }
                Text(verbatim: [
                    "\(inbound.listenAddress):\(String(connection.port))",
                    connection.activeServer?.name ?? String(localized: "Active server"),
                    model.ruleProfileTitle(Prefs.activeRuleProfile),
                    connection.routingMode.title,
                ].joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if case .failed(let message) = connection.phase {
                    Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(isOn ? 1 : 0.45)
            if connection.isRunning, let rate = connection.rateHistory.last {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(verbatim: "↓ " + ProxyManagerRow.rateText(rate.down))
                    Text(verbatim: "↑ " + ProxyManagerRow.rateText(rate.up))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .trailing)
            }
            Button { model.openSettings(openSettings, tab: .proxy) } label: {
                Image(systemName: "info.circle").font(.title3)
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .help("Set in Settings → Proxy").accessibilityLabel(Text("Set in Settings → Proxy"))
        }
        .padding(.vertical, 6)
        .contextMenu {
            Button("Edit…") { model.openSettings(openSettings, tab: .proxy) }
            CopyButton("Copy address") { "\(inbound.listenAddress):\(String(connection.port))" }
        }
    }
}

/// One proxy: its switch, name and details (dimmed while off), live traffic and an info button for the editor.
private struct ProxyManagerRow: View {
    @Environment(AppModel.self) private var model
    let endpoint: ProxyEndpoint
    let edit: () -> Void

    var body: some View {
        let state = model.proxies.state(of: endpoint)
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { endpoint.enabled }, set: { on in model.proxies.setEnabled(endpoint.id, on) }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                .help(state.title)
                .accessibilityLabel(Text(verbatim: endpoint.name))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: endpoint.name).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 4) {
                    Text(verbatim: "\(endpoint.listenAddress):\(String(endpoint.port))")
                        .monospacedDigit().textSelection(.enabled)
                    Text(verbatim: "·")
                    Text(verbatim: summary).lineLimit(1)
                }
                .font(.subheadline).foregroundStyle(.secondary)
                if case .failed(let message) = state {
                    Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .font(.caption).foregroundStyle(.red).lineLimit(2)
                } else if state == .waiting {
                    Text("Starts when the main connection does.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // An off proxy reads as disabled; its switch and info button stay usable.
            .opacity(endpoint.enabled ? 1 : 0.45)
            if state.isRunning, let rate = model.proxies.rates[endpoint.id] {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(verbatim: "↓ " + Self.rateText(rate.downBytesPerSecond))
                    Text(verbatim: "↑ " + Self.rateText(rate.upBytesPerSecond))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .trailing)
            }
            Button(action: edit) {
                Image(systemName: "info.circle").font(.title3)
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .help("Edit…").accessibilityLabel(Text("Edit Proxy"))
        }
        .padding(.vertical, 6)
        .contentShape(.rect)
    }

    /// Server (left out when the proxy is named after it), rules and mode.
    private var summary: String {
        let target = model.proxyTargetTitle(endpoint)
        return ([target == endpoint.name ? nil : target, model.ruleProfileTitle(endpoint.ruleProfile), endpoint.mode.title] as [String?])
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func rateText(_ bytes: Double) -> String {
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
