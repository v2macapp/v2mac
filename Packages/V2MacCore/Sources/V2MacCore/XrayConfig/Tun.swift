import Foundation
import Network

/// What the core needs while TUN mode is on: a loopback port the TUN forwarder feeds, the
/// physical interface its own connections must leave through so they do not re-enter the TUN,
/// and the network's resolvers, which look up the server's own name on that interface.
public struct TunLink: Sendable, Hashable {
    public var port: Int
    public var outboundInterface: String
    public var resolvers: [String]

    /// Used when the network names no resolver the core can reach.
    public static let fallbackResolvers = ["1.1.1.1", "8.8.8.8"]

    public init(port: Int, outboundInterface: String, resolvers: [String] = []) {
        self.port = port
        self.outboundInterface = outboundInterface
        self.resolvers = resolvers.isEmpty ? Self.fallbackResolvers : resolvers
    }
}

extension ConfigBuilder {
    public static let tunInboundTag = "tun-in"
    /// Inbounds that carry user traffic; rules and traffic counters cover all of them.
    public static let trafficInboundTags = portInboundTags + [tunInboundTag]

    /// Loopback SOCKS inbound that receives everything the TUN forwarder captures.
    static func tunInbound(port: Int) -> JSONValue {
        [
            "tag": .string(tunInboundTag),
            "listen": "127.0.0.1",
            "port": .number(Double(port)),
            "protocol": "socks",
            "settings": ["auth": "noauth", "udp": true],
            "sniffing": [
                "enabled": true,
                "routeOnly": true,
                "destOverride": ["http", "tls", "quic"],
            ],
        ]
    }

    static func inbounds(for options: RunOptions) -> JSONValue {
        var list = [mixedInbound(options.inbound)]
        if let lan = lanInbound(options.inbound) { list.append(lan) }
        if let tun = options.tun { list.append(tunInbound(port: tun.port)) }
        return .array(list)
    }

    /// Pins an outbound's connections to `interface`. An interface the config already names,
    /// and outbounds that never dial out or dial this Mac, are left alone.
    public static func binding(_ outbound: JSONValue, to interface: String) -> JSONValue {
        guard case .object = outbound else { return outbound }
        switch outbound["protocol"]?.stringValue {
        case "blackhole", "dns", "loopback": return outbound
        default: break
        }
        if let address = serverAddress(of: outbound), isLoopback(address) { return outbound }
        return updatingSockopts(outbound) { sockopt in
            if let existing = sockopt["interface"]?.stringValue, !existing.isEmpty { return nil }
            return sockopt.setting("interface", to: .string(interface))
        }
    }

    static let xhttpKeys = ["xhttpSettings", "splithttpSettings"]

    /// An XHTTP stream can download over a connection of its own, to another address, with its
    /// own `sockopt`: `downloadSettings`, also inside `extra`. Xray gives it the main stream's
    /// `sockopt` only when that says `penetrate`, so what the app sets there is set here too.
    static func downloadStreams(of outbound: JSONValue) -> [JSONValue] {
        guard let stream = outbound["streamSettings"] else { return [] }
        return xhttpKeys.compactMap { stream[$0] }.flatMap { xhttp in
            [xhttp["downloadSettings"], xhttp["extra"]?["downloadSettings"]].compactMap { download -> JSONValue? in
                guard case .object = download else { return nil }
                return download
            }
        }
    }

    /// Applies `change` to the `sockopt` of the outbound's stream and of every download stream;
    /// `change` returns nil to leave one as it is. An outbound nothing changed in comes back as it was.
    static func updatingSockopts(_ outbound: JSONValue, _ change: (JSONValue) -> JSONValue?) -> JSONValue {
        var changed = false
        var stream = outbound["streamSettings"] ?? [:]
        if let sockopt = change(stream["sockopt"] ?? [:]) {
            stream = stream.setting("sockopt", to: sockopt)
            changed = true
        }
        func download(in container: JSONValue) -> JSONValue {
            guard let settings = container["downloadSettings"], case .object = settings,
                  let sockopt = change(settings["sockopt"] ?? [:]) else { return container }
            changed = true
            return container.setting("downloadSettings", to: settings.setting("sockopt", to: sockopt))
        }
        for key in xhttpKeys {
            guard var xhttp = stream[key], case .object = xhttp else { continue }
            xhttp = download(in: xhttp)
            if let extra = xhttp["extra"], case .object = extra { xhttp = xhttp.setting("extra", to: download(in: extra)) }
            stream = stream.setting(key, to: xhttp)
        }
        return changed ? outbound.setting("streamSettings", to: stream) : outbound
    }

