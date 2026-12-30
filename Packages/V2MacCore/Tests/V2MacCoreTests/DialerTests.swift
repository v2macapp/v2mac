import Foundation
import Network
import Testing
@testable import V2MacCore

@Suite struct DialerTests {
    let both = DialerSettings(fragment: FragmentSettings(), noise: NoiseSettings())

    func vless() throws -> JSONValue { try ShareLinkParser.parse(Fixtures.vlessWS).config }

    func options(dialer: DialerSettings = DialerSettings(), dns: DNSSettings? = nil, api: String? = nil, tun: TunLink? = nil) -> RunOptions {
        RunOptions(metricsPort: 20000, tun: tun, dialer: dialer, dns: dns, apiSocket: api)
    }

    @Test func rangesAreValidated() {
        #expect(RangeText.normalised(" 50 - 100 ", default: "x") == "50-100")
        #expect(RangeText.normalised("40", default: "x") == "40")
        #expect(RangeText.normalised("100-50", default: "x") == "x")
        #expect(RangeText.normalised("abc", default: "x") == "x")
        #expect(RangeText.normalised("1-2-3", default: "x") == "x")
        #expect(RangeText.normalised("", default: "x") == "x")
        #expect(FragmentSettings(length: "junk", interval: "5").length == FragmentSettings.defaultLength)
        #expect(FragmentSettings(length: "junk", interval: "5").interval == "5")
        #expect(NoiseSettings(packet: "-", delay: "1-2").packet == NoiseSettings.defaultPacket)
    }

    @Test func downloadStreamDialsThroughTheDialerToo() throws {
        let split = try ShareLinkParser.parse(Fixtures.vlessXHTTPSplitDownload).config
        let c = try ConfigBuilder.buildGlobal(outbound: split, options: options(dialer: both))
        let stream = c["outbounds"]?[0]?["streamSettings"]
        #expect(stream?["sockopt"]?["dialerProxy"]?.stringValue == "v2mac-dialer")
        #expect(stream?["xhttpSettings"]?["extra"]?["downloadSettings"]?["sockopt"]?["dialerProxy"]?.stringValue == "v2mac-dialer")

        // A server that chains through another outbound keeps its chain, downloads included.
        let chained = split.setting("streamSettings", to: (split["streamSettings"] ?? [:]).setting("sockopt", to: ["dialerProxy": "hop"]))
        #expect(ConfigBuilder.dialing(chained, through: both) == chained)
    }

