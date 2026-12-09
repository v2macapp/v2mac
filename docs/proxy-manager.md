# Proxy Manager (workspace Phase P)

**Goal:** one place to create local proxies. Each proxy has its own port, a target server and its
own rule profile, so traffic can be split by port: one set of rules for the system proxy, other
sets for browser extensions (SmartProxy, SwitchyOmega), Telegram, a second browser, and so on.
It replaces Proxy Servers (spec 12.13) and fixes issue #6 (an extension's traffic cannot be told
apart from the system proxy's on the one `mixed-in` port).

**Status (2026-12-10):** built (P0–P6), not released. Open: the live "Done when" checks with real
servers, and a proxy picker in the Rules window's tester (the package's `RuleTester` already takes an
inbound tag). Migration turned out empty: 12.13 proxies were never saved, so none survive an update.

## Decisions
| Topic | Decision |
|---|---|
| What a proxy is | A saved `ProxyEndpoint`: name, port, Allow LAN with an optional username and password (secret store), target, rule profile, routing mode, Everything else, on/off. Saved in settings (`proxyEndpoints`) and restored at launch, unlike 12.13. |
| Target "Active server" | Lives inside the main core as an extra `mixed` inbound `px-<id>`. It follows server switches for free (the live `proxy` outbound swap) and stops when the main connection disconnects. |
| Target "This server" | Its own Xray process, as 12.13 does now (`ProxyServerService`, `run/proxy-<port>/`): runs without the main connection, a crash stays inside it, its server is let through the kill switch. Can also name a group: its fastest live server, through a balancer. |
| Rule profile | Each proxy picks a named rule profile (`ruleProfilesV2`) or "Same as main". Plus a routing mode (Global, Bypass regions, Direct) and Everything else, so "region bypass, then the server" (issue #6) is one choice. |
| Compiling rules | `Rule.xrayRules` and the region-pack rules gain an `inboundTags` limit. Inside the main core, a proxy's rules carry `inboundTag: ["px-<id>"]` and come before the main rules; their tags get a `-px<id>` suffix (Xray refuses repeated tags), as the `-port` copies do. Via balancers are shared by target (one balancer per group per core), so two profiles sending to one group do not duplicate observatories. A standalone proxy compiles its profile as the main core does, with no inbound limit. |
| Built-ins | Local network direct, Block QUIC and Block STUN apply to every proxy. "Apps using the proxy port" (`proxyClientsRoute`) stays for the main port; once a proxy can be made for extensions, the Settings text points to the Proxy Manager. |
| Ports | Checked like the main port: in use, the main port, other proxies' ports. A clash offers the next free port. The main port is not in the list and keeps its own setting. |
| Editing | Changing a proxy that runs in the main core restarts the main core once (all connections through it drop); the editor says so before Save. A standalone proxy restarts alone. |
| Migration | Proxy Servers that are running when the update lands become "This server" proxies, on, with their ports. The 12.13 sheet (Create Proxy Servers…, ⇧⌘P) stays as a shortcut that adds proxies here. |
| Stats | Traffic per proxy from the inbound counters (`inbound>>>px-<id>>>>traffic`) for in-core proxies and from each process's metrics for standalone ones. The Connections window gets a Proxy column and a filter. |
| TUN, kill switch | Unchanged rules: standalone proxies bind to the physical interface in TUN mode; every pinned server (and the servers of its profile's Via rules) is allowed through the kill switch. |

## Where it appears
- **Main window:** a **Proxies** glass button in the tools at the foot of the sidebar (bottom left,
  `SidebarTools`), beside Connections, with a badge showing how many are running (red when one failed).
  It opens the Proxy Manager window (`proxies`, `ProxyManagerWindow`).
- **Menu bar panel:** an icon-only **Proxies** button in the bottom row (`MenuBarPanel`), next to
  the Connections button, opening the same window. The existing Proxy Servers card in the panel
  becomes a compact list of running proxies (copy address, stop).
- **Window:** a list of proxies (name, address, target, profile, state, traffic), a switch per row,
  **+** to add, and an editor sheet that only picks from what exists: servers and groups, rule
  profiles, modes. "Edit profile…" opens the Rules window on that profile; no rule editing here.
- **Servers menu:** a **Proxies** submenu (running ones, Open Proxy Manager…).
- Rows in the server list keep their port badge for servers a proxy is pinned to.

## Tasks
- [x] P0 Spike: two `mixed` inbounds in one core with `inboundTag`-limited rules and a shared balancer; check rule order, sniffing per inbound, metrics per inbound, and the live outbound swap with them present.
- [x] P1 Package: `ProxyEndpoint` value type, `inboundTags` on `Rule.xrayRules` and region rules, `ConfigBuilder` adds in-core proxies with tag suffixes; tests in `RoutingTests` and `ConfigBuilderTests` (two profiles, same Via group, Direct mode, full configs).
- [x] P2 App: `ProxyManager` state (saved list, start/stop, restore at launch, port checks), standalone proxies through `ProxyServerService`, migration from 12.13.
- [x] P3 UI: Proxy Manager window and editor, the Proxies button in the sidebar tools and in the menu bar panel's bottom row next to Connections, the panel card, the Servers submenu, `-debugWindowRequest proxies` for snapshots.
- [x] P4 Stats: traffic per proxy, Proxy column and filter in the Connections window, `RuleTester` takes a proxy ("where does it go through this port"; package only, no UI yet).
- [x] P5 Outside the window: CLI (`v2mac proxy list|add|rm|start|stop`), Shortcuts actions, notifications for a failed proxy.
- [x] P6 Docs and release: spec section (replacing 12.13), every language's strings, wiki pages in every language, README feature line, reply on issue #6 (drafted, posted only on the user's word).

## Done when
- A proxy for "Active server" with a Bypass-regions profile and the system proxy on: the browser follows the main rules, an extension pointed at the proxy's port follows its profile (checked in the access log by `px-<id>` and rule tag).
- A pinned proxy runs with the main connection off, survives a relaunch, and passes the kill switch.
- Package and state tests green; snapshots of the window, the sidebar button and the menu bar panel in English and an RTL language.
