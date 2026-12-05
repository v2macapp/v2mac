import Foundation
import Network

/// A range as Xray writes it: `100-200`, or a single number.
public enum RangeText {
    public static func isValid(_ text: String) -> Bool {
        let parts = text.filter { !$0.isWhitespace }.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.count <= 5 && $0.allSatisfy(\.isASCIIDigit) }) else {
            return false
        }
        if parts.count == 2, let low = Int(parts[0]), let high = Int(parts[1]), low > high { return false }
        return true
    }

    /// `text` without spaces when it is a valid range, otherwise `fallback`.
    static func normalised(_ text: String, default fallback: String) -> String {
        isValid(text) ? text.filter { !$0.isWhitespace } : fallback
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Splits the start of each connection into small pieces, so a filter that reads only the
/// first packet does not see the server name.
public struct FragmentSettings: Sendable, Hashable {
    public enum Packets: String, Sendable, CaseIterable, Identifiable {
        /// Only the TLS ClientHello, split into several TLS records.
        case tlsHello = "tlshello"
        /// The first three writes, split at the TCP level.
        case firstPackets = "1-3"
        public var id: String { rawValue }
    }

    public static let defaultLength = "100-200"
    public static let defaultInterval = "10-20"

    public var packets: Packets
    /// Size of each piece in bytes.
    public var length: String
    /// Pause between pieces in milliseconds.
    public var interval: String

    public init(packets: Packets = .tlsHello, length: String = defaultLength, interval: String = defaultInterval) {
        self.packets = packets
        self.length = RangeText.normalised(length, default: Self.defaultLength)
        self.interval = RangeText.normalised(interval, default: Self.defaultInterval)
    }
}

/// Random packets sent ahead of each UDP flow.
public struct NoiseSettings: Sendable, Hashable {
    public static let defaultPacket = "10-20"
    public static let defaultDelay = "10-16"

    /// Size of the random packet in bytes.
    public var packet: String
    /// Pause after it in milliseconds.
    public var delay: String

    public init(packet: String = defaultPacket, delay: String = defaultDelay) {
        self.packet = RangeText.normalised(packet, default: Self.defaultPacket)
        self.delay = RangeText.normalised(delay, default: Self.defaultDelay)
    }
}

/// A SOCKS5 or HTTP proxy every server connection goes through first (spec 8.4, Upstream proxy).
public struct UpstreamProxy: Sendable, Hashable {
    public enum Kind: String, Sendable, CaseIterable, Identifiable {
        case socks, http
        public var id: String { rawValue }
        public var title: String { self == .socks ? "SOCKS5" : "HTTP" }
    }

    public var kind: Kind
    public var host: String
    public var port: Int
    public var username: String?
    public var password: String?

    /// Nil when the host is empty or the port is not 1–65535. Credentials are sent only when both are set.
    public init?(kind: Kind, host: String, port: Int, username: String = "", password: String = "") {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !host.contains(where: \.isWhitespace), (1...65535).contains(port) else { return nil }
        self.kind = kind
        self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        self.port = port
        let hasBoth = !username.isEmpty && !password.isEmpty
        self.username = hasBoth ? username : nil
        self.password = hasBoth ? password : nil
    }
}

/// How servers are dialled; every part is off unless the user turns it on.
public struct DialerSettings: Sendable, Hashable {
    public var fragment: FragmentSettings?
    public var noise: NoiseSettings?
    public var upstream: UpstreamProxy?

    public init(fragment: FragmentSettings? = nil, noise: NoiseSettings? = nil, upstream: UpstreamProxy? = nil) {
        self.fragment = fragment
        self.noise = noise
        self.upstream = upstream
    }

    public var isEmpty: Bool { fragment == nil && noise == nil && upstream == nil }
    /// Fragment or noise: what the `freedom` dialer carries.
    var shapesPackets: Bool { fragment != nil || noise != nil }
    /// Addresses the core connects to on the servers' behalf, for the kill switch (spec 9.8).
    public var hosts: [String] { upstream.map { [$0.host] } ?? [] }
}

public enum DNSQueryStrategy: String, Sendable, CaseIterable, Identifiable {
    case useIP = "UseIP", useIPv4 = "UseIPv4", useIPv6 = "UseIPv6"
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .useIP: String(localized: "IPv4 and IPv6")
        case .useIPv4: String(localized: "IPv4 only")
        case .useIPv6: String(localized: "IPv6 only")
        }
    }
}

/// The core's own resolver, used for routing decisions and for traffic that goes direct.
public struct DNSSettings: Sendable, Hashable {
    public static let defaultServers = ConfigBuilder.dohServers

