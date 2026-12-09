import Foundation
import Testing
@testable import V2MacCore

@Suite struct PortProxyTests {
    let outbound: JSONValue = ["protocol": "freedom"]
    let options = RunOptions(metricsPort: 20000)
    let iran = RegionRoute(geositeFile: "region-ir-geosite.dat", geositeTags: ["ir"], geoipFile: "region-ir-geoip.dat", geoipTags: ["ir"])
    let group = UUID()
    var groupServers: [Rule.Via.Target: [ViaServer]] {
        [.group(group): [ViaServer(config: ["protocol": "freedom", "settings": ["redirect": "10.0.0.1:1"]], kind: .outbound),
                         ViaServer(config: ["protocol": "freedom", "settings": ["redirect": "10.0.0.2:1"]], kind: .outbound)]]
    }

    func proxy(_ tag: String, plan: RoutingPlan, rules: [Rule] = [], port: Int = 20801, unmatched: CustomRule.Action? = nil) -> PortProxy {
        PortProxy(tag: tag, inbound: InboundSettings(port: port), plan: plan, rules: rules, unmatchedRoute: unmatched)
    }

    func viaRule(_ name: String) -> Rule {
        Rule(name: name, action: .via(.init(target: .group(group), name: "G")), items: [.host("domain:example.com")])
    }

    func ruleTags(_ config: JSONValue) -> [String] {
        (config["routing"]?["rules"]?.arrayValue ?? []).compactMap { $0["ruleTag"]?.stringValue }
    }

    @Test func endpointTagAndStorageRoundTrip() {
        let endpoint = ProxyEndpoint(name: "Telegram", port: 20801, target: .group(group), mode: .bypassRegions, unmatched: .direct)
        #expect(endpoint.tag.hasPrefix("px-"))
        #expect(endpoint.tag.count == 11)
        #expect(ProxyEndpoint.decode(ProxyEndpoint.encode([endpoint])) == [endpoint])
        #expect(ProxyEndpoint.decode("nonsense").isEmpty)
    }

    @Test func nextFreePortSkipsTakenAndBusy() {
        #expect(ProxyEndpoint.nextFreePort(from: 20800, taken: [20800, 20801], isFree: { $0 != 20802 }) == 20803)
        #expect(ProxyEndpoint.nextFreePort(from: 80, taken: [], isFree: { _ in true }) == 1024)
    }

