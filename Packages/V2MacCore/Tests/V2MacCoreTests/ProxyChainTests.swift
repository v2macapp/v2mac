import Foundation
import Testing
@testable import V2MacCore

@Suite struct ProxyChainTests {
    func server() throws -> JSONValue { try ShareLinkParser.parse(Fixtures.vlessWS).config }
    func hop() throws -> JSONValue { try ShareLinkParser.parse(Fixtures.trojanPlain).config }

    @Test func serverDialsThroughTheHop() throws {
        let c = ProxyChain.config(server: try server(), hop: try hop())
        let outbounds = c["outbounds"]?.arrayValue ?? []
        #expect(outbounds.count == 2)
        #expect(outbounds[0]["tag"] == "proxy" && outbounds[0]["streamSettings"]?["sockopt"]?["dialerProxy"] == "chain-hop")
        #expect(outbounds[0]["streamSettings"]?["network"] == (try server())["streamSettings"]?["network"])
        #expect(outbounds[1]["tag"] == "chain-hop" && outbounds[1]["protocol"] == "trojan")
    }

    @Test func theHopGetsTheDialerAndRoutingUsesTheServer() throws {
        let chained = ProxyChain.config(server: try server(), hop: try hop())
        let dialer = DialerSettings(fragment: FragmentSettings())
        let c = try ConfigBuilder.buildCustom(config: chained, options: RunOptions(metricsPort: 1, dialer: dialer), routing: .global)
        let outbounds = c["outbounds"]?.arrayValue ?? []
        #expect(outbounds.first { $0["tag"] == "chain-hop" }?["streamSettings"]?["sockopt"]?["dialerProxy"] == "v2mac-dialer")
        #expect(outbounds.first { $0["tag"] == "proxy" }?["streamSettings"]?["sockopt"]?["dialerProxy"] == "chain-hop")
        #expect(KillSwitch.hosts(in: chained, kind: .custom).count == 2)
        // As a Via server, the hop comes along under the Via prefix.
        let via = ConfigBuilder.viaOutbounds(ViaServer(config: chained, kind: .custom), tag: "via-s0-m0", hopPrefix: "via-hop-0-0-", options: RunOptions(metricsPort: 1))
        #expect(via.map { $0["tag"]?.stringValue } == ["via-s0-m0", "via-hop-0-0-chain-hop"])
        #expect(via[0]["streamSettings"]?["sockopt"]?["dialerProxy"] == "via-hop-0-0-chain-hop")
    }

    @Test func aMissingHopStopsTraffic() throws {
        let c = ProxyChain.config(server: try server(), hop: ProxyChain.missingHop)
        #expect(c["outbounds"]?[1]?["protocol"] == "blackhole")
        #expect(c["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"] == "chain-hop")
    }

    @Test func passesXrayTest() throws {
        guard TestSupport.coreAvailable else { return }
        let chained = ProxyChain.config(server: try server(), hop: try hop())
        let config = try ConfigBuilder.buildCustom(config: chained, options: RunOptions(metricsPort: try PortUtil.freePort()), routing: .global)
        let dir = try TestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try config.data().write(to: file)
        let out = TestSupport.run(TestSupport.xray.path, ["run", "-test", "-c", file.path])
        #expect(out.contains("Configuration OK"), Comment(rawValue: out))
    }
}

@Suite(.tags(.integration), .serialized, .enabled(if: TestSupport.coreAvailable))
struct ProxyChainIntegrationTests {
    /// A plain SOCKS server (`socks` in, `freedom` out) with its own traffic counters.
    func socksCore(port: Int, metrics: Int) -> JSONValue {
        [
            "log": ["loglevel": "none"],
            "stats": [:],
            "policy": ConfigBuilder.statsPolicy,
            "metrics": ConfigBuilder.metricsSection(port: metrics),
            "inbounds": [["tag": "in", "listen": "127.0.0.1", "port": .number(Double(port)), "protocol": "socks", "settings": ["auth": "noauth"]]],
            "outbounds": [["tag": "out", "protocol": "freedom"]],
        ]
    }

    @Test func trafficPassesTheHopThenTheServer() async throws {
        let site = try await TestHTTPServer.start { _ in .init(body: Data("chained".utf8)) }
        defer { site.stop() }
        let hopPort = try PortUtil.freePort(), hopMetrics = try PortUtil.freePort()
        let serverPort = try PortUtil.freePort(), serverMetrics = try PortUtil.freePort()
        var runners: [CoreRunner] = []
        for (port, metrics) in [(hopPort, hopMetrics), (serverPort, serverMetrics)] {
            let dir = try TestSupport.makeTempDirectory()
            let runner = CoreRunner(executable: TestSupport.xray, assetDirectory: TestSupport.vendorCore, runDirectory: dir)
            try await runner.start(config: socksCore(port: port, metrics: metrics), readyPort: port)
            runners.append(runner)
        }
        func socks(_ port: Int) -> JSONValue { ["protocol": "socks", "settings": ["address": "127.0.0.1", "port": .number(Double(port))]] }
        let options = RunOptions(inbound: InboundSettings(port: try PortUtil.freePort()), metricsPort: try PortUtil.freePort())
        let config = try ConfigBuilder.buildCustom(config: ProxyChain.config(server: socks(serverPort), hop: socks(hopPort)), options: options)
        let dir = try TestSupport.makeTempDirectory()
        let main = CoreRunner(executable: TestSupport.xray, assetDirectory: TestSupport.vendorCore, runDirectory: dir)
        try await main.start(config: config, readyPort: options.inbound.port)
        runners.append(main)

        let body = TestSupport.run("/usr/bin/curl", ["-s", "--noproxy", "", "--max-time", "10", "--socks5", "127.0.0.1:\(options.inbound.port)", "http://127.0.0.1:\(site.port)/"])
        #expect(body == "chained")
        // Counters are added when a connection closes.
        try await Task.sleep(for: .seconds(1))
        let hop = try await StatsClient(port: hopMetrics, inboundTags: ["in"]).snapshot()
        let server = try await StatsClient(port: serverMetrics, inboundTags: ["in"]).snapshot()
        #expect(hop.uplink > 0, "the hop carried nothing")
        #expect(server.uplink > 0, "the server carried nothing")
        for runner in runners { await runner.stop() }
    }
}