    public var servers: [String]
    public var queryStrategy: DNSQueryStrategy
    /// Asked first for the domains that go direct (spec 8.4).
    public var directServers: [String]
    /// Asked only when every main server fails.
    public var fallbackServers: [String]
    /// Drops private-address answers, which poisoned resolvers give for blocked names.
    public var rejectPrivate: Bool
    /// The main and fallback servers' queries always leave through the server.
    public var throughProxy: Bool
    /// EDNS Client Subnet address (Xray `clientIp`); nil when empty or not an IP address.
    public var clientSubnet: String?
    public var hosts: DNSHosts

    public init(servers: [String] = defaultServers, queryStrategy: DNSQueryStrategy = .useIP, directServers: [String] = [],
                fallbackServers: [String] = [], rejectPrivate: Bool = false, throughProxy: Bool = false,
                clientSubnet: String = "", hosts: DNSHosts = DNSHosts()) {
        let usable = Self.usable(servers)
        self.servers = usable.isEmpty ? Self.defaultServers : usable
        self.queryStrategy = queryStrategy
        self.directServers = Self.usable(directServers)
        self.fallbackServers = Self.usable(fallbackServers)
        self.rejectPrivate = rejectPrivate
        self.throughProxy = throughProxy
        let subnet = clientSubnet.trimmingCharacters(in: .whitespaces)
        self.clientSubnet = IPv4Address(subnet) != nil || IPv6Address(subnet) != nil ? subnet : nil
        self.hosts = hosts
    }

    private static func usable(_ servers: [String]) -> [String] {
        servers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !$0.contains(where: \.isWhitespace) }
    }

    /// Servers typed as one line or several, separated by commas or line breaks.
    public static func servers(from text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isNewline }).map(String.init)
    }
}

/// Spec 8.4, Hosts: `name = 1.2.3.4` answers the name with that address, `name = server:<dns>` asks
/// that server for it. `*.name` covers the name and its subdomains; a bare name is matched exactly.
public struct DNSHosts: Sendable, Hashable {
    public var addresses: [String: [String]] = [:]
    public var servers: [String: String] = [:]
    /// Lines that are neither, shown under the field.
    public var invalid: [String] = []

    public init() {}

    public init(parsing text: String) {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let name = Self.pattern(parts[0]), !parts[1].isEmpty else { invalid.append(line); continue }
            if parts[1].lowercased().hasPrefix("server:") {
                let server = String(parts[1].dropFirst(7)).trimmingCharacters(in: .whitespaces)
                if server.isEmpty || server.contains(where: \.isWhitespace) { invalid.append(line) } else { servers[name] = server }
            } else {
                let ips = parts[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard ips.allSatisfy({ IPv4Address($0) != nil || IPv6Address($0) != nil }) else { invalid.append(line); continue }
                addresses[name, default: []] += ips
            }
        }
    }

    public var isEmpty: Bool { addresses.isEmpty && servers.isEmpty }

    /// Xray's form of a host name: `full:` for a bare name, `domain:` for `*.name`.
    static func pattern(_ text: String) -> String? {
        let lower = text.lowercased()
        let name = lower.hasPrefix("*.") ? String(lower.dropFirst(2)) : lower
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return nil }
        return (lower.hasPrefix("*.") ? "domain:" : "full:") + name
    }
}

extension ConfigBuilder {
    public static let dialerTag = "v2mac-dialer"
    public static let upstreamTag = "v2mac-upstream"
    public static let apiTag = "api"
    /// The server's tag when WARP is the exit; `proxy` is then the WARP outbound.
    public static let warpUpstreamTag = "warp-upstream"

    /// Protocols that dial a remote server through `streamSettings`. WireGuard has none, and
    /// the rest never leave this Mac or are the dialer's own kind.
    private static let dialedProtocols: Set<String> = ["vless", "vmess", "trojan", "shadowsocks", "socks", "http", "hysteria", "masque"]

    /// The outbounds servers dial through: the `freedom` one that carries fragment and noise, and the
    /// upstream proxy, which dials through the first when both are on. Empty when everything is off.
    static func dialerOutbounds(_ settings: DialerSettings) -> [JSONValue] {
        var out: [JSONValue] = []
        if settings.shapesPackets {
            var body: JSONValue = [:]
            if let fragment = settings.fragment {
                body = body.setting("fragment", to: [
                    "packets": .string(fragment.packets.rawValue),
                    "length": .string(fragment.length),
                    "interval": .string(fragment.interval),
                ])
            }
            if let noise = settings.noise {
                body = body.setting("noises", to: [["type": "rand", "packet": .string(noise.packet), "delay": .string(noise.delay)]])
            }
            out.append(["tag": .string(dialerTag), "protocol": "freedom", "settings": body])
        }
        if let upstream = settings.upstream {
            var body: JSONValue = ["address": .string(upstream.host), "port": .number(Double(upstream.port))]
            if let user = upstream.username, let pass = upstream.password {
                body = body.setting("user", to: .string(user)).setting("pass", to: .string(pass))
            }
            var o: JSONValue = ["tag": .string(upstreamTag), "protocol": .string(upstream.kind.rawValue), "settings": body]
            if settings.shapesPackets { o = o.setting("streamSettings", to: ["sockopt": ["dialerProxy": .string(dialerTag)]]) }
            out.append(o)
        }
        return out
    }

