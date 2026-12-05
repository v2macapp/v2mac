# Network features from Shadowrocket (workspace Phase N)

**Goal:** the routing, DNS and privacy features Shadowrocket has and V2Mac lacked, each built on what
Xray already does, so rules, Via, TUN, the kill switch and live switching keep working.
Source of the list: the Shadowrocket manual (github.com/LOWERTOP/Shadowrocket), compared with spec 8 and 13.

**Status (2026-12-05):** in progress, app only, nothing pushed.

## Decisions
| Feature | Decision |
|---|---|
| Block STUN | `blockSTUN` (off): a first rule sends UDP 3478, 3479, 5349 and 19302–19309 to Block, like Block QUIC. Covers traffic that reaches the core: everything in TUN mode, UDP from apps using the proxy port. Off by default because calls (FaceTime, Zoom) use STUN too. |
| Reject private answers | `dnsRejectPrivate` (off): every custom DNS server gets `unexpectedIPs: ["geoip:private"]`, so a poisoned answer (`10.10.34.x`) is dropped and the next server is asked. Local names (`.local`, `.lan`, …) are asked first of a copy of the first server without the filter. |
| Direct DNS | `dnsDirectServers` (empty): servers asked first for the domains of rules and region packs that go direct (`domains` field). Not used in Direct mode, where everything is direct already. |
| Fallback DNS | `dnsFallbackServers` (empty): asked only when every main server fails. They carry their own `tag`, so the parallel query treats them as a later group. |
| DNS through the server | `dnsThroughProxy` (off): main and fallback servers' queries leave through the proxy (DNS `tag` + an `inboundTag` rule). Direct DNS stays direct. Ignored in Direct mode. |
| Client subnet | `dnsClientSubnet` (empty): Xray `clientIp`, an IPv4 or IPv6 address. |
| Hosts | `dnsHosts` (empty): one per line, `name = 1.2.3.4` (`hosts`) or `name = server:<dns>` (a server for that name only). `*.name` covers subdomains. |
| DNS log | `logDNS` (off), Settings → General → Diagnostics: Xray `log.dnsLog`, lines in the Logs window. |
| All DNS options | Live under "Use custom DNS": they need the core's own resolver, which that switch turns on. |
| Upstream proxy | `upstreamProxy*` (off): SOCKS5 or HTTP host and port, optional user and password (secret store). Every server outbound dials through it (`dialerProxy`); it dials through the fragment dialer when that is on. Kill switch allows its host. |
| Proxy chain | A share-link server or a whole subscription can "Connect through" another share-link server (`Profile.chainID`, `ServerGroup.chainID`; the server's own setting wins). The hop is an outbound the server dials through; it survives subscription updates. Used for the connection, Via and tests. Full configs neither chain nor serve as hops. |
| Group balancing | `Rule.Via.balance` (nil = Fastest): Fastest (`leastPing`), Random (`random`), Round robin (`roundRobin`) for Via groups. Optional, so old rules decode. |
| Remote rule sets | A rule's host item that is an `https://` URL is a list: downloaded (10 MB cap) to `rulesets/`, read with `RuleMatchers` (Clash, Surge `RULE-SET`/`DOMAIN-SET`, plain, hosts, Adblock), refreshed when older than a day, and expanded in place at connect time. An older V2Mac sees a host it cannot read and skips it, so downgrades keep the rest. |
| Scenes | `scenes` (empty): Wi-Fi name → routing mode, plus a mode for other networks (or "Keep"). Applied at connect and on every network change. Reading the Wi-Fi name needs Location permission, asked when the first scene is added. |
| Subscription DNS | `subscriptionDNS` (empty = system): a DoH URL. V2Mac's own direct requests (subscriptions, update checks, region packs, rule sets) then resolve through it (`NWParameters.PrivacyContext.default`). Through the proxy, names are resolved by the server anyway. |

## Tasks
- [x] N1 DNS and privacy: Block STUN, reject private answers, direct and fallback DNS, DNS through the server, client subnet, hosts, DNS log.
- [ ] N2 Upstream proxy.
- [ ] N3 Proxy chain.
- [ ] N4 Group balancing.
- [ ] N5 Remote rule sets.
- [ ] N6 Scenes.
- [ ] N7 Subscription DNS.

Each task: package code and tests, app settings and UI, strings in every app language, spec, wiki, one commit.

## Done when
Every task is checked, `swift test` and the state tests pass, and each feature has been seen working in the dev build.