    @Test func bypassProxyRulesComeFirstAndEndInTheServer() throws {
        var custom = CustomRules()
        custom.portProxies = [proxy("px-aaaa", plan: .bypass([iran]))]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        let rules = try #require(config["routing"]?["rules"]?.arrayValue)
        // local names, private, region domains, region IPs, catch-all; then the main local names and private.
        #expect(rules.count == 7)
        for rule in rules.prefix(5) { #expect(rule["inboundTag"] == ["px-aaaa"]) }
        #expect(rules[2]["domain"]?[0]?.stringValue == "ext:region-ir-geosite.dat:ir")
        #expect(rules[4]["network"]?.stringValue == "tcp,udp")
        #expect(rules[4]["outboundTag"]?.stringValue == "proxy")
        #expect(rules[5]["inboundTag"] == nil)
        #expect(config["routing"]?["domainStrategy"]?.stringValue == "IPOnDemand")
        #expect(config["dns"] != nil)
        let inbounds = try #require(config["inbounds"]?.arrayValue)
        #expect(inbounds.last?["tag"]?.stringValue == "px-aaaa")
        #expect(inbounds.last?["port"]?.intValue == 20801)
        #expect(inbounds.last?["listen"]?.stringValue == "127.0.0.1")
        let tags = ruleTags(config)
        #expect(Set(tags).count == tags.count)
    }

    @Test func globalOnlyProxyKeepsAsIs() throws {
        var custom = CustomRules()
        custom.portProxies = [proxy("px-aaaa", plan: .global)]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        #expect(config["routing"]?["domainStrategy"]?.stringValue == "AsIs")
        #expect(config["dns"] == nil)
    }

    @Test func directProxyEndsInItsOwnCatchAll() throws {
        var custom = CustomRules()
        custom.portProxies = [proxy("px-aaaa", plan: .direct)]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        let rules = try #require(config["routing"]?["rules"]?.arrayValue)
        #expect(rules[0]["inboundTag"] == ["px-aaaa"])
        #expect(rules[0]["outboundTag"]?.stringValue == "direct")
        #expect(rules[1]["inboundTag"] == nil)
    }

    @Test func unmatchedRouteEndsTheProxyList() throws {
        var custom = CustomRules()
        custom.portProxies = [proxy("px-aaaa", plan: .global, unmatched: .block)]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        let own = (config["routing"]?["rules"]?.arrayValue ?? []).filter { $0["inboundTag"] == ["px-aaaa"] }
        #expect(own.last?["outboundTag"]?.stringValue == "block")
        #expect(own.filter { $0["network"]?.stringValue == "tcp,udp" }.count == 1)
    }

    @Test func twoProfilesShareOneBalancerPerGroup() throws {
        var custom = CustomRules(rules: [viaRule("main")], viaServers: groupServers)
        custom.portProxies = [proxy("px-aaaa", plan: .global, rules: [viaRule("a")]),
                              proxy("px-bbbb", plan: .global, rules: [viaRule("b")], port: 20802)]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        let balancers = try #require(config["routing"]?["balancers"]?.arrayValue)
        #expect(balancers.count == 1)
        let tag = try #require(balancers[0]["tag"]?.stringValue)
        let viaRules = (config["routing"]?["rules"]?.arrayValue ?? []).filter { $0["balancerTag"]?.stringValue == tag }
        #expect(viaRules.count == 3)
        #expect((config["observatory"]?["subjectSelector"]?.arrayValue ?? []).count == 2)
        let tags = ruleTags(config)
        #expect(Set(tags).count == tags.count)
    }

    @Test func proxyViaWorksWhileTheMainModeIsDirect() throws {
        var custom = CustomRules(viaServers: groupServers)
        custom.portProxies = [proxy("px-aaaa", plan: .global, rules: [viaRule("a")])]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .direct, custom: custom)
        #expect(config["routing"]?["balancers"]?.arrayValue?.count == 1)
    }

    @Test func fullConfigGetsTheProxyInboundAndRules() throws {
        var custom = CustomRules()
        custom.portProxies = [proxy("px-aaaa", plan: .direct)]
        let original: JSONValue = ["outbounds": [["tag": "out", "protocol": "vless", "settings": [:]]]]
        let config = try ConfigBuilder.buildCustom(config: original, options: options, routing: .global, custom: custom)
        #expect(config["inbounds"]?.arrayValue?.contains { $0["tag"]?.stringValue == "px-aaaa" } == true)
        let first = try #require(config["routing"]?["rules"]?[0])
        #expect(first["inboundTag"] == ["px-aaaa"])
        #expect(first["outboundTag"]?.stringValue == "v2mac-direct")
    }

    @Test func lanProxyAsksForCredentialsAndBlocksLoopback() throws {
        var custom = CustomRules()
        custom.portProxies = [PortProxy(tag: "px-aaaa", inbound: InboundSettings(port: 20801, allowLAN: true, username: "u", password: "p"), plan: .global, rules: [])]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        let inbound = try #require(config["inbounds"]?.arrayValue?.last)
        #expect(inbound["listen"]?.stringValue == "0.0.0.0")
        #expect(inbound["settings"]?["auth"]?.stringValue == "password")
        let direct = config["outbounds"]?.arrayValue?.first { $0["tag"]?.stringValue == "direct" }
        #expect(direct?["settings"]?["finalRules"] != nil)
    }