    /// Makes a proxy outbound connect through the upstream proxy, or else the fragment dialer. Left alone:
    /// outbounds that already chain through another one, servers on this Mac, protocols that do not
    /// dial, and the dialers themselves.
    static func dialing(_ outbound: JSONValue, through settings: DialerSettings) -> JSONValue {
        guard !settings.isEmpty, dialedProtocols.contains(outbound["protocol"]?.stringValue ?? "") else { return outbound }
        if [dialerTag, upstreamTag].contains(outbound["tag"]?.stringValue ?? "") { return outbound }
        if let address = serverAddress(of: outbound), isLoopback(address) { return outbound }
        if let tag = outbound["proxySettings"]?["tag"]?.stringValue, !tag.isEmpty { return outbound }
        let stream = outbound["streamSettings"] ?? [:]
        let sockopt = stream["sockopt"] ?? [:]
        if let existing = sockopt["dialerProxy"]?.stringValue, !existing.isEmpty { return outbound }
        let target = settings.upstream == nil ? dialerTag : upstreamTag
        return outbound.setting("streamSettings", to: stream.setting("sockopt", to: sockopt.setting("dialerProxy", to: .string(target))))
    }

    /// A server's outbound as it runs: tagged `proxy`, dialled as the settings say, and bound to
    /// the chosen network or, in TUN mode, the physical interface. Also what a live switch puts in place of the old one.
    public static func proxyOutbound(_ outbound: JSONValue, options: RunOptions) -> JSONValue {
        let proxy = dialing(InsecureTLS.stripping(outbound).setting("tag", to: .string(serverTag(options))), through: options.dialer)
        return options.boundInterface.map { binding(proxy, to: $0) } ?? proxy
    }

    /// The tag of the server's outbound, which a live switch replaces.
    public static func serverTag(_ options: RunOptions) -> String {
        options.warpExit == nil ? proxyTag : warpUpstreamTag
    }

    /// The WARP exit, tagged `proxy` and dialled through the server.
    static func warpExitOutbound(_ options: RunOptions) -> JSONValue? {
        options.warpExit.map { warpOutbound($0, tag: proxyTag, through: warpUpstreamTag) }
    }

    static func warpOutbound(_ warp: JSONValue, tag: String, through upstream: String) -> JSONValue {
        let stream = warp["streamSettings"] ?? [:]
        let sockopt = (stream["sockopt"] ?? [:]).setting("dialerProxy", to: .string(upstream))
        return warp.setting("tag", to: .string(tag)).setting("streamSettings", to: stream.setting("sockopt", to: sockopt))
    }

    /// Spec 9.10: with WARP as the exit, WARP takes `exit`'s tag and place and dials through it,
    /// renamed `upstream`. An exit that is WARP itself stays as it is.
    static func warpingExit(_ exit: JSONValue, upstream: String, options: RunOptions) -> [JSONValue] {
        guard let warp = options.warpExit, exit["protocol"]?.stringValue != "masque" else { return [exit] }
        return [warpOutbound(warp, tag: exit["tag"]?.stringValue ?? "", through: upstream), exit.setting("tag", to: .string(upstream))]
    }

