import Foundation
import Network
import Testing
@testable import V2MacCore

/// Spec 8.4 DNS options and the Block STUN rule.
@Suite struct DNSPrivacyTests {
    func vless() throws -> JSONValue { try ShareLinkParser.parse(Fixtures.vlessWS).config }
    func options(_ dns: DNSSettings? = nil, logDNS: Bool = false) -> RunOptions {
        RunOptions(logDNS: logDNS, metricsPort: 20000, dns: dns)
    }
    func rules(_ c: JSONValue) -> [JSONValue] { c["routing"]?["rules"]?.arrayValue ?? [] }

    @Test func hostsAreParsed() {
        let h = DNSHosts(parsing: """
        # comment
        router.lan = 192.168.1.1
        *.example.com = 1.2.3.4, ::1
        intranet.corp = server:10.0.0.53
        bad line
        x = not-an-ip
        """)
        #expect(h.addresses["full:router.lan"] == ["192.168.1.1"])
        #expect(h.addresses["domain:example.com"] == ["1.2.3.4", "::1"])
        #expect(h.servers["full:intranet.corp"] == "10.0.0.53")
        #expect(h.invalid == ["bad line", "x = not-an-ip"])
    }

    @Test func plainSettingsKeepPlainServers() throws {
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(DNSSettings(servers: ["1.1.1.1"])))
        #expect(c["dns"]?["servers"] == ["1.1.1.1"])
        #expect(c["dns"]?["hosts"] == nil && c["dns"]?["clientIp"] == nil)
        #expect(!rules(c).contains { $0["ruleTag"]?.stringValue?.hasPrefix("v2mac-dns") == true })
    }

    @Test func everyOptionReachesTheConfig() throws {
        let dns = DNSSettings(servers: ["https://9.9.9.9/dns-query"], directServers: ["223.5.5.5"], fallbackServers: ["8.8.8.8"],
                              rejectPrivate: true, throughProxy: true, clientSubnet: " 5.6.7.0 ",
                              hosts: DNSHosts(parsing: "a.test = 1.2.3.4\nb.test = server:10.0.0.53"))
        let route = RegionRoute(geositeFile: "g.dat", geositeTags: ["ir"], geoipFile: "i.dat", geoipTags: ["ir"])
        let c = try ConfigBuilder.build(outbound: vless(), options: options(dns), routing: .bypass([route]))
        let servers = c["dns"]?["servers"]?.arrayValue ?? []
        // Host server, local names, direct, main, fallback, in that order.
        #expect(servers.count == 5)
        #expect(servers[0]["address"] == "10.0.0.53" && servers[0]["domains"] == ["full:b.test"] && servers[0]["unexpectedIPs"] == nil)
        #expect(servers[1]["domains"]?.arrayValue?.contains("domain:lan") == true && servers[1]["unexpectedIPs"] == nil)
        #expect(servers[2]["address"] == "223.5.5.5" && servers[2]["tag"]?.stringValue == ConfigBuilder.dnsDirectTag)
        #expect(servers[2]["domains"]?.arrayValue?.contains("ext:g.dat:ir") == true && servers[2]["skipFallback"] == true)
        #expect(servers[3]["tag"]?.stringValue == ConfigBuilder.dnsTag && servers[3]["unexpectedIPs"] == ["geoip:private"])
        #expect(servers[4]["address"] == "8.8.8.8" && servers[4]["tag"]?.stringValue == ConfigBuilder.dnsFallbackTag)
        #expect(c["dns"]?["hosts"]?["full:a.test"] == ["1.2.3.4"])
        #expect(c["dns"]?["clientIp"] == "5.6.7.0")
        let first = rules(c).prefix(2)
        #expect(first.contains { $0["ruleTag"]?.stringValue == RuleTag.dnsDirect && $0["outboundTag"] == "direct" })
        #expect(first.contains { $0["ruleTag"]?.stringValue == RuleTag.dnsProxy && $0["outboundTag"] == "proxy" })
    }

    @Test func directDNSNeedsDirectDomainsAndProxyNeedsAProxy() throws {
        let dns = DNSSettings(servers: ["1.1.1.1"], directServers: ["223.5.5.5"], throughProxy: true, clientSubnet: "not an ip")
        let global = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(dns))
        #expect(!(global["dns"]?["servers"]?.arrayValue ?? []).contains { $0["address"] == "223.5.5.5" })
        #expect(global["dns"]?["clientIp"] == nil)
        let direct = try ConfigBuilder.build(outbound: vless(), options: options(dns), routing: .direct)
        #expect(!rules(direct).contains { $0["ruleTag"]?.stringValue == RuleTag.dnsProxy })
    }

    @Test func customConfigsGetTheRulesWithTheirOwnTags() throws {
        let dns = DNSSettings(servers: ["1.1.1.1"], throughProxy: true)
        let config: JSONValue = ["outbounds": [["tag": "out", "protocol": "vless"], ["tag": "d", "protocol": "freedom"]]]
        let c = try ConfigBuilder.buildCustom(config: config, options: options(dns), routing: .global)
        #expect(rules(c).contains { $0["ruleTag"]?.stringValue == RuleTag.dnsProxy && $0["outboundTag"] == "out" })
        let own = try ConfigBuilder.buildCustom(config: config.setting("dns", to: ["servers": ["8.8.4.4"]]), options: options(dns), routing: .global)
        #expect(!rules(own).contains { $0["ruleTag"]?.stringValue == RuleTag.dnsProxy })
    }

    @Test func dnsLogIsOptIn() throws {
        #expect(try ConfigBuilder.buildGlobal(outbound: vless(), options: options())["log"]?["dnsLog"] == nil)
        #expect(try ConfigBuilder.buildGlobal(outbound: vless(), options: options(logDNS: true))["log"]?["dnsLog"] == true)
    }

    @Test func blockSTUNComesFirstInEveryMode() throws {
        for plan in [RoutingPlan.global, .direct, .rulesOnly] {
            let c = try ConfigBuilder.build(outbound: vless(), options: options(), routing: plan, custom: CustomRules(blockSTUN: true))
            let rule = rules(c).first
            #expect(rule?["ruleTag"]?.stringValue == RuleTag.stun && rule?["network"] == "udp" && rule?["outboundTag"] == "block")
            #expect(rule?["port"]?.stringValue?.contains("3478") == true)
        }
        #expect(!rules(try ConfigBuilder.buildGlobal(outbound: vless(), options: options())).contains { $0["ruleTag"]?.stringValue == RuleTag.stun })
    }
}

