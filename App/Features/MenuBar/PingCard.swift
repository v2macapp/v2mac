import SwiftUI
import V2MacCore

/// Spec 10.5: pings a well-known server once a second, with a bar for each answer.
struct PingCard: View {
    let connection: ConnectionController

    private static let count = 30

    @AppStorage("pingTarget") private var address = PingTarget.wellKnown[0].address
    /// Changes with every start, so that the task restarts; nil while stopped.
    @State private var run: UUID?
    /// One entry per ping; nil got no reply.
    @State private var samples: [Double?] = []

    private var target: PingTarget { PingTarget.wellKnown.first { $0.address == address } ?? PingTarget.wellKnown[0] }
    private var replies: [Double] { samples.compactMap { $0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(run == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    .symbolEffect(.variableColor.iterative, isActive: run != nil)
                    .accessibilityHidden(true)
                picker
                Spacer(minLength: 4)
                reading
                Button(run == nil ? "Ping" : "Stop", systemImage: run == nil ? "play.circle.fill" : "stop.circle.fill") {
                    if run == nil { start() } else { run = nil }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .font(.title3)
                .contentTransition(.symbolEffect(.replace))
                .help(run == nil ? "Ping" : "Stop")
            }
            if !samples.isEmpty || run != nil {
                bars
                summary
            }
        }
        .font(.callout)
        .help("Pings go straight from this Mac, not through the server")
        .animation(.smooth(duration: 0.3), value: samples)
        .animation(.smooth(duration: 0.3), value: run)
        .task(id: run) { await ping() }
        #if DEBUG
        // `-debugPing YES`: starts with the panel, for snapshots.
        .onAppear { if UserDefaults.standard.bool(forKey: "debugPing") { start() } }
        #endif
    }

    private var picker: some View {
        Menu {
            ForEach(PingTarget.wellKnown) { item in
                Toggle(isOn: Binding(get: { item == target }, set: { _ in address = item.address; start() })) {
                    Text(verbatim: "\(item.name)  \(item.address)")
                }
            }
        } label: {
            Text(verbatim: "\(target.name)  \(target.address)")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Ping")
        .accessibilityValue(Text(verbatim: "\(target.name) \(target.address)"))
    }

    @ViewBuilder private var reading: some View {
        if let last = samples.last {
            if let last {
                Text("\(Int(last.rounded())) ms")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Self.color(last))
                    .contentTransition(.numericText(value: last))
                    .lineLimit(1)
                    .fixedSize()
            } else {
                Text("No reply").foregroundStyle(.red).lineLimit(1)
            }
        }
    }

    private var bars: some View {
        // Never scaled to less than 50 ms, so that a steady fast line does not look like a wild one.
        // Square root: one spike must not flatten the rest.
        let top = max(replies.max() ?? 0, 50)
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(0..<Self.count, id: \.self) { index in
                let sample = index < samples.count ? samples[index] : nil
                Capsule()
                    .fill(index >= samples.count ? AnyShapeStyle(.quaternary) : AnyShapeStyle((sample.map(Self.color) ?? .red).gradient))
                    .frame(height: sample.map { max(4, 30 * ($0 / top).squareRoot()) } ?? 4)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 30, alignment: .bottom)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var summary: some View {
        if !samples.isEmpty, replies.isEmpty, connection.killSwitch.isBlocking {
            Text("The kill switch blocks pings.").font(.caption).foregroundStyle(.orange)
        } else {
            HStack {
                if !replies.isEmpty { Text("Average \(Int((replies.reduce(0, +) / Double(replies.count)).rounded())) ms") }
                Spacer()
                if !samples.isEmpty { Text("Lost \(samples.count - replies.count) of \(samples.count)") }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(minHeight: 14)
        }
    }

    private static func color(_ ms: Double) -> Color {
        ms < 100 ? .green : (ms < 250 ? .orange : .red)
    }

    private func start() {
        samples = []
        run = UUID()
    }

    /// Ends by itself after `count` pings. A closed panel keeps its views, so a run started in it
    /// goes on to the end and is there when the panel opens again.
    private func ping() async {
        guard run != nil else { return }
        let address = target.address
        for _ in 0..<Self.count {
            let began = ContinuousClock.now
            // Offline there is no interface, and an unpinned ping would be answered by the TUN.
            var ms: Double?
            if let interface = connection.testInterface ?? NetworkInterfaces.primary() {
                ms = await ICMPPing.ping(address, interface: interface)
            }
            guard !Task.isCancelled else { return }
            samples.append(ms)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "debugPing") { print("[v2mac-debug] ping \(address) \(ms.map { "\($0) ms" } ?? "no reply")") }
            #endif
            try? await Task.sleep(until: began + .seconds(1))
            guard !Task.isCancelled else { return }
        }
        run = nil
    }
}