    /// `warpingExit` for every proxy outbound of a full config that no other outbound dials through.
    static func warpingExits(of config: JSONValue, options: RunOptions) -> JSONValue {
        guard options.warpExit != nil, let outbounds = config["outbounds"]?.arrayValue else { return config }
        let hops = Set(outbounds.flatMap { o in
            [o["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue, o["proxySettings"]?["tag"]?.stringValue].compactMap { $0 }
        })
        let exits = dialedProtocols.union(["wireguard"])
        return config.setting("outbounds", to: .array(outbounds.enumerated().flatMap { i, o -> [JSONValue] in
            let tag = o["tag"]?.stringValue ?? ""
            guard exits.contains(o["protocol"]?.stringValue ?? ""), tag.isEmpty || !hops.contains(tag) else { return [o] }
            return warpingExit(o, upstream: "warp-up-" + (tag.isEmpty ? String(i) : tag), options: options)
        }))
    }

    /// API used to swap the proxy outbound without restarting the core. A Unix socket created 0600
    /// (Xray's `path,mode` form), so no other user or sandboxed app can reach it the way they could a loopback port.
    static func apiSection(socket: String) -> JSONValue {
        ["tag": .string(apiTag), "listen": .string("\(socket),0600"), "services": ["HandlerService"]]
    }

    /// DNS query tags (spec 8.4): the main and fallback servers' queries, and the direct servers'.
    public static let dnsTag = "v2mac-dns", dnsFallbackTag = "v2mac-dns-fallback", dnsDirectTag = "v2mac-dns-direct"

    /// Names that keep private answers when `rejectPrivate` is on.
    static let localDNSNames: [JSONValue] = ["full:localhost", "domain:local", "domain:lan", "domain:home.arpa", "domain:internal", "domain:test", "dotless:"]

    /// The core's `dns` section. `directDomains` are the domains the routing sends direct.
    static func dnsSection(_ settings: DNSSettings, directDomains: [JSONValue] = []) -> JSONValue {
        let filter: JSONValue? = settings.rejectPrivate ? ["geoip:private"] : nil
        func server(_ address: String, tag: String?, domains: [JSONValue]? = nil, filtered: Bool = true) -> JSONValue {
            var o: JSONValue = ["address": .string(address)]
            if let tag { o = o.setting("tag", to: .string(tag)) }
            if let domains { o = o.setting("domains", to: .array(domains)).setting("skipFallback", to: true) }
            if filtered, let filter { o = o.setting("unexpectedIPs", to: filter) }
            return o.objectValue?.count == 1 ? .string(address) : o
        }
        // Tagged only when something needs it: a rule that routes them, or a fallback group after them.
        let mainTag = settings.throughProxy || !settings.fallbackServers.isEmpty ? dnsTag : nil
        var servers: [JSONValue] = settings.hosts.servers.sorted { $0.key < $1.key }.map { server($0.value, tag: nil, domains: [.string($0.key)], filtered: false) }
        if settings.rejectPrivate { servers.append(server(settings.servers[0], tag: nil, domains: localDNSNames, filtered: false)) }
        if !directDomains.isEmpty { servers += settings.directServers.map { server($0, tag: dnsDirectTag, domains: directDomains) } }
        servers += settings.servers.map { server($0, tag: mainTag) } + settings.fallbackServers.map { server($0, tag: dnsFallbackTag) }
        var dns: JSONValue = [
            "servers": .array(servers),
            "queryStrategy": .string(settings.queryStrategy.rawValue),
            "enableParallelQuery": true,
        ]
        if !settings.hosts.addresses.isEmpty {
            dns = dns.setting("hosts", to: .object(settings.hosts.addresses.mapValues { .array($0.map { .string($0) }) }))
        }
        if let subnet = settings.clientSubnet { dns = dns.setting("clientIp", to: .string(subnet)) }
        return dns
    }

    /// Domains of the rules that send traffic to a `freedom` outbound other than the dialer, local names left out.
    static func directDomains(of config: JSONValue) -> [JSONValue] {
        let direct = Set((config["outbounds"]?.arrayValue ?? []).compactMap { o -> String? in
            o["protocol"]?.stringValue == "freedom" && o["tag"]?.stringValue != dialerTag ? o["tag"]?.stringValue : nil
        })
        var seen = Set<JSONValue>()
        return (config["routing"]?["rules"]?.arrayValue ?? []).flatMap { rule -> [JSONValue] in
            // Local names are this Mac's and the LAN's own, which a public server cannot answer.
            guard direct.contains(rule["outboundTag"]?.stringValue ?? ""), rule["ruleTag"]?.stringValue != RuleTag.localNames else { return [] }
            return rule["domain"]?.arrayValue ?? []
        }.filter { seen.insert($0).inserted }
    }

    /// `dialing` applied to a full config, adding the dialer outbounds when something uses them.
    static func dialingOutbounds(of config: JSONValue, through settings: DialerSettings) -> JSONValue {
        let extras = dialerOutbounds(settings)
        guard !extras.isEmpty, case .array(let outbounds)? = config["outbounds"],
              !outbounds.contains(where: { [dialerTag, upstreamTag].contains($0["tag"]?.stringValue ?? "") }) else { return config }
        let wired = outbounds.map { dialing($0, through: settings) }
        guard wired != outbounds else { return config }
        return config.setting("outbounds", to: .array(wired + extras))
    }
}