    @Test func offByDefault() throws {
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: options())
        #expect(c["outbounds"]?.arrayValue?.count == 3)
        #expect(c["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"] == nil)
        #expect(c["api"] == nil)
        #expect(c["dns"] == nil)
        #expect(c["outbounds"]?[1]?["settings"] == nil)
    }

    @Test func fragmentAndNoiseDialThroughHelper() throws {
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(dialer: both))
        #expect(c["outbounds"]?[0]?["tag"]?.stringValue == "proxy")
        #expect(c["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue == "v2mac-dialer")
        #expect(c["outbounds"]?[0]?["streamSettings"]?["network"]?.stringValue == "ws")
        let helper = c["outbounds"]?[3]
        #expect(helper?["tag"]?.stringValue == "v2mac-dialer")
        #expect(helper?["protocol"]?.stringValue == "freedom")
        #expect(helper?["settings"]?["fragment"]?["packets"]?.stringValue == "tlshello")
        #expect(helper?["settings"]?["fragment"]?["length"]?.stringValue == "100-200")
        #expect(helper?["settings"]?["noises"]?[0]?["type"]?.stringValue == "rand")
        // Direct traffic is not fragmented.
        #expect(c["outbounds"]?[1]?["streamSettings"] == nil)
    }

    @Test func fragmentAloneCarriesNoNoise() throws {
        let settings = DialerSettings(fragment: FragmentSettings(packets: .firstPackets, length: "10-20", interval: "1"))
        let helper = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(dialer: settings))["outbounds"]?[3]
        #expect(helper?["settings"]?["fragment"]?["packets"]?.stringValue == "1-3")
        #expect(helper?["settings"]?["noises"] == nil)
    }

    @Test func outboundsThatMustNotBeDialledAreLeftAlone() throws {
        let chained = try vless().setting("streamSettings", to: ["sockopt": ["dialerProxy": "other"]])
        #expect(ConfigBuilder.dialing(chained, through: both) == chained)
        let viaProxySettings = try vless().setting("proxySettings", to: ["tag": "other"])
        #expect(ConfigBuilder.dialing(viaProxySettings, through: both) == viaProxySettings)
        let local: JSONValue = ["protocol": "socks", "settings": ["address": "127.0.0.1", "port": 1080]]
        #expect(ConfigBuilder.dialing(local, through: both) == local)
        for proto in ["freedom", "blackhole", "dns", "wireguard"] {
            let outbound: JSONValue = ["protocol": .string(proto)]
            #expect(ConfigBuilder.dialing(outbound, through: both) == outbound)
        }
        #expect(try ConfigBuilder.dialing(vless(), through: DialerSettings()) == vless())
    }

    @Test func tunBindsTheHelperNotJustTheProxy() throws {
        let tun = TunLink(port: 30000, outboundInterface: "en0")
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(dialer: both, tun: tun))
        #expect(c["outbounds"]?[3]?["streamSettings"]?["sockopt"]?["interface"]?.stringValue == "en0")
        #expect(c["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue == "v2mac-dialer")
    }

    @Test(arguments: [true, false])
    func xhttpSeparateDownloadUsesTheSameNetworkAndDialer(extra: Bool) throws {
        let download: JSONValue = ["downloadSettings": ["address": "down.example", "port": 443, "sockopt": ["tcpNoDelay": true]]]
        let transport: JSONValue = extra ? ["extra": download] : download
        let outbound: JSONValue = [
            "protocol": "vless", "settings": ["address": "up.example"],
            "streamSettings": ["network": "xhttp", "xhttpSettings": transport],
        ]
        #expect(KillSwitch.hosts(in: outbound, kind: .outbound) == ["down.example", "up.example"])
        let tun = TunLink(port: 30000, outboundInterface: "en7")
        let c = try ConfigBuilder.buildGlobal(outbound: outbound, options: options(dialer: both, tun: tun))
        #expect(c["dns"]?["servers"]?[0]?["domains"] == ["full:down.example", "full:up.example"])
        let settings = try #require(c["outbounds"]?[0]?["streamSettings"]?["xhttpSettings"])
        let socket = (settings["extra"] ?? settings)["downloadSettings"]?["sockopt"]
        #expect(socket?["interface"] == "en7")
        #expect(socket?["domainStrategy"] == "UseIPv4v6")
        #expect(socket?["dialerProxy"] == "v2mac-dialer")
        #expect(socket?["tcpNoDelay"] == true)
    }

    @Test func customConfigGetsTheHelperOnlyWhereItHasNoDialer() throws {
        let own = try vless().setting("tag", to: "a").setting("streamSettings", to: ["sockopt": ["dialerProxy": "frag"]])
        let plain = try vless().setting("tag", to: "b")
        let config: JSONValue = ["outbounds": [own, plain, ["tag": "frag", "protocol": "freedom"], ["tag": "direct", "protocol": "freedom"]]]
        let c = try ConfigBuilder.buildCustom(config: config, options: options(dialer: both))
        #expect(c["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue == "frag")
        #expect(c["outbounds"]?[1]?["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue == "v2mac-dialer")
        #expect(c["outbounds"]?[3]?["streamSettings"] == nil)
        #expect(c["outbounds"]?[4]?["tag"]?.stringValue == "v2mac-dialer")

        let untouched: JSONValue = ["outbounds": [own, ["tag": "frag", "protocol": "freedom"]]]
        #expect(try ConfigBuilder.buildCustom(config: untouched, options: options(dialer: both))["outbounds"]?.arrayValue?.count == 2)
        #expect(try ConfigBuilder.buildCustom(config: config, options: options())["outbounds"] == config["outbounds"])
    }

    @Test func dnsSettings() throws {
        let dns = DNSSettings(servers: DNSSettings.servers(from: " https://9.9.9.9/dns-query ,\n1.1.1.1, bad server ,"), queryStrategy: .useIPv4)
        #expect(dns.servers == ["https://9.9.9.9/dns-query", "1.1.1.1"])
        #expect(DNSSettings(servers: ["  "]).servers == DNSSettings.defaultServers)

        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(dns: dns))
        #expect(c["dns"]?["servers"]?[1]?.stringValue == "1.1.1.1")
        #expect(c["dns"]?["queryStrategy"]?.stringValue == "UseIPv4")
        #expect(c["outbounds"]?[1]?["settings"]?["domainStrategy"]?.stringValue == "UseIPv4")

        // The chosen servers replace the built-in pair of the bypass mode.
        let route = RegionRoute(geositeFile: "geosite.dat", geositeTags: ["ir"], geoipFile: "geoip.dat", geoipTags: ["ir"])
        let bypass = try ConfigBuilder.build(outbound: vless(), options: options(dns: dns), routing: .bypass([route]))
        #expect(bypass["dns"]?["servers"]?[0]?.stringValue == "https://9.9.9.9/dns-query")
        #expect(try ConfigBuilder.build(outbound: vless(), options: options(), routing: .bypass([route]))["dns"]?["servers"]?[0]?.stringValue == "https://1.1.1.1/dns-query")
    }

    @Test func customConfigKeepsItsOwnDNS() throws {
        let dns = DNSSettings(servers: ["1.1.1.1"])
        let with: JSONValue = ["outbounds": [["protocol": "freedom"]], "dns": ["servers": ["8.8.4.4"]]]
        #expect(try ConfigBuilder.buildCustom(config: with, options: options(dns: dns))["dns"]?["servers"]?[0]?.stringValue == "8.8.4.4")
        let without: JSONValue = ["outbounds": [["protocol": "freedom"]]]
        #expect(try ConfigBuilder.buildCustom(config: without, options: options(dns: dns))["dns"]?["servers"]?[0]?.stringValue == "1.1.1.1")
    }

    @Test func apiSectionOnlyWhenAsked() throws {
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: options(api: "/run/api.sock"))
        #expect(c["api"]?["listen"]?.stringValue == "/run/api.sock,0600")
        #expect(c["api"]?["services"]?[0]?.stringValue == "HandlerService")
        #expect(try ConfigBuilder.buildCustom(config: ["outbounds": [["protocol": "freedom"]]], options: options(api: "/run/api.sock"))["api"] == nil)
    }

    @Test func latencyBatchUsesTheDialer() throws {
        let c = LatencyConfig.batch(outbounds: [try vless(), ["protocol": "freedom"]], ports: [1, 2], interface: "en0", dialer: both)
        #expect(c["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue == "v2mac-dialer")
        #expect(c["outbounds"]?[1]?["streamSettings"]?["sockopt"]?["dialerProxy"] == nil)
        #expect(c["outbounds"]?[2]?["tag"]?.stringValue == "v2mac-dialer")
        #expect(c["outbounds"]?[2]?["streamSettings"]?["sockopt"]?["interface"]?.stringValue == "en0")
        #expect(LatencyConfig.batch(outbounds: [try vless()], ports: [1])["outbounds"]?.arrayValue?.count == 1)
    }
}

