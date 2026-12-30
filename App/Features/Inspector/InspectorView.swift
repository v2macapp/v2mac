import CoreImage.CIFilterBuiltins
import SwiftData
import SwiftUI
import V2MacCore

struct InspectorView: View {
    @Environment(AppModel.self) private var model
    let profile: Profile?
    @State private var showQR = false
    @State private var showsMore = false
    /// Worked out when the server changes: it means parsing the server's whole config.
    @State private var details: (id: UUID, rows: [Detail])?

    private struct Detail: Identifiable {
        let title: String
        let value: String
        var id: String { title }
    }

    // SwiftUI can redraw the inspector before the selection stops referring to a deleted profile.
    private var liveProfile: Profile? {
        guard let profile, !profile.isDeleted, profile.modelContext != nil else { return nil }
        return profile
    }

    var body: some View {
        let profile = liveProfile
        Group {
            if let profile {
                let isActive = model.connection.activeServer?.id == profile.id
                Form {
                    Section {
                        header(profile, isActive: isActive)
                    }

                    if isActive, model.connection.phase == .connected {
                        Section("Live") { InspectorLive(connection: model.connection) }
                    }

                    Section("Performance") {
                        InspectorPerformance(profile: profile)
                    }

                    Section("Connection") {
                        LabeledContent("Type") { TypeTags(summary: profile.typeSummary) }
                        if !profile.address.isEmpty { InspectorAddress(address: "\(profile.address):\(profile.port)") }
                        if let details, details.id == profile.id, !details.rows.isEmpty {
                            DisclosureGroup("More", isExpanded: $showsMore) {
                                ForEach(details.rows) { row in
                                    LabeledContent(row.title) { Text(row.value).textSelection(.enabled) }
                                }
                            }
                        }
                    }

                    if !profile.warnings.isEmpty {
                        Section("Warnings") {
                            ForEach(profile.warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                ContentUnavailableView("No Selection", systemImage: "sidebar.right", description: Text("Select a server to see its details."))
            }
        }
        .animation(.smooth(duration: 0.2), value: profile == nil)
        .task(id: profile?.id) { details = liveProfile.map { ($0.id, Self.details(of: $0)) } }
    }

    /// Who the server is, the one main action, then the smaller ones as a row of round buttons.
    private func header(_ profile: Profile, isActive: Bool) -> some View {
        let name = ServerName(profile.name)
        let isManual = profile.group?.isManual == true
        return VStack(spacing: 10) {
            Text(name.flag ?? "🌐").font(.system(size: 44)).accessibilityHidden(true)
            Text(name.title).font(.title3.bold()).multilineTextAlignment(.center).textSelection(.enabled)
            if let group = profile.group { GroupTag(name: group.displayName, color: group.tint) }

            Button(isActive ? "Active Server" : "Connect", systemImage: isActive ? "checkmark.circle.fill" : "power") {
                model.activate(profile)
            }
            .prominentButtonStyle()
            .controlSize(.large)
            .disabled(isActive)
            .contentTransition(.symbolEffect(.replace))
            .animation(.snappy, value: isActive)
            .padding(.top, 4)

            HStack(spacing: 12) {
                Button(profile.isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: profile.isFavorite ? "star.fill" : "star") {
                    model.setFavorite([profile.id], !profile.isFavorite)
                }
                .contentTransition(.symbolEffect(.replace))
                .help(profile.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                CopyButton("Copy Share Link", systemImage: "link", ownerReason: OwnerCheck.shareLinkReason) { profile.originalLink ?? "" }
                    .disabled(profile.originalLink == nil)
                    .help("Copy share link")
                Button("QR Code", systemImage: "qrcode") { Task { showQR = await OwnerCheck.confirm(OwnerCheck.shareLinkReason) } }
                    .disabled(profile.originalLink == nil)
                    .help("Show QR code")
                    .popover(isPresented: $showQR, arrowEdge: .bottom) {
                        QRPopover(name: profile.name, link: profile.originalLink ?? "")
                    }
                Button(isManual ? "Edit…" : "Edit a Copy…", systemImage: "pencil") {
                    model.editServer(profile.id)
                }
                .help(isManual ? "Change this server's details" : "Change the details in a copy saved in Custom Configs")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    /// What the table's Type column leaves out.
    private static func details(of profile: Profile) -> [Detail] {
        var rows = [Detail(title: String(localized: "Protocol"), value: profile.protocolName)]
        if !profile.transport.isEmpty { rows.append(Detail(title: String(localized: "Transport"), value: profile.transport)) }
        if !profile.security.isEmpty { rows.append(Detail(title: String(localized: "Security"), value: profile.security)) }
        let config = profile.config
        let stream = config?["streamSettings"]
        let sni = stream?["tlsSettings"]?["serverName"]?.stringValue
            ?? stream?["realitySettings"]?["serverName"]?.stringValue
            ?? stream?["wsSettings"]?["host"]?.stringValue
        if let sni, !sni.isEmpty { rows.append(Detail(title: String(localized: "SNI / Host"), value: sni)) }
        let fingerprint = stream?["tlsSettings"]?["fingerprint"]?.stringValue
            ?? stream?["realitySettings"]?["fingerprint"]?.stringValue
        if let fingerprint, !fingerprint.isEmpty { rows.append(Detail(title: String(localized: "Fingerprint"), value: fingerprint)) }
        let settings = config?["settings"]
        let flow = settings?["vnext"]?[0]?["users"]?[0]?["flow"]?.stringValue ?? settings?["flow"]?.stringValue
        if let flow, !flow.isEmpty { rows.append(Detail(title: String(localized: "Flow"), value: flow)) }
        return rows
    }
}

/// Where the active server's traffic comes out, and how much is passing. On its own so that the
/// once-a-second rates do not re-evaluate the whole inspector.
private struct InspectorLive: View {
    let connection: ConnectionController

    var body: some View {
        switch connection.exit {
        case .known(let exit):
            LabeledContent {
                Text(exit.ip).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            } label: {
                Text(verbatim: (exit.flag.map { $0 + " " } ?? "") + (exit.place() ?? String(localized: "Unknown place")))
            }
        case .failed:
            Label("Exit lookup unavailable", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .checking:
            Text("Checking where traffic comes out…").foregroundStyle(.secondary)
        case .unknown:
            EmptyView()
        }
        VStack(alignment: .leading, spacing: 6) {
            TrafficSparkline(samples: connection.rateHistory).frame(height: 36)
            HStack(spacing: 14) {
                Label { ProxyOfTotal(proxy: Format.rate(connection.proxyDownRate), total: Format.rate(connection.downRate)) } icon: { Image(systemName: "arrow.down") }
                Label { ProxyOfTotal(proxy: Format.rate(connection.proxyUpRate), total: Format.rate(connection.upRate)) } icon: { Image(systemName: "arrow.up") }
            }
            .font(.caption.monospacedDigit())
            // No rolling digits: they change every second, and the transition blurs text on the CPU.
            .foregroundStyle(.secondary)
        }
    }
}

/// The last test's results in the table's own colours, and a way to test this server again.
private struct InspectorPerformance: View {
    @Environment(AppModel.self) private var model
    let profile: Profile

    var body: some View {
        if !profile.isDeleted, profile.modelContext != nil { content }
    }

    @ViewBuilder private var content: some View {
        let row = ServerRow(profile)
        let isTesting = model.latency.testingIDs.contains(profile.id)
        LabeledContent("Delay") {
            VStack(alignment: .trailing, spacing: 1) {
                DelayText(row: row, isTesting: isTesting)
                if profile.delayState == .ok, let tested = profile.delayTestedAt {
                    Text(tested.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        let isSpeedTesting = model.latency.speedTestingIDs.contains(profile.id)
        if isSpeedTesting || (profile.speedBps ?? 0) > 0 {
            let live = model.latency.liveSpeed
            LabeledContent("Speed") {
                SpeedText(row: row, isTesting: isSpeedTesting, live: live?.id == profile.id ? live : nil)
            }
        }
        // Another test may be running: this one is queued after it.
        Button(isTesting ? "Testing…" : "Test Now", systemImage: "speedometer") { model.testReal([profile.id]) }
            .disabled(isTesting)
            .frame(maxWidth: .infinity)
        DisclosureGroup("Reliability history") {
            let history = profile.history
            if !history.delays.isEmpty {
                LabeledContent("HTTP failures") {
                    Text("\(history.failures) / \(history.delays.count)")
                }
                if let ms = history.meanDelay {
                    LabeledContent("Average delay") { Text("\(ms) ms") }
                }
                // The last twenty checks in time order, latest on the right.
                HStack(alignment: .bottom, spacing: 3) {
                    let peak = max(history.delays.compactMap { $0 }.max() ?? 0, 50)
                    ForEach(0..<20, id: \.self) { index in
                        let delay = index < history.delays.count ? history.delays[index] : nil
                        Capsule()
                            .fill(index >= history.delays.count ? Color.secondary.opacity(0.15) : delay == nil ? Color.red : Color.accentColor)
                            .frame(height: max(3, 24 * CGFloat(delay ?? 0) / CGFloat(peak)))
                    }
                }
                .accessibilityHidden(true)
            }
            if let speed = history.meanSpeed {
                LabeledContent("Average download", value: Format.rate(speed))
            }
            if let loss = history.packetLoss {
                LabeledContent("ICMP packet loss") { Text(loss, format: .percent) }
            }
            Text("Up to 20 HTTP checks, 5 speed tests and 5 ping tests, stored on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
            if profile.kind == .outbound, !profile.address.isEmpty, profile.chainHopID == nil {
                ServerPingTest(id: profile.id, host: profile.address, fingerprint: profile.fingerprint)
                    .id(profile.id)
            }
        }
    }
}

private struct ServerPingTest: View {
    @Environment(AppModel.self) private var model
    @AppStorage("killSwitch") private var killSwitch = false
    @AppStorage("upstreamEnabled") private var upstream = false
    @State private var testing = false
    @State private var failed = false
    let id: UUID
    let host: String
    let fingerprint: String

    private var allowed: Bool { !killSwitch && !upstream && model.connection.killSwitch.state == .off }

    var body: some View {
        if allowed {
            Button(testing ? "Stop" : "Test Packet Loss", systemImage: testing ? "stop.circle" : "waveform.path.ecg") {
                testing.toggle()
            }
            .task(id: testing) { if testing { await run() } }
            .onDisappear { testing = false }
            Text("Sends 10 IPv4 pings directly from this Mac. Some servers block pings.")
                .font(.caption).foregroundStyle(.secondary)
            if failed { Text("Could not complete the IPv4 ping test.").font(.caption).foregroundStyle(.orange) }
        }
    }

    private func run() async {
        failed = false
        defer { if !Task.isCancelled { testing = false } }
        guard allowed, let interface = model.connection.testInterface ?? NetworkInterfaces.primary(),
              let address = await KillSwitch.addresses(of: [host]).first(where: { !$0.contains(":") }) else {
            failed = true
            return
        }
        var missed = 0
        for _ in 0..<ServerHistory.pingsPerTest {
            guard !Task.isCancelled, allowed, let profile = model.profile(id: id),
                  profile.fingerprint == fingerprint, profile.chainHopID == nil else { return }
            let start = ContinuousClock.now
            if await ICMPPing.ping(address, interface: interface, timeout: 1) == nil { missed += 1 }
            try? await Task.sleep(until: start + .seconds(1))
        }
        guard !Task.isCancelled, allowed else { return }
        do { try await model.latency.store.recordPacketLoss(id: id, fingerprint: fingerprint, missed: missed) }
        catch { failed = true }
    }
}

/// The address in a fixed-width face, with a copy button that shows while the pointer is over the row.
private struct InspectorAddress: View {
    let address: String
    @State private var hovering = false

    var body: some View {
        LabeledContent("Address") {
            HStack(spacing: 6) {
                CopyButton("Copy address") { address }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .opacity(hovering ? 1 : 0)
                    .help("Copy address")
                Text(address).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Share link as a QR code, for scanning with another device.
private struct QRPopover: View {
    let name: String
    let link: String

    var body: some View {
        VStack(spacing: 10) {
            if let image = Self.image(for: link) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 240, height: 240)
                    .padding(8)
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("QR code for \(name)")
            } else {
                ContentUnavailableView("Link Too Long", systemImage: "qrcode",
                                       description: Text("This link does not fit in a QR code."))
            }
            Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(14)
        .frame(width: 280)
    }

    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
