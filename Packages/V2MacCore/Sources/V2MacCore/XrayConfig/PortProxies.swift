import Foundation


/// A saved local proxy of the Proxy Manager (spec 12.13): its own port, target and rule profile.
public struct ProxyEndpoint: Codable, Sendable, Hashable, Identifiable {
    public enum Target: Codable, Sendable, Hashable {
        /// Inside the main core, following the connected server.
        case activeServer
        /// Its own core with this server.
        case server(UUID)
        /// Its own core with the group's fastest live server.
        case group(UUID)

        public var isPinned: Bool { self != .activeServer }
    }

    public var id = UUID()
    public var name: String
    public var port: Int
    public var allowLAN = false
    /// The password is kept in the secret store under `passwordKey`.
    public var username = ""
    public var target: Target = .activeServer
    /// The server's or group's name when it was picked, for a target that no longer exists.
    public var targetName = ""
    /// A rule profile's id; nil uses the main rules.
    public var ruleProfile: UUID?
    public var mode: RoutingMode = .global
    /// Where traffic no rule matches goes; nil leaves it to the mode.
    public var unmatched: CustomRule.Action?
    public var enabled = true

    public init(id: UUID = UUID(), name: String, port: Int, allowLAN: Bool = false, username: String = "",
                target: Target = .activeServer, targetName: String = "", ruleProfile: UUID? = nil,
                mode: RoutingMode = .global, unmatched: CustomRule.Action? = nil, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.port = port
        self.allowLAN = allowLAN
        self.username = username
        self.target = target
        self.targetName = targetName
        self.ruleProfile = ruleProfile
        self.mode = mode
        self.unmatched = unmatched
        self.enabled = enabled
    }

    /// The inbound's tag in the main core and in stats: `px-` and the id's first eight digits.
    public var tag: String { "px-" + id.uuidString.prefix(8).lowercased() }
    public var passwordKey: String { "proxyEndpoint-\(id.uuidString)" }
    public var listenAddress: String { allowLAN ? "0.0.0.0" : "127.0.0.1" }
    public var address: String { "127.0.0.1:\(port)" }

    public static func decode(_ json: String) -> [ProxyEndpoint] {
        (try? JSONDecoder().decode([ProxyEndpoint].self, from: Data(json.utf8))) ?? []
    }