@Suite(.tags(.integration), .serialized, .enabled(if: TestSupport.coreAvailable))
struct LiveSwitchIntegrationTests {
    func status(port: Int) async -> Int {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!))]
        cfg.timeoutIntervalForRequest = 10
        let response = try? await URLSession(configuration: cfg).data(from: URL(string: "https://www.gstatic.com/generate_204")!).1
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    @Test func everySettingPassesXrayTest() throws {
        let options = RunOptions(
            inbound: InboundSettings(port: try PortUtil.freePort(), allowLAN: true, username: "u", password: "p"),
            metricsPort: try PortUtil.freePort(),
            tun: TunLink(port: try PortUtil.freePort(), outboundInterface: "lo0"),
            dialer: DialerSettings(fragment: FragmentSettings(), noise: NoiseSettings()),
            dns: DNSSettings(queryStrategy: .useIPv4, directServers: ["223.5.5.5"], fallbackServers: ["https://8.8.4.4/dns-query"],
                             rejectPrivate: true, throughProxy: true, clientSubnet: "5.6.7.0",
                             hosts: DNSHosts(parsing: "a.test = 1.2.3.4\n*.b.test = server:10.0.0.53")),
            apiSocket: "/tmp/v2mac-test-api.sock"
        )
        var withDNSLog = options
        withDNSLog.logDNS = true
        let direct = Rule(name: "Direct", action: .direct, items: [.host("example.com")])
        let config = try ConfigBuilder.build(outbound: ShareLinkParser.parse(Fixtures.vlessWS).config, options: withDNSLog, routing: .global,
                                             custom: CustomRules(rules: [direct], blockSTUN: true))
        #expect(config["dns"]?["servers"]?.arrayValue?.contains { $0["address"] == "223.5.5.5" } == true)
        let dir = try TestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try config.data().write(to: file)
        let p = Process()
        p.executableURL = TestSupport.xray
        p.arguments = ["run", "-test", "-c", file.path]
        p.environment = ["XRAY_LOCATION_ASSET": TestSupport.vendorCore.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, Comment(rawValue: out))
    }

    @Test func outboundIsReplacedWhileTheCoreKeepsRunning() async throws {
        // The usual temp folder is too long for a Unix socket path, so the runner offers no API there.
        let long = try TestSupport.makeTempDirectory()
        try? FileManager.default.removeItem(at: long)
        #expect(CoreRunner(executable: TestSupport.xray, assetDirectory: TestSupport.vendorCore, runDirectory: long.appendingPathComponent(String(repeating: "x", count: 60))).apiSocket == nil)

        let dir = URL(fileURLWithPath: "/tmp/v2mac-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = CoreRunner(executable: TestSupport.xray, assetDirectory: TestSupport.vendorCore, runDirectory: dir)
        let socket = try #require(runner.apiSocket)
        let options = RunOptions(inbound: InboundSettings(port: try PortUtil.freePort()), metricsPort: try PortUtil.freePort(), apiSocket: socket)
        let port = options.inbound.port
        // A SOCKS server nobody runs: every request fails until the outbound is replaced.
        let dead: JSONValue = ["protocol": "socks", "settings": ["address": "127.0.0.1", "port": .number(Double(try PortUtil.freePort()))]]
        try await runner.start(config: ConfigBuilder.buildGlobal(outbound: dead, options: options), readyPort: port)
        let pid = try String(contentsOf: dir.appendingPathComponent("xray.pid"), encoding: .utf8)
        #expect(await status(port: port) == -1)
        // Only this user may connect: no loopback port, a 0600 socket in a 0700 folder.
        #expect(try FileManager.default.attributesOfItem(atPath: socket)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int == 0o700)

        try await runner.replaceOutbound(tag: ConfigBuilder.proxyTag, with: ConfigBuilder.proxyOutbound(["protocol": "freedom"], options: options))
        #expect(await status(port: port) == 204)
        #expect(await runner.state == .running)
        #expect(try String(contentsOf: dir.appendingPathComponent("xray.pid"), encoding: .utf8) == pid)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("outbound-") }.isEmpty)

        // A socket nothing listens on: the failure is reported, not swallowed.
        try FileManager.default.removeItem(atPath: socket)
        await #expect(throws: CoreError.self) {
            try await runner.replaceOutbound(tag: ConfigBuilder.proxyTag, with: ["protocol": "freedom"])
        }
        await runner.stop()
        #expect(!FileManager.default.fileExists(atPath: socket + ".lock"))
        await #expect(throws: CoreError.self) {
            try await runner.replaceOutbound(tag: ConfigBuilder.proxyTag, with: ["protocol": "freedom"])
        }
    }
}

