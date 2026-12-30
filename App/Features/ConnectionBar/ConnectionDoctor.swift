import SwiftUI
import V2MacCore

struct ConnectionDoctor: View {
    static let windowID = "connectionDoctor"

    static func open(_ action: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        action(id: windowID)
        NSApp.activate()
    }

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    private let helper = PrivilegedHelperService.shared
    private var connection: ConnectionController { model.connection }
    @State private var run: UUID?
    @State private var listening: Bool?
    @State private var response: LatencyOutcome?
    @State private var dns: Bool?
    @State private var retrying = false

    private var canProbe: Bool { connection.phase == .connected && connection.routingMode != .direct }

    var body: some View {
        Form {
            Section {
                LabeledContent("Xray Core") { Text(coreTitle) }
                LabeledContent("Local proxy") {
                    Text(connection.localAddress).monospacedDigit()
                    if let listening { verdict(listening) }
                }
                LabeledContent("System Proxy") {
                    if !connection.systemProxy.isEnabled { Text("Off") }
                    else { verdict(connection.systemProxy.status == .ours) }
                }
                LabeledContent("TUN Mode") { Text(connection.tun.statusNote ?? String(localized: "Off")) }
                LabeledContent("Kill switch") { firewall }
                if let message = connection.tun.failureMessage ?? connection.systemProxy.failure {
                    Text(message).foregroundStyle(.orange)
                }
                if helper.status == .unavailable {
                    LabeledContent("Privileged helper") {
                        Button("Retry Helper") {
                            retrying = true
                            Task {
                                _ = await helper.retry()
                                retrying = false
                            }
                        }.disabled(retrying)
                    }
                    if let error = helper.errorMessage { Text(error).foregroundStyle(.orange) }
                }
            } header: {
                Label(connection.displayStatus.title, systemImage: "stethoscope").font(.headline)
            }
            Section {
                LabeledContent("HTTP response") {
                    switch response {
                    case .ok(let ms): Text("\(ms) ms").monospacedDigit()
                    case .timeout: Text("No response through the running proxy").foregroundStyle(.orange)
                    case .invalid(let message): Text(message).foregroundStyle(.orange)
                    case nil: Text("—")
                    }
                }
                LabeledContent("DNS over HTTPS") {
                    if let dns { verdict(dns) } else { Text("—") }
                }
                LabeledContent("Exit address") {
                    switch connection.exit {
                    case .known(let info): Text(verbatim: [info.ip, info.place()].compactMap { $0 }.joined(separator: " · "))
                    case .failed: Text("Exit lookup unavailable").foregroundStyle(.orange)
                    case .checking: Text("Checking where traffic comes out…")
                    case .unknown: Text("—")
                    }
                }
                HStack {
                    if run != nil { ProgressView().controlSize(.small) }
                    Button("Test through proxy") { run = UUID() }
                        .disabled(!canProbe || run != nil)
                    if connection.exit == .failed && Prefs.checkExit {
                        Button("Retry exit lookup") { connection.checkExit() }.disabled(!canProbe)
                    }
                }
            } footer: {
                Text("Tests the configured latency URL and Cloudflare DNS (example.com) through the local proxy. Your routing rules apply. Tests are off in Direct mode.")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 410, minHeight: 340)
        .safeAreaInset(edge: .bottom) {
            HStack {
                if connection.portConflict == nil { Button("Show Logs") { model.openLogs(openWindow) } }
                Button("Settings") { model.openSettings(openSettings, tab: .connection) }
                Spacer()
                if model.signIn.state == .needed {
                    Button("Sign In…") { model.openSignIn(openWindow) }
                } else if connection.portConflict != nil {
                    FailureActions(connection: connection) { model.openLogs(openWindow) }
                } else if connection.tun.isEnabled && connection.tun.failureMessage != nil {
                    Button("Retry TUN") { connection.connectActive() }.disabled(connection.activeServer == nil)
                } else if case .failed = connection.phase {
                    Button("Try Again") { connection.connectActive() }.disabled(connection.activeServer == nil)
                }
            }.padding()
        }
        .onAppear { helper.refresh(); reset() }
        .onChange(of: connection.phase) { reset() }
        .onChange(of: connection.activeServer?.id) { reset() }
        .onChange(of: connection.port) { reset() }
        .onChange(of: connection.routingMode) { reset() }
        .onDisappear { run = nil }
        .task(id: connection.port) {
            while !Task.isCancelled {
                connection.systemProxy.refresh(port: connection.port)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: run) { if let run, canProbe { await probe(run) } }
    }

    private func reset() {
        run = nil
        response = nil
        dns = nil
        listening = connection.isRunning ? PortUtil.canConnect(port: connection.port) : nil
    }

    private func probe(_ id: UUID) async {
        response = nil
        dns = nil
        let port = connection.port
        listening = PortUtil.canConnect(port: port)
        guard listening == true else { run = nil; return }
        let route = FetchRoute.localProxy(port: port)
        let options = Prefs.latencyOptions
        async let lookup = ProxyHealthProbe.checkDNS(route: route, timeout: options.timeout)
        let outcome = await ProxyHealthProbe.measure(route: route, url: options.url, timeout: options.timeout)
        let answer = await lookup
        guard !Task.isCancelled, id == run, canProbe else { return }
        response = outcome
        dns = answer
        run = nil
    }

    private var coreTitle: String {
        switch connection.coreState {
        case .running: String(localized: "Running")
        case .starting: String(localized: "Connecting…")
        case .stopping, .stopped: String(localized: "Off")
        case .failed(let message): message
        }
    }

    @ViewBuilder private var firewall: some View {
        switch connection.killSwitch.state {
        case .off: Text("Off")
        case .arming: Text("Starting…")
        case .armed: Text("On")
        case .leftOver: KillSwitchNotice(connection: connection)
        case .failed(let message): Text(message).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func verdict(_ success: Bool) -> some View {
        if success { Label("OK", systemImage: "checkmark.circle").foregroundStyle(.green) }
        else { Label("Failed", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
    }
}
