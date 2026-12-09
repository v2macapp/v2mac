import Foundation
import Observation
import V2MacCore

/// The Proxy Manager's pinned proxies (spec 12.13): each runs its own core on its own port, apart
/// from the main connection, and ends when it is stopped or V2Mac quits.
@MainActor @Observable
final class ProxyServerService {
    struct Process: Identifiable {
        /// The proxy's `ProxyEndpoint` id.
        let id: UUID
        let port: Int
        var state: CoreState = .starting
        var metricsPort: Int?
    }

    private(set) var processes: [UUID: Process] = [:]
    @ObservationIgnored private var runners: [UUID: CoreRunner] = [:]
    @ObservationIgnored private let logs: LogStore
    /// The network the cores dial out on: the chosen interface, or the physical one in TUN mode.
    @ObservationIgnored var outboundInterface: @MainActor () -> String? = { nil }
    /// Lets the servers through the kill switch before their cores start (spec 9.8).
    @ObservationIgnored var beforeStarting: @MainActor (_ hosts: [String]) async -> Void = { _ in }
    /// Each connection a proxy's core accepts, for the Connections window (spec 12.10).
    @ObservationIgnored var onAccess: @MainActor (_ id: UUID, _ seen: SeenConnection) -> Void = { _, _ in }
    /// Each running core's routing section, so the Connections window can name the rule that matched.
    @ObservationIgnored private(set) var routings: [UUID: JSONValue] = [:]

    init(logs: LogStore) { self.logs = logs }

    /// Starts a core for `id` on `inbound`; `make` builds its config from the run options and names
    /// the hosts it dials. A running one is stopped first.
    func start(id: UUID, name: String, inbound: InboundSettings,
               make: @escaping @MainActor (RunOptions) async throws -> (config: JSONValue, hosts: [String])) {
        stop(id)
        processes[id] = Process(id: id, port: inbound.port)
        let runner = CoreRunner(executable: AppPaths.coreExecutable, assetDirectory: AppPaths.assetsDirectory,
                                runDirectory: AppPaths.runDirectory.appendingPathComponent("proxy-\(inbound.port)", isDirectory: true))
        runners[id] = runner
        let tag = "[v2mac] Proxy :\(inbound.port) (\(name))"
        Task { [weak self, logs] in
            for await line in runner.logs {
                if let seen = SeenConnection(line: line) { self?.onAccess(id, seen) }
                // Access lines stay out of the log unless the user asked for them, as the main core's.
                if !Prefs.logConnections, line.contains(" from "), line.contains(" accepted ") || line.contains(" rejected ") { continue }
                logs.append("\(tag) \(line)")
            }
        }
        Task { [weak self] in
            for await state in runner.states where self?.runners[id] === runner { self?.processes[id]?.state = state }
        }
        Task {
            do {
                let metrics = try PortUtil.freePort()
                let run = RunOptions(inbound: inbound, logLevel: .warning, logConnections: true, metricsPort: metrics,
                                     dialer: Prefs.dialer, dns: Prefs.dns, outboundInterface: outboundInterface())
                let made = try await make(run)
                await beforeStarting(made.hosts + Prefs.dialer.hosts)
                guard runners[id] === runner else { return }
                processes[id]?.metricsPort = metrics
                routings[id] = made.config["routing"] ?? [:]
                try await runner.start(config: made.config, readyPort: inbound.port, listenHost: inbound.listenAddress)
                logs.append("\(tag) started")
            } catch {
                logs.append("\(tag) failed: \(error.localizedDescription)")
                if runners[id] === runner { processes[id]?.state = .failed(error.localizedDescription) }
            }
        }
    }

    func stop(_ id: UUID) {
        processes[id] = nil
        routings[id] = nil
        if let runner = runners.removeValue(forKey: id) { Task { await runner.stop() } }
    }

    /// On quit: waits until every core has stopped.
    func stopAll() async {
        let all = runners.values
        processes = [:]
        routings = [:]
        runners = [:]
        for runner in all { await runner.stop() }
    }
}