@Suite struct FragmentTunerTests {
    let hello = FragmentSettings(packets: .tlsHello, length: "10-20", interval: "10-20")

    @Test func picksFastestWorkingCandidate() {
        let trials = [FragmentTuner.Trial(fragment: nil, ms: nil), .init(fragment: hello, ms: 300), .init(fragment: FragmentSettings(), ms: 200)]
        #expect(FragmentTuner.pick(trials)?.fragment == FragmentSettings())
        #expect(FragmentTuner.pick([.init(fragment: nil, ms: nil)]) == nil)
    }

    @Test func prefersNoFragmentWhenClose() {
        #expect(FragmentTuner.pick([.init(fragment: hello, ms: 200), .init(fragment: nil, ms: 230)])?.fragment == nil)
        #expect(FragmentTuner.pick([.init(fragment: hello, ms: 200), .init(fragment: nil, ms: 400)])?.fragment == hello)
    }

    @Test func candidatesAreDistinctAndValid() {
        #expect(Set(FragmentTuner.candidates.map { FragmentTuner.Trial(fragment: $0, ms: nil).id }).count == FragmentTuner.candidates.count)
        for case let f? in FragmentTuner.candidates { #expect(RangeText.isValid(f.length) && RangeText.isValid(f.interval)) }
    }
}

@Suite struct UpstreamProxyTests {
    func vless() throws -> JSONValue { try ShareLinkParser.parse(Fixtures.vlessWS).config }
    let upstream = UpstreamProxy(kind: .http, host: "proxy.corp.test", port: 3128, username: "u", password: "p")

