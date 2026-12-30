import SwiftUI
import V2MacCore

/// How the core reaches a server: live switching, TLS fragment, noise packets and DNS.
struct ConnectionSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("liveSwitch") private var liveSwitch = true
    @AppStorage("autoSelectServer") private var autoSelectServer = false
    @AppStorage("preferStableServers") private var preferStableServers = false
    @AppStorage("switchOnDelay") private var switchOnDelay = false
    @AppStorage("switchDelayMs") private var switchDelayMs = 1000
    @AppStorage("switchOnSlowSpeed") private var switchOnSlowSpeed = false
    @AppStorage("switchSpeedKBps") private var switchSpeedKBps = 100
    @AppStorage("switchSpeedMinutes") private var switchSpeedMinutes = 2
    @AppStorage("tunFailurePolicy") private var tunFailurePolicy = TunFailurePolicy.continueProxy.rawValue
    @AppStorage("killSwitch") private var killSwitch = false
    @AppStorage("killSwitchBlocksLAN") private var killSwitchBlocksLAN = false
    @AppStorage("detectSignIn") private var detectSignIn = true
    @AppStorage("allowInsecure") private var allowInsecure = false
    @AppStorage("checkExit") private var checkExit = true
    @AppStorage("menuBarCountry") private var menuBarCountry = true
    @AppStorage("menuBarSpeed") private var menuBarSpeed = false
    @AppStorage("fragmentEnabled") private var fragmentEnabled = false
    @AppStorage("fragmentPackets") private var fragmentPackets = FragmentSettings.Packets.tlsHello.rawValue
    @AppStorage("fragmentLength") private var fragmentLength = FragmentSettings.defaultLength
    @AppStorage("fragmentInterval") private var fragmentInterval = FragmentSettings.defaultInterval
    @AppStorage("noiseEnabled") private var noiseEnabled = false
    @AppStorage("noisePacket") private var noisePacket = NoiseSettings.defaultPacket
    @AppStorage("noiseDelay") private var noiseDelay = NoiseSettings.defaultDelay
    @AppStorage("dnsEnabled") private var dnsEnabled = false
    @AppStorage("dnsServers") private var dnsServers = DNSSettings.defaultServers.joined(separator: ", ")
    @AppStorage("dnsQueryStrategy") private var dnsQueryStrategy = DNSQueryStrategy.useIP.rawValue
    @AppStorage("dnsRejectPrivate") private var dnsRejectPrivate = false
    @AppStorage("dnsThroughProxy") private var dnsThroughProxy = false
    @AppStorage("dnsDirectServers") private var dnsDirectServers = ""
    @AppStorage("dnsFallbackServers") private var dnsFallbackServers = ""
    @AppStorage("dnsClientSubnet") private var dnsClientSubnet = ""
    @AppStorage("dnsHosts") private var dnsHosts = ""
    @AppStorage("blockSTUN") private var blockSTUN = false
    @AppStorage("upstreamEnabled") private var upstreamEnabled = false
    @AppStorage("upstreamKind") private var upstreamKind = UpstreamProxy.Kind.socks.rawValue
    @AppStorage("upstreamHost") private var upstreamHost = ""
    @AppStorage("upstreamPort") private var upstreamPort = 1080
    @AppStorage("upstreamUsername") private var upstreamUsername = ""
    @State private var upstreamPassword = ""
    @State private var upstreamPasswordError: String?
    @AppStorage("outboundInterface") private var outboundInterface = ""
    @State private var networks: [OutgoingNetwork] = []
    @State private var automaticName: String?
    @State private var pending: Task<Void, Never>?
    @State private var isTuning = false

    /// Everything here that needs a new core config.
    private var coreSettings: [String] {
        ["\(allowInsecure)", "\(fragmentEnabled)", fragmentPackets, fragmentLength, fragmentInterval,
         "\(noiseEnabled)", noisePacket, noiseDelay, "\(dnsEnabled)", dnsServers, dnsQueryStrategy,
         "\(dnsRejectPrivate)", "\(dnsThroughProxy)", dnsDirectServers, dnsFallbackServers, dnsClientSubnet, dnsHosts, "\(blockSTUN)",
         "\(upstreamEnabled)", upstreamKind, upstreamHost, "\(upstreamPort)", upstreamUsername]
    }

    var body: some View {
        Form {
            Section {
                Toggle("Automatically select a working server", isOn: $autoSelectServer)
                if autoSelectServer {
                    Toggle("Prefer stable servers", isOn: $preferStableServers)
                }
            } footer: {
                if autoSelectServer && preferStableServers {
                    note("Checks the connection every 30 seconds. When choosing a server, favors those with fewer failed HTTP checks, then compares delay and download speed. Only servers that respond now qualify.")
                } else {
                    note("Uses real HTTP response delay to choose the fastest server in the active group when connecting. Checks the running connection every 30 seconds and tries peers in group order after two failed responses. A server you pick stays selected while it responds. Switching can interrupt existing connections.")
                }
            }
            Section {
                Toggle("Switch when the delay is high", isOn: $switchOnDelay)
                if switchOnDelay {
                    numberField("Delay over", value: $switchDelayMs, unit: "ms", range: 100...10_000)
                }
                Toggle("Switch when the download is slow", isOn: $switchOnSlowSpeed)
                if switchOnSlowSpeed {
                    numberField("Speed under", value: $switchSpeedKBps, unit: "KB/s", range: 1...100_000)
                    Stepper("For \(switchSpeedMinutes) min", value: $switchSpeedMinutes, in: 1...30)
                }
            } header: {
                Text("Switch conditions")
            } footer: {
                note("Switch servers after two slow checks in a row or sustained slow downloads. Idle connections never count as slow. These conditions also apply to a server you picked yourself.")
            }
            .disabled(!autoSelectServer)
            Section {
                Picker("Outgoing network", selection: Binding(get: { outboundInterface }, set: { name in
                    model.connection.setOutboundInterface(name.isEmpty ? nil : name)
                })) {
                    if let automatic = networks.first(where: { $0.name == automaticName }) {
                        Text("Automatic: \(automatic.title)").tag("")
                    } else {
                        Text("Automatic").tag("")
                    }
                    Divider()
                    ForEach(networks) { network in
                        Text(verbatim: ([network.title] + network.details).joined(separator: " · ")).tag(network.name)
                    }
                    if !outboundInterface.isEmpty, !networks.contains(where: { $0.name == outboundInterface }) {
                        Text("\(NetworkInterfaces.describe(outboundInterface).title) (not connected)").tag(outboundInterface)
                    }
                }
                .flashTarget("network")
            } footer: {
                note("The network that connections to the server and direct traffic leave through, in TUN mode too. Automatic follows the network macOS uses. If the chosen network disconnects, V2Mac goes back to Automatic and lets you know. Delay tests use the same network.")
            }
            .task {
                // shortcut: polls while the tab is open; a path monitor would only save a few cheap calls.
                while !Task.isCancelled {
                    let ours = model.connection.tun.interfaceName
                    networks = NetworkInterfaces.outgoing(excluding: ours)
                    automaticName = NetworkInterfaces.primary(excluding: ours)
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            Section {
                Picker("If TUN fails", selection: $tunFailurePolicy) {
                    ForEach(TunFailurePolicy.allCases, id: \.rawValue) { policy in
                        Text(policy.title).tag(policy.rawValue)
                    }
                }
            } header: {
                Text("System tunnel")
            } footer: {
                note("Applies when administrator access is cancelled, the tunnel cannot start, or it stops. Stop connection also stops the local proxy. Direct traffic can resume when the tunnel disappears unless the kill switch is on.")
            }
            Section {
                Toggle("Kill switch", isOn: Binding(get: { killSwitch }, set: { on in model.connection.setKillSwitchEnabled(on) }))
                killSwitchState
            } footer: {
                note("While V2Mac is connected or reconnecting, this Mac can reach only the server, the local network and the network's name servers. Everything else is blocked, also when the connection drops or V2Mac stops unexpectedly, until you disconnect. Direct mode and bypassed regions cannot reach the internet while it is on. It needs administrator access once each time V2Mac opens.")
            }
            Section {
                Toggle("Block local network too", isOn: Binding(get: { killSwitchBlocksLAN }, set: { on in model.connection.setKillSwitchBlocksLAN(on) }))
            } footer: {
                note("Off: printers, file shares and other devices on your network stay reachable. On: only joining the network and the name servers stay reachable.")
            }
            Section {
                Toggle("Open Wi-Fi sign-in pages", isOn: $detectSignIn)
            } footer: {
                note("Hotels, airports and trains often show a page to sign in on first. When the network changes or nothing passes, V2Mac asks a page of Apple's, and one of Google's if that answer looks wrong, directly and not through the server. If the network answers with its own page, you can open it in a window that goes around the connection. The kill switch stays on and lets through only the addresses this needs.")
            }
            Section {
                Toggle("Switch servers without restarting", isOn: $liveSwitch)
            } footer: {
                note("Picking another server replaces it inside the running core, so the local port stays up. Full Xray configs always restart.")
            }
            Section {
                Toggle("Show where traffic comes out", isOn: $checkExit)
                if checkExit {
                    Toggle("Country badge on the menu bar icon", isOn: $menuBarCountry)
                }
            } footer: {
                note("After connecting, V2Mac asks a public service through the server for its address, city and country: ipwho.is, then ipinfo.io and Cloudflare if that does not answer. They see the server's address, not yours. No answer means traffic is not passing. Not done in Direct mode.")
            }
            Section {
                Toggle("Speed in the menu bar", isOn: $menuBarSpeed)
            } footer: {
                note("While connected, the upload and download rate sit next to the menu bar icon.")
            }
            Section {
                Toggle("Allow insecure servers", isOn: $allowInsecure)
            } footer: {
                note("For servers whose link says allowInsecure, usually ones with a self-signed certificate. V2Mac asks such a server for its certificate each time it connects and accepts that one without checking who issued it, so someone between you and the server could pose as it. Other servers are not affected.")
            }
            Section {
                Toggle("TLS fragment", isOn: $fragmentEnabled)
                if fragmentEnabled {
                    Picker("Split", selection: $fragmentPackets) {
                        Text("TLS hello").tag(FragmentSettings.Packets.tlsHello.rawValue)
                        Text("First packets").tag(FragmentSettings.Packets.firstPackets.rawValue)
                    }
                    rangeField("Piece size (bytes)", text: $fragmentLength, example: FragmentSettings.defaultLength)
                    rangeField("Pause (ms)", text: $fragmentInterval, example: FragmentSettings.defaultInterval)
                }
                LabeledContent("Not sure which values work here?") {
                    Button("Find Settings…") { isTuning = true }
                }
                Toggle("Noise packets", isOn: $noiseEnabled)
                if noiseEnabled {
                    rangeField("Packet size (bytes)", text: $noisePacket, example: NoiseSettings.defaultPacket)
                    rangeField("Pause (ms)", text: $noiseDelay, example: NoiseSettings.defaultDelay)
                }
            } header: {
                Text("Anti-filtering")
            } footer: {
                note("Fragment splits the start of each connection to the server; noise sends random packets ahead of UDP-based servers. They help on some networks and break connections on others, so turn them off if servers stop answering.")
            }
            Section {
                Toggle("Connect through an upstream proxy", isOn: $upstreamEnabled)
                    .flashTarget("upstreamProxy")
                if upstreamEnabled {
                    Picker("Type", selection: $upstreamKind) {
                        ForEach(UpstreamProxy.Kind.allCases) { Text(verbatim: $0.title).tag($0.rawValue) }
                    }
                    TextField("Address", text: $upstreamHost, prompt: Text(verbatim: "127.0.0.1"))
                    TextField("Port", value: $upstreamPort, format: .number.grouping(.never))
                    TextField("Username", text: $upstreamUsername, prompt: Text("Optional"))
                    SecureField("Password", text: $upstreamPassword, prompt: Text("Optional"))
                        .onChange(of: upstreamPassword) {
                            do {
                                try Prefs.setUpstreamPassword(upstreamPassword)
                                upstreamPasswordError = nil
                                restartSoon()
                            } catch { upstreamPasswordError = error.localizedDescription }
                        }
                    if let upstreamPasswordError { Text(upstreamPasswordError).font(.caption).foregroundStyle(.red) }
                    if Prefs.dialer.upstream == nil {
                        Text("Enter the proxy's address. Until then servers are reached without it.")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            } header: {
                Text("Upstream proxy")
            } footer: {
                note("Every connection to a server first goes through this proxy, for example a work network's proxy or another app's local one. Direct traffic does not use it. Tests use it too.")
            }
            Section {
                Toggle("Use custom DNS", isOn: $dnsEnabled)
                if dnsEnabled {
                    TextField("Servers", text: $dnsServers, axis: .vertical)
                        .lineLimit(1...4)
                    Picker("Addresses", selection: $dnsQueryStrategy) {
                        ForEach(DNSQueryStrategy.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Toggle("Ignore private-address answers", isOn: $dnsRejectPrivate)
                    Toggle("Always send queries through the server", isOn: $dnsThroughProxy)
                    TextField("Direct servers", text: $dnsDirectServers, prompt: Text("For domains that go direct"))
                    TextField("Fallback servers", text: $dnsFallbackServers, prompt: Text("When the servers above fail"))
                    TextField("Client subnet (ECS)", text: $dnsClientSubnet, prompt: Text("An IP address, e.g. 5.6.7.0"))
                    TextField("Hosts", text: $dnsHosts, prompt: Text("name = 1.2.3.4 or name = server:1.1.1.1"), axis: .vertical)
                        .lineLimit(2...6)
                        .flashTarget("dnsHosts")
                    let invalid = DNSHosts(parsing: dnsHosts).invalid
                    if !invalid.isEmpty {
                        note("Skipped: \(invalid.joined(separator: ", "))")
                    }
                }
            } header: {
                Text("DNS")
            } footer: {
                note("Separate servers with commas. They are used for routing decisions and for traffic that goes direct; traffic through a server is resolved by that server. A full Xray config with its own DNS keeps it. Ignoring private-address answers protects against poisoned lookups (names like .local and .lan keep theirs). Direct servers answer the domains your rules and regions send direct. Hosts: one per line; *.name covers subdomains.")
            }
            Section {
                Toggle("Block STUN (WebRTC)", isOn: $blockSTUN)
                    .flashTarget("blockSTUN")
            } header: {
                Text("Privacy")
            } footer: {
                note("Stops websites from learning this Mac's real address through WebRTC. It covers everything in TUN mode and UDP from apps using the proxy port. Video calls that rely on STUN may fail while it is on.")
            }
            ResetSettingsSection(tab: .connection) { upstreamPassword = Prefs.upstreamPassword }
        }
        .formStyle(.grouped)
        .animation(.default, value: fragmentEnabled)
        .animation(.default, value: switchOnDelay)
        .animation(.default, value: switchOnSlowSpeed)
        .animation(.default, value: checkExit)
        .onChange(of: detectSignIn) { model.signIn.check() }
        .onChange(of: checkExit) { model.connection.checkExit() }
        .onChange(of: autoSelectServer) { model.connection.autoSelectionChanged() }
        .onChange(of: tunFailurePolicy) { model.connection.tunFailurePolicyChanged() }
        .animation(.default, value: noiseEnabled)
        .animation(.default, value: dnsEnabled)
        .animation(.default, value: dnsHosts.isEmpty)
        .animation(.default, value: upstreamEnabled)
        .onAppear { upstreamPassword = Prefs.upstreamPassword }
        .onChange(of: SecretStore.shared.usesKeychain) { upstreamPassword = Prefs.upstreamPassword }
        .onChange(of: coreSettings) { restartSoon() }
        .sheet(isPresented: $isTuning) { FragmentTunerSheet() }
        #if DEBUG
        // `-debugFragmentTuner YES` opens the tuner, for `-debugWindowRequest connection`.
        .task { if UserDefaults.standard.bool(forKey: "debugFragmentTuner") { isTuning = true } }
        #endif
    }

    @ViewBuilder
    private var killSwitchState: some View {
        switch model.connection.killSwitch.state {
        case .off: EmptyView()
        case .arming: Text("Turning on…").font(.caption).foregroundStyle(.secondary)
        case .armed: Label("On: only the connection can reach the internet", systemImage: "lock.shield.fill").font(.caption).foregroundStyle(.green)
        case .failed(let message): Text(message).font(.caption).foregroundStyle(.red)
        case .leftOver: KillSwitchNotice(connection: model.connection)
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func numberField(_ title: LocalizedStringKey, value: Binding<Int>, unit: LocalizedStringKey, range: ClosedRange<Int>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = min(max($0, range.lowerBound), range.upperBound) }),
                          format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                Text(unit).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func rangeField(_ title: LocalizedStringKey, text: Binding<String>, example: String) -> some View {
        TextField(title, text: text, prompt: Text(example))
        if !RangeText.isValid(text.wrappedValue) {
            Text("Enter a number or a range such as \(example). Until then \(example) is used.")
                .font(.caption).foregroundStyle(.red)
        }
    }

    /// Typing fires many changes; restart once after they settle.
    private func restartSoon() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            model.connection.reconnectIfRunning()
        }
    }
}

extension OutgoingNetwork {
    /// "Wi-Fi (en0)", the kind in the app's language.
    var title: String {
        let kind = switch kind {
        case .wifi: String(localized: "Wi-Fi")
        case .ethernet: String(localized: "Ethernet")
        case .iPhone: String(localized: "iPhone or iPad")
        case .bluetooth: String(localized: "Bluetooth")
        case .bridge: String(localized: "Thunderbolt Bridge")
        case .vpn: String(localized: "VPN tunnel")
        case .other: String(localized: "Network")
        }
        return "\(kind) (\(name))"
    }

    /// The hardware's name, when it says more than the kind, and the addresses.
    var details: [String] {
        let model = hardware.flatMap { [.wifi, .bridge, .bluetooth].contains(kind) ? nil : $0 }
        return (model.map { [$0] } ?? []) + addresses
    }
}
