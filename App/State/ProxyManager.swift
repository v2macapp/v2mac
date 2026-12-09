import Foundation
import Observation
import V2MacCore

/// The Proxy Manager (spec 12.13): saved local proxies, each with its own port, target and rules.
/// "Active server" proxies run inside the main core; pinned ones run their own core through
/// `ProxyServerService`.
@MainActor @Observable
final class ProxyManager {
    enum State: Equatable {
        case off
        /// An "Active server" proxy while the main connection is not running.
        case waiting
        case starting
        case running
        case failed(String)

        var isRunning: Bool { self == .running }
        var isFailed: Bool { if case .failed = self { true } else { false } }
    }

    private(set) var endpoints: [ProxyEndpoint] = Prefs.proxyEndpoints
    /// Bytes per second through each running proxy, by id.
    private(set) var rates: [UUID: TrafficRate] = [:]
    let processes: ProxyServerService

    /// How an "Active server" proxy is doing in the main core.
    @ObservationIgnored var inCoreState: @MainActor (ProxyEndpoint) -> State = { _ in .waiting }
    /// The main core's metrics port while it runs.
    @ObservationIgnored var inCoreMetrics: @MainActor () -> Int? = { nil }
    /// Restarts a running main connection, so it picks up its port proxies.
    @ObservationIgnored var restartMainCore: @MainActor () -> Void = {}
    /// The main connection's port, which a proxy must not take.
    @ObservationIgnored var mainPort: @MainActor () -> Int = { Prefs.inbound.port }
    /// Builds a pinned proxy's config: its servers, rules and the hosts the kill switch must let through.
    @ObservationIgnored var makeStandalone: @MainActor (ProxyEndpoint, RunOptions) async throws -> (config: JSONValue, hosts: [String]) = { _, _ in
        throw CoreError.startFailed("")
    }
    /// Reports a proxy that failed (spec 12.6).
    @ObservationIgnored var onFailure: @MainActor (ProxyEndpoint, String) -> Void = { _, _ in }
    @ObservationIgnored private var reported: Set<UUID> = []
    /// Proxies that could not start before a core was asked to run them, with the reason.
    private(set) var startFailures: [UUID: String] = [:]
    /// Proxies whose new password could not be saved: they stay off rather than run with the old one.
    @ObservationIgnored private var passwordWriteFailures: [UUID: String] = [:]
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var lastCounters: [UUID: TrafficSnapshot] = [:]

    init(processes: ProxyServerService) {
        self.processes = processes
    }

    func endpoint(id: UUID) -> ProxyEndpoint? { endpoints.first { $0.id == id } }

    func state(of endpoint: ProxyEndpoint) -> State {
        guard endpoint.enabled else { return .off }
        if let failure = startFailures[endpoint.id] { return .failed(failure) }
        guard endpoint.target.isPinned else { return inCoreState(endpoint) }
        guard let process = processes.processes[endpoint.id] else { return .off }
        switch process.state {
        case .running: return .running
        case .failed(let message): return .failed(message)
        case .stopped: return .off
        default: return .starting
        }
    }

    var running: [ProxyEndpoint] { endpoints.filter { state(of: $0).isRunning } }
    var anyFailed: Bool { endpoints.contains { state(of: $0).isFailed } }
    /// Proxies that are on: running, starting or waiting for the main connection.
    var activeCount: Int { endpoints.filter(\.enabled).count }

    /// The first enabled proxy pinned to this server, for its port badge in the server list.
    func pinned(to serverID: UUID) -> ProxyEndpoint? {
        endpoints.first { $0.enabled && $0.target == .server(serverID) }
    }

    /// "Active server" proxies as the main core runs them. One whose inbound cannot be made is left out.
    func portProxies(plan: (RoutingMode) -> RoutingPlan, rules: (UUID?) -> [Rule]) -> [PortProxy] {
        endpoints.filter { $0.enabled && !$0.target.isPinned }.compactMap { endpoint in
            guard let inbound = checkedInbound(endpoint) else { return nil }
            return PortProxy(tag: endpoint.tag, inbound: inbound, plan: plan(endpoint.mode),
                             rules: rules(endpoint.ruleProfile), unmatchedRoute: endpoint.unmatched)
        }
    }