    @Test func invalidSettingsGiveNoProxy() {
        #expect(UpstreamProxy(kind: .socks, host: " ", port: 1080) == nil)
        #expect(UpstreamProxy(kind: .socks, host: "h", port: 0) == nil)
        #expect(UpstreamProxy(kind: .socks, host: "h", port: 1080, username: "only")?.username == nil)
        #expect(UpstreamProxy(kind: .socks, host: "[::1]", port: 1080)?.host == "::1")
    }

    @Test func serversDialThroughIt() throws {
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: RunOptions(metricsPort: 1, dialer: DialerSettings(upstream: upstream)))
        let outbounds = c["outbounds"]?.arrayValue ?? []
        #expect(outbounds[0]["streamSettings"]?["sockopt"]?["dialerProxy"] == "v2mac-upstream")
        let up = outbounds.first { $0["tag"] == "v2mac-upstream" }
        #expect(up?["protocol"] == "http" && up?["settings"]?["address"] == "proxy.corp.test" && up?["settings"]?["port"] == 3128)
        #expect(up?["settings"]?["user"] == "u" && up?["settings"]?["pass"] == "p")
        #expect(up?["streamSettings"] == nil)
        #expect(!outbounds.contains { $0["tag"] == "v2mac-dialer" })
        #expect(DialerSettings(upstream: upstream).hosts == ["proxy.corp.test"])
    }

    @Test func itCarriesTheFragmentDialer() throws {
        let dialer = DialerSettings(fragment: FragmentSettings(), upstream: UpstreamProxy(kind: .socks, host: "10.0.0.2", port: 1080))
        let c = try ConfigBuilder.buildGlobal(outbound: vless(), options: RunOptions(metricsPort: 1, dialer: dialer))
        let outbounds = c["outbounds"]?.arrayValue ?? []
        #expect(outbounds[0]["streamSettings"]?["sockopt"]?["dialerProxy"] == "v2mac-upstream")
        #expect(outbounds.first { $0["tag"] == "v2mac-upstream" }?["streamSettings"]?["sockopt"]?["dialerProxy"] == "v2mac-dialer")
        #expect(outbounds.contains { $0["tag"] == "v2mac-dialer" })
        // Full configs and test batches use it the same way.
        let custom = try ConfigBuilder.buildCustom(config: ["outbounds": [vless()]], options: RunOptions(metricsPort: 1, dialer: dialer))
        #expect(custom["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"] == "v2mac-upstream")
        #expect(custom["outbounds"]?.arrayValue?.count == 3)
        let batch = LatencyConfig.batch(outbounds: [try vless()], ports: [1], dialer: dialer)
        #expect(batch["outbounds"]?[0]?["streamSettings"]?["sockopt"]?["dialerProxy"] == "v2mac-upstream")
    }

    @Test func passesXrayTest() throws {
        guard TestSupport.coreAvailable else { return }
        let dialer = DialerSettings(noise: NoiseSettings(), upstream: upstream)
        let config = try ConfigBuilder.buildGlobal(outbound: vless(), options: RunOptions(metricsPort: try PortUtil.freePort(), dialer: dialer))
        let dir = try TestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try config.data().write(to: file)
        let out = TestSupport.run(TestSupport.xray.path, ["run", "-test", "-c", file.path])
        #expect(out.contains("Configuration OK"), Comment(rawValue: out))
    }
}