    public static func encode(_ list: [ProxyEndpoint]) -> String {
        (try? JSONEncoder().encode(list)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// The first port from `first` that is not in `taken` and that `isFree` accepts.
    public static func nextFreePort(from first: Int, taken: Set<Int>, isFree: (Int) -> Bool) -> Int? {
        (max(first, 1024)...65535).first { !taken.contains($0) && isFree($0) }
    }
}

/// An "Active server" proxy as the main core runs it: an extra inbound whose traffic follows its
/// own rules, ahead of the main ones.
public struct PortProxy: Sendable, Hashable {
    public var tag: String
    public var inbound: InboundSettings
    public var plan: RoutingPlan
    public var rules: [Rule]
    public var unmatchedRoute: CustomRule.Action?

    public init(tag: String, inbound: InboundSettings, plan: RoutingPlan, rules: [Rule], unmatchedRoute: CustomRule.Action? = nil) {
        self.tag = tag
        self.inbound = inbound
        self.plan = plan
        self.rules = rules
        self.unmatchedRoute = unmatchedRoute
    }
}

extension ConfigBuilder {
    /// One `mixed` inbound: loopback only, or every address with the credentials when both are set.
    static func portProxyInbound(_ proxy: PortProxy) -> JSONValue {
        var settings: JSONValue = ["udp": true, "auth": "noauth"]
        if proxy.inbound.allowLAN, proxy.inbound.hasCredentials {
            settings = settings.setting("auth", to: "password")
                .setting("accounts", to: [["user": .string(proxy.inbound.username ?? ""), "pass": .string(proxy.inbound.password ?? "")]])
        }
        return [
            "tag": .string(proxy.tag),
            "listen": .string(proxy.inbound.listenAddress),
            "port": .number(Double(proxy.inbound.port)),
            "protocol": "mixed",
            "settings": settings,
            "sniffing": ["enabled": true, "routeOnly": true, "destOverride": ["http", "tls", "quic"]],
        ]
    }

    /// A rule that only names a network: the end of a list.
    static func isCatchAll(_ rule: JSONValue) -> Bool {
        rule["network"]?.stringValue == "tcp,udp" && ["domain", "ip", "port", "process", "protocol", "inboundTag"].allSatisfy { rule[$0] == nil }
    }

    /// The main sections with each port proxy's rules in front, limited to its inbound. Each list
    /// ends in a catch-all, so a proxy's traffic never reaches the main rules. The core's own DNS
    /// rules stay with the main list. IP rules of any proxy make the strategy `IPOnDemand`: it
    /// resolves only at an IP rule, whose inbound condition is checked first.
    static func routingSectionsWithProxies(for plan: RoutingPlan, custom: CustomRules) -> (routing: JSONValue, dns: JSONValue?) {
        let main = routingSections(for: plan, custom: custom)
        guard !custom.portProxies.isEmpty else { return main }
        var prefix: [JSONValue] = []
        var dns = main.dns
        var needsIP = false
        for proxy in custom.portProxies {
            var own = CustomRules(rules: proxy.rules, installedApps: custom.installedApps, blockQUIC: custom.blockQUIC,
                                  unmatchedRoute: proxy.unmatchedRoute, siteTags: custom.siteTags, viaServers: custom.viaServers,
                                  blockSTUN: custom.blockSTUN)
            own.via = custom.via
            let sections = routingSections(for: proxy.plan, custom: own)
            var rules = (sections.routing["rules"]?.arrayValue ?? []).filter { $0["inboundTag"] == nil }
            if !(rules.last.map(isCatchAll) ?? false) {
                rules.append(["type": "field", "ruleTag": .string(RuleTag.modePrefix + "end"), "network": "tcp,udp", "outboundTag": .string(proxyTag)])
            }
            prefix += rules.map {
                $0.setting("inboundTag", to: [.string(proxy.tag)])
                    .setting("ruleTag", to: .string(($0["ruleTag"]?.stringValue ?? "") + "-" + proxy.tag))
            }
            needsIP = needsIP || sections.routing["domainStrategy"]?.stringValue != "AsIs"
            dns = dns ?? sections.dns
        }
        var routing = main.routing.setting("rules", to: .array(prefix + (main.routing["rules"]?.arrayValue ?? [])))
        if needsIP { routing = routing.setting("domainStrategy", to: "IPOnDemand") }
        return (routing, dns)
    }

    /// A standalone proxy for a group: every rule and the mode's end that would use the server go
    /// to the group's balancer instead, which picks the fastest live member. Fails closed when
    /// they are all down.
    public static func buildGroupProxy(group: UUID, servers: [ViaServer], options: RunOptions, routing plan: RoutingPlan,
                                       custom: CustomRules = CustomRules()) throws -> JSONValue {
        let target = Rule.Via.Target.group(group)
        var custom = custom
        // Compiles to no rule; it only makes the balancer.
        custom.rules.append(Rule(name: "", action: .via(.init(target: target, name: ""))))
        custom.viaServers[target] = servers
        var config = try build(outbound: ["protocol": "blackhole"], options: options, routing: plan, custom: custom)
        guard let balancer = viaSections(plan: plan, custom: custom, options: options).routes[target]?.tag else { return config }
        let routing = config["routing"] ?? [:]
        var rules = (routing["rules"]?.arrayValue ?? []).map { rule -> JSONValue in
            guard rule["outboundTag"]?.stringValue == proxyTag else { return rule }
            return rule.removing("outboundTag").setting("balancerTag", to: .string(balancer))
        }
        if !(rules.last.map(isCatchAll) ?? false) {
            rules.append(["type": "field", "ruleTag": .string(RuleTag.modePrefix + "end"), "network": "tcp,udp", "balancerTag": .string(balancer)])
        }
        var newRouting = routing.setting("rules", to: .array(rules))
        // A catch-all ends the first pass of IPIfNonMatch, so IP rules must resolve where they stand.
        if newRouting["domainStrategy"]?.stringValue == "IPIfNonMatch" { newRouting = newRouting.setting("domainStrategy", to: "IPOnDemand") }
        config = config.setting("routing", to: newRouting)
        return config
    }
}