    /// The proxy's listening settings. A LAN proxy with a username whose password cannot be read
    /// must not start: without it the port would be open to the whole network.
    func inbound(_ endpoint: ProxyEndpoint) throws -> InboundSettings {
        var password = ""
        if endpoint.allowLAN, !endpoint.username.isEmpty {
            password = try Prefs.proxyEndpointPasswords()[endpoint.passwordKey] ?? ""
            guard !password.isEmpty else { throw CoreError.startFailed(String(localized: "The proxy's password could not be read. Check Secret storage in General settings.")) }
        }
        return InboundSettings(port: endpoint.port, allowLAN: endpoint.allowLAN, username: endpoint.username, password: password)
    }

    /// `inbound`, or nil with the reason kept as the proxy's state.
    private func checkedInbound(_ endpoint: ProxyEndpoint) -> InboundSettings? {
        if let failure = passwordWriteFailures[endpoint.id] {
            startFailures[endpoint.id] = failure
            return nil
        }
        do {
            let inbound = try inbound(endpoint)
            if startFailures[endpoint.id] != nil { startFailures[endpoint.id] = nil }
            return inbound
        } catch {
            startFailures[endpoint.id] = error.localizedDescription
            return nil
        }
    }

    // MARK: Ports

    /// Why `port` cannot be used by `endpoint`; nil when it can.
    func portProblem(_ port: Int, for endpoint: ProxyEndpoint) -> String? {
        if !(1024...65535).contains(port) { return String(localized: "Choose a port from 1024 to 65535.") }
        if port == mainPort() { return String(localized: "This is the main proxy port.") }
        if endpoints.contains(where: { $0.id != endpoint.id && $0.port == port }) { return String(localized: "Another proxy uses this port.") }
        // Its own running proxy holds the port.
        let own = endpoints.first { $0.id == endpoint.id }.map { $0.port == port && state(of: $0) != .off } ?? false
        if !own, !PortUtil.isFree(port: port, host: endpoint.listenAddress) { return String(localized: "This port is in use.") }
        return nil
    }

    /// The next port from `first` no proxy, the main connection or another app uses.
    func nextFreePort(from first: Int = 20800, allowLAN: Bool = false) -> Int {
        let host = allowLAN ? "0.0.0.0" : "127.0.0.1"
        return ProxyEndpoint.nextFreePort(from: first, taken: Set(endpoints.map(\.port)).union([mainPort()]),
                                          isFree: { PortUtil.isFree(port: $0, host: host) }) ?? first
    }

    /// The ports `addPinned` would give `count` servers.
    func plannedPorts(count: Int, from first: Int, allowLAN: Bool) -> [Int] {
        var ports: [Int] = []
        var next = first
        while ports.count < count {
            let host = allowLAN ? "0.0.0.0" : "127.0.0.1"
            guard let port = ProxyEndpoint.nextFreePort(from: next, taken: Set(endpoints.map(\.port)).union([mainPort()]),
                                                        isFree: { PortUtil.isFree(port: $0, host: host) }) else { break }
            ports.append(port)
            next = port + 1
        }
        return ports
    }

    /// The Create Proxy Servers sheet (⇧⌘P): one pinned proxy per server, on consecutive free ports.
    /// A server that already has one keeps it.
    func addPinned(_ servers: [ActiveServer], firstPort: Int, allowLAN: Bool, username: String, password: String) {
        let servers = servers.filter { server in !endpoints.contains { $0.target == .server(server.id) } }
        for (server, port) in zip(servers, plannedPorts(count: servers.count, from: firstPort, allowLAN: allowLAN)) {
            save(ProxyEndpoint(name: server.name, port: port, allowLAN: allowLAN, username: allowLAN ? username : "",
                               target: .server(server.id), targetName: server.name), password: allowLAN ? password : nil)
        }
    }

    // MARK: Changes

    /// Adds or replaces `endpoint` and starts, restarts or stops what runs it.
    func save(_ endpoint: ProxyEndpoint, password: String?) {
        let old = self.endpoint(id: endpoint.id)
        if let password {
            do {
                try Prefs.setProxyEndpointPassword(password, for: endpoint)
                passwordWriteFailures[endpoint.id] = nil
            } catch {
                passwordWriteFailures[endpoint.id] = String(localized: "The proxy's password could not be saved. Check Secret storage in General settings.")
            }
        }
        if let index = endpoints.firstIndex(where: { $0.id == endpoint.id }) { endpoints[index] = endpoint } else { endpoints.append(endpoint) }
        persist()
        reported.remove(endpoint.id)
        // `checkedInbound` sets it again when the proxy still cannot start.
        startFailures[endpoint.id] = nil
        apply(old: old, new: endpoint)
    }