@Suite(.tags(.integration), .serialized, .enabled(if: TestSupport.coreAvailable))
struct DNSHostsIntegrationTests {
    /// A Hosts entry answers a name that exists nowhere, and direct traffic reaches it.
    @Test func hostsEntryIsUsedForDirectTraffic() async throws {
        let server = try await TestHTTPServer.start { _ in .init(body: Data("hosts ok".utf8)) }
        defer { server.stop() }
        let dns = DNSSettings(servers: ["https://1.1.1.1/dns-query"], hosts: DNSHosts(parsing: "hosts-check.test = 127.0.0.1"))
        let options = RunOptions(inbound: InboundSettings(port: try PortUtil.freePort()), metricsPort: try PortUtil.freePort(), dns: dns)
        // The server is a black hole, so only the direct rule can answer.
        let config = try ConfigBuilder.build(outbound: ["protocol": "blackhole"], options: options, routing: .global,
                                             custom: CustomRules(rules: [Rule(name: "Direct", action: .direct, items: [.host("hosts-check.test")])]))
        let dir = try TestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = CoreRunner(executable: TestSupport.xray, assetDirectory: TestSupport.vendorCore, runDirectory: dir)
        try await runner.start(config: config, readyPort: options.inbound.port)
        defer { Task { await runner.stop() } }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(options.inbound.port))!))]
        cfg.timeoutIntervalForRequest = 10
        let (body, _) = try await URLSession(configuration: cfg).data(from: URL(string: "http://hosts-check.test:\(server.port)/")!)
        #expect(String(decoding: body, as: UTF8.self) == "hosts ok")
        await runner.stop()
    }
}