    /// `binding` applied to every outbound of a full config.
    public static func bindingOutbounds(of config: JSONValue, to interface: String) -> JSONValue {
        guard case .array(let outbounds)? = config["outbounds"] else { return config }
        return config.setting("outbounds", to: .array(outbounds.map { binding($0, to: interface) }))
    }

    static func serverAddress(of outbound: JSONValue) -> String? {
        let settings = outbound["settings"]
        return settings?["address"]?.stringValue
            ?? settings?["vnext"]?[0]?["address"]?.stringValue
            ?? settings?["servers"]?[0]?["address"]?.stringValue
    }

    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h == "::1" || h.hasPrefix("127.")
    }

    /// Config for the privileged forwarder: a TUN interface that takes over the system routes
    /// and hands every connection to the core on `corePort`. It is the only config that runs
    /// as root, so it carries nothing from a server or a subscription.
    public static func tunForwarder(interfaceName: String, corePort: Int, logLevel: XrayLogLevel = .warning) -> JSONValue {
        [
            "log": ["loglevel": .string(logLevel.rawValue), "access": "none"],
            "inbounds": [[
                "tag": "tun",
                "protocol": "tun",
                "settings": [
                    "name": .string(interfaceName),
                    "mtu": 1500,
                    "autoSystemRoutingTable": ["0.0.0.0/0", "::/0"],
                    "autoOutboundsInterface": "auto",
                ],
                // Not route-only: the name an app asked for replaces the address it resolved,
                // so the core routes by domain and a poisoned DNS answer does no harm.
                "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"]],
            ]],
            // Everything goes to the core, DNS included (see `tunDNS`): nothing here leaves directly.
            // The app rules (`TunApps.awkProgram`) only choose which SOCKS user it arrives as.
            "outbounds": [TunApps.coreOutbound(tag: "core", user: TunApps.noApp, corePort: corePort)],
        ]
    }

    public static let tunDNSTag = "v2mac-dns-out"
    static let bootstrapTag = "v2mac-bootstrap"
    static let bootstrapDNSTag = "v2mac-bootstrap-dns"

    /// Spec 9.5, DNS. Every lookup that enters the TUN, whichever resolver it was sent to, is
    /// answered by the core's own resolver, which asks through the proxy like any other traffic.
    /// The core cannot use the system resolver for its server's own name: that lookup would come
    /// back through the TUN and wait for the server it is trying to find. So outbounds that dial
    /// a name resolve it with the core's resolver, which asks the network's resolvers for exactly
    /// those names, on the physical interface. A `localhost` resolver would loop the same way and
    /// is dropped.
    static func tunDNS(_ config: JSONValue, tun: TunLink) -> JSONValue {
        guard case .array(let outbounds)? = config["outbounds"] else { return config }
        let names = Array(Set(outbounds.flatMap(dialedNames))).sorted()
        // Freedom outbounds that others dial through resolve those servers' names for them.
        let dialers = Set(outbounds.compactMap { $0["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue })
        var wired = outbounds.map { outbound -> JSONValue in
            let isDialer = outbound["protocol"]?.stringValue == "freedom" && dialers.contains(outbound["tag"]?.stringValue ?? "")
            return dialedNames(outbound).isEmpty && !isDialer ? outbound : resolvingWithCore(outbound)
        }
        wired.append(["tag": .string(tunDNSTag), "protocol": "dns"])

        var dns = config["dns"] ?? ["queryStrategy": "UseIP", "enableParallelQuery": true]
        var servers = (dns["servers"]?.arrayValue ?? []).filter { server in
            (server.stringValue ?? server["address"]?.stringValue)?.lowercased() != "localhost"
        }
        if servers.isEmpty { servers = dohServers.map { .string($0) } }
        var rules: [JSONValue] = [["type": "field", "inboundTag": .array([.string(tunInboundTag)]), "port": "53", "outboundTag": .string(tunDNSTag)]]
        if !names.isEmpty {
            let only: JSONValue = .array(names.map { .string("full:\($0)") })
            servers = tun.resolvers.map { ["address": .string($0), "domains": only, "skipFallback": true, "tag": .string(bootstrapDNSTag)] } + servers
            wired.append(binding(["tag": .string(bootstrapTag), "protocol": "freedom"], to: tun.outboundInterface))
            rules.insert(["type": "field", "inboundTag": .array([.string(bootstrapDNSTag)]), "outboundTag": .string(bootstrapTag)], at: 0)
        }
        dns = dns.setting("servers", to: .array(servers))

        let routing = config["routing"] ?? [:]
        let original = routing["rules"]?.arrayValue ?? []
        let apps = TunApps.entries(in: original)
        let userRules = original.flatMap { rule -> [JSONValue] in
            guard let processes = rule["process"]?.arrayValue?.compactMap(\.stringValue), !processes.isEmpty else { return [rule] }
            // Spec 9.5: on `tun-in` the core sees the root forwarder, not the app. The forwarder
            // looks the app up and arrives as the SOCKS user of the entry it matched, so the rule's
            // TUN copy matches those users instead, in the same place in the order.
            let explicit = (rule["inboundTag"]?.arrayValue).flatMap { $0.isEmpty ? nil : $0 }
            let directTags = (explicit ?? portInboundTags.map { .string($0) }).filter { $0 != .string(tunInboundTag) }
            var out: [JSONValue] = directTags.isEmpty ? [] : [rule.setting("inboundTag", to: .array(directTags))]
            let users = apps.filter { found in processes.contains { TunApps.implies(found, $0) } }
            if explicit?.contains(.string(tunInboundTag)) ?? true, !users.isEmpty {
                var copy = rule.objectValue ?? [:]
                copy["process"] = nil
                // Xray wants unique tags; `RuleTag.ruleID` still reads the rule from this one.
                if let tag = rule["ruleTag"]?.stringValue, !directTags.isEmpty { copy["ruleTag"] = .string(tag + "-tun") }
                out.append(JSONValue.object(copy)
                    .setting("inboundTag", to: [.string(tunInboundTag)])
                    .setting("user", to: .array(users.map { .string($0) })))
            }
            return out
        }
        return config
            .setting("inbounds", to: .array((config["inbounds"]?.arrayValue ?? []).map { inbound in
                guard inbound["tag"]?.stringValue == tunInboundTag, let settings = inbound["settings"] else { return inbound }
                return inbound.setting("settings", to: settings.setting("auth", to: "password").setting("accounts", to: TunApps.accounts(apps)))
            }))
            .setting("outbounds", to: .array(wired))
            .setting("dns", to: dns)
            .setting("routing", to: routing.setting("rules", to: .array(rules + userRules)))
    }

    /// The app entries the TUN forwarder must look for (spec 9.5), read back from a built config's
    /// `tun-in` accounts. Empty without TUN mode.
    public static func tunApps(of config: JSONValue) -> [String] {
        let tun = config["inbounds"]?.arrayValue?.first { $0["tag"]?.stringValue == tunInboundTag }
        return (tun?["settings"]?["accounts"]?.arrayValue ?? []).compactMap { $0["user"]?.stringValue }.filter { $0 != TunApps.noApp }
    }

    /// Server names an outbound dials, IP addresses and this Mac's own names left out.
    static func dialedNames(_ outbound: JSONValue) -> [String] {
        dialedHosts(outbound).filter { IPv4Address($0) == nil && IPv6Address($0) == nil }
    }

    /// Server addresses an outbound dials, names and IP addresses, this Mac's own left out.
    static func dialedHosts(_ outbound: JSONValue) -> [String] {
        let settings = outbound["settings"]
        var hosts = [settings?["address"]?.stringValue]
        for list in ["vnext", "servers"] { hosts += (settings?[list]?.arrayValue ?? []).map { $0["address"]?.stringValue } }
        // WireGuard: "host:port" or "[v6]:port".
        hosts += (settings?["peers"]?.arrayValue ?? []).map { peer in
            peer["endpoint"]?.stringValue.map { endpoint in
                let host = endpoint.hasPrefix("[") ? String(endpoint.dropFirst().prefix { $0 != "]" }) : String(endpoint.prefix { $0 != ":" })
                return host
            }
        }
        // XHTTP may download from another address (spec 9.8: the kill switch must let it through).
        hosts += downloadStreams(of: outbound).map { $0["address"]?.stringValue }
        return hosts.compactMap { $0 }.filter { !$0.isEmpty && !isLoopback($0) }
    }

    /// Makes an outbound resolve the names it dials with the core's resolver (IPv4 first).
    static func resolvingWithCore(_ outbound: JSONValue) -> JSONValue {
        updatingSockopts(outbound) { sockopt in
            if let existing = sockopt["domainStrategy"]?.stringValue, existing != "AsIs" { return nil }
            return sockopt.setting("domainStrategy", to: "UseIPv4v6")
        }
    }
}