    func setEnabled(_ id: UUID, _ on: Bool) {
        guard var endpoint = endpoint(id: id), endpoint.enabled != on else { return }
        endpoint.enabled = on
        save(endpoint, password: nil)
    }

    func remove(_ id: UUID) {
        guard let endpoint = endpoint(id: id) else { return }
        endpoints.removeAll { $0.id == id }
        persist()
        startFailures[id] = nil
        passwordWriteFailures[id] = nil
        try? Prefs.setProxyEndpointPassword("", for: endpoint)
        apply(old: endpoint, new: nil)
    }

    /// Turns every proxy off.
    func stopAll() {
        let on = endpoints.filter(\.enabled)
        for i in endpoints.indices { endpoints[i].enabled = false }
        persist()
        for endpoint in on where endpoint.target.isPinned { processes.stop(endpoint.id) }
        if on.contains(where: { !$0.target.isPinned }) { restartMainCore() }
    }

    func startAll() {
        let off = endpoints.filter { !$0.enabled }
        guard !off.isEmpty else { return }
        for i in endpoints.indices { endpoints[i].enabled = true }
        persist()
        for endpoint in endpoints where off.contains(where: { $0.id == endpoint.id }) && endpoint.target.isPinned { startStandalone(endpoint) }
        if off.contains(where: { !$0.target.isPinned }) { restartMainCore() }
        startStats()
    }

    /// At launch: starts the pinned proxies that were on. "Active server" ones start with the main connection.
    func restore() {
        for endpoint in endpoints where endpoint.enabled && endpoint.target.isPinned { startStandalone(endpoint) }
        startStats()
    }

    /// Pinned proxies whose server or group changed restart; called after the server list changes.
    func restartPinned(where affected: (ProxyEndpoint) -> Bool) {
        for endpoint in endpoints where endpoint.enabled && endpoint.target.isPinned && affected(endpoint) { startStandalone(endpoint) }
    }

    private func apply(old: ProxyEndpoint?, new: ProxyEndpoint?) {
        let wasInCore = old.map { $0.enabled && !$0.target.isPinned } ?? false
        let isInCore = new.map { $0.enabled && !$0.target.isPinned } ?? false
        if let old, old.target.isPinned, new?.enabled != true || new?.target.isPinned != true { processes.stop(old.id) }
        if let new, new.enabled, new.target.isPinned { startStandalone(new) }
        if wasInCore || isInCore { restartMainCore() }
        startStats()
    }

    private func startStandalone(_ endpoint: ProxyEndpoint) {
        guard let inbound = checkedInbound(endpoint) else { processes.stop(endpoint.id); return }
        processes.start(id: endpoint.id, name: endpoint.name, inbound: inbound) { [weak self] options in
            guard let self else { throw CancellationError() }
            return try await makeStandalone(endpoint, options)
        }
    }

    private func persist() { Prefs.proxyEndpoints = endpoints }

    // MARK: Stats

    private func startStats() {
        guard statsTask == nil, endpoints.contains(where: \.enabled) else { return }
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, endpoints.contains(where: \.enabled) else { break }
                await poll()
                try? await Task.sleep(for: .seconds(2))
            }
            self?.statsTask = nil
        }
    }

    private func poll() async {
        var next: [UUID: TrafficRate] = [:]
        var counters: [UUID: TrafficSnapshot] = [:]
        for endpoint in endpoints {
            let state = state(of: endpoint)
            if case .failed(let message) = state, reported.insert(endpoint.id).inserted { onFailure(endpoint, message) }
            guard state.isRunning else { continue }
            let client: StatsClient? = if endpoint.target.isPinned {
                processes.processes[endpoint.id]?.metricsPort.map { StatsClient(port: $0, inboundTags: ConfigBuilder.portInboundTags) }
            } else {
                inCoreMetrics().map { StatsClient(port: $0, inboundTags: [endpoint.tag]) }
            }
            guard let client, let snapshot = try? await client.snapshot() else { continue }
            counters[endpoint.id] = snapshot
            if let last = lastCounters[endpoint.id], snapshot.uplink >= last.uplink, snapshot.downlink >= last.downlink {
                next[endpoint.id] = snapshot.rate(since: last)
            }
        }
        lastCounters = counters
        if next != rates { rates = next }
    }
}