    @Test func groupProxySendsEverythingToTheBalancer() throws {
        let custom = CustomRules(rules: [Rule(name: "d", action: .direct, items: [.host("domain:example.org")])])
        let config = try ConfigBuilder.buildGroupProxy(group: group, servers: groupServers[.group(group)]!, options: options,
                                                       routing: .bypass([iran]), custom: custom)
        let rules = try #require(config["routing"]?["rules"]?.arrayValue)
        #expect(!rules.contains { $0["outboundTag"]?.stringValue == "proxy" })
        let balancer = try #require(config["routing"]?["balancers"]?[0]?["tag"]?.stringValue)
        #expect(rules.last?["balancerTag"]?.stringValue == balancer)
        #expect(config["routing"]?["balancers"]?[0]?["fallbackTag"]?.stringValue == "block")
        #expect(config["routing"]?["domainStrategy"]?.stringValue == "IPOnDemand")
    }

    @Test func testerFollowsTheProxyPort() throws {
        var custom = CustomRules()
        custom.portProxies = [proxy("px-aaaa", plan: .direct)]
        let config = try ConfigBuilder.build(outbound: outbound, options: options, routing: .global, custom: custom)
        let routing = try #require(config["routing"])
        let viaProxy = RuleTester.route(RouteQuery(host: "example.com", inbound: "px-aaaa"), routing: routing, geo: GeoLists())
        #expect(viaProxy?.outbound == "direct")
        let viaMain = RuleTester.route(RouteQuery(host: "example.com"), routing: routing, geo: GeoLists())
        #expect(viaMain == nil)
    }
}

/// Phase P0: the real core with a port proxy beside the main port.
@Suite(.tags(.integration), .serialized, .enabled(if: TestSupport.coreAvailable))
struct PortProxyIntegrationTests {
    let url = URL(string: "http://example.com/probe")!

    @Test func eachPortFollowsItsOwnRules() async throws {
        let http = try await TestHTTPServer.start { _ in .init(status: 204) }
        defer { http.stop() }
        let directory = try TestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mainPort = try PortUtil.freePort(), proxyPort = try PortUtil.freePort()
        let options = RunOptions(inbound: .init(port: mainPort), metricsPort: try PortUtil.freePort())
        let group = UUID()
        let member = ViaServer(config: ["protocol": "freedom", "settings": ["redirect": .string("127.0.0.1:\(http.port)")]], kind: .outbound)
        var custom = CustomRules(rules: [Rule(name: "v", action: .via(.init(target: .group(group), name: "G")), items: [.host("domain:example.net")])],
                                 viaServers: [.group(group): [member], .server(group): [member]])
        custom.portProxies = [PortProxy(tag: "px-test", inbound: .init(port: proxyPort), plan: .global,
                                        rules: [Rule(name: "b", action: .block, items: [.host("domain:example.com")]),
                                                // One server: the group's balancer would wait for an HTTPS probe the fixture cannot answer.
                                                Rule(name: "v", action: .via(.init(target: .server(group), name: "S")), items: [.host("domain:example.net")])])]
        let config = try ConfigBuilder.build(outbound: ["protocol": "freedom", "settings": ["redirect": .string("127.0.0.1:\(http.port)")]],
                                             options: options, routing: .global, custom: custom)
        let executable = directory.appendingPathComponent("xray-port-proxy")
        try FileManager.default.copyItem(at: TestSupport.xray, to: executable)
        let core = CoreRunner(executable: executable, assetDirectory: TestSupport.vendorCore, runDirectory: directory)
        try await core.start(config: config, readyPort: mainPort)
        let main = await ProxyHealthProbe.measure(route: .localProxy(port: mainPort), url: url, timeout: 2)
        let blocked = await ProxyHealthProbe.measure(route: .localProxy(port: proxyPort), url: url, timeout: 2)
        let via = await ProxyHealthProbe.measure(route: .localProxy(port: proxyPort), url: URL(string: "http://example.net/probe")!, timeout: 2)
        let stats = try? await StatsClient(port: options.metricsPort, inboundTags: ["px-test"]).snapshot()
        await core.stop()
        guard case .ok = main else { Issue.record("The main port must pass: \(main)"); return }
        #expect(blocked == .timeout)
        guard case .ok = via else { Issue.record("The proxy's Via rule must reach the group: \(via)"); return }
        #expect((stats?.downlink ?? 0) > 0)
    }
}
