import AppIntents
import AppKit
import CoreSpotlight
import Observation
import ServiceManagement
import SwiftData
import SwiftUI
import UserNotifications
import V2MacCore
import WidgetKit
import notify

enum SidebarItem: Hashable {
    case all
    case favorites
    case group(UUID)
}

@MainActor @Observable
final class AppModel {
    let container: ModelContainer
    let logs = LogStore()
    let connection: ConnectionController
    let subscriptions: SubscriptionService
    let latency: LatencyService
    let proxyServers: ProxyServerService
    let proxies: ProxyManager
    let signIn: SignInService
    let regionPacks = RegionPackService()
    let updates = UpdateService()
    let warp = WarpService()
    let notifications = NotificationService()
    let sandbox = SandboxService()
    @ObservationIgnored private var cliService: CLIService?

    var sidebarSelection: SidebarItem = .all
    var selectedProfileIDs: Set<UUID> = []
    var searchText = ""
    var showAddSheet = false
    var addDraft = AddDraft()
    var showInspector = true
    var showRegionsSheet = false
    /// The Settings tab to show; the update buttons set it before opening Settings.
    var settingsTab: SettingsTab = .general
    /// Links from the app reveal their tab even when the user prefers simple settings.
    var settingsFromLink = false
    /// A window a notification click asked for; `WindowRequestHandler` opens it.
    var windowRequest: WindowRequest?
    /// A spot a notification points at; the view marked with `flashTarget` of that name scrolls to it and flashes.
    var focusAnchor: String?

    /// A notification click: the window, then the spot in it. `server:<id>` selects that server instead.
    func open(_ request: WindowRequest, focus: String?) {
        windowRequest = request
        if let focus, focus.hasPrefix("server:"), let id = UUID(uuidString: String(focus.dropFirst(7))) {
            reveal(id)
            return
        }
        focusAnchor = focus
        // A spot that is not on screen (an update row with nothing to show) must not flash later.
        Task {
            try? await Task.sleep(for: .seconds(3))
            if focusAnchor == focus { focusAnchor = nil }
        }
    }
    /// Spec 8.6: the Rules window's draft, shared with the Connections window and the menu bar.
    let rules = RulesStore()
    let ruleCatalog = RuleCatalog()
    /// The server editor's sheet (spec 12.7).
    var serverEditor: ServerEditorRequest?
    var cleanIPScan: CleanIPRequest?
    var proxyServersRequest: ProxyServersRequest?
    /// The Add sheet's "Enter Details Manually": the editor opens once that sheet has closed.
    var opensEditorAfterAddSheet = false
    /// A server the table should scroll to; `ServerTable` clears it once it has.
    var revealProfileID: UUID?
    /// Rows currently shown in the server table (after search); the default test target.
    var visibleProfileIDs: [UUID] = []
    /// Favorites a manual update found missing from their subscription; the main window asks
    /// whether to remove or keep them (spec 6.6).
    var missingFavoriteIDs: Set<UUID> = []

    /// Set when a change could not be written, so the main window says it will be lost.
    var saveError: String?

    var context: ModelContext { container.mainContext }

    func save() {
        do { try context.save() } catch {
            logs.append("[v2mac] Could not save changes: \(error.localizedDescription)")
            saveError = error.localizedDescription
        }
        // A server added, edited or deleted here; sent only when the sandbox's list or settings changed.
        sandbox.serversChanged()
    }

    /// The servers a mini VM can exit through, in sidebar order: custom configs first, then each
    /// subscription, servers by name within.
    private func sandboxExits() -> [Profile] {
        let profiles = ((try? context.fetch(FetchDescriptor<Profile>(sortBy: [SortDescriptor(\.name)]))) ?? [])
            .filter { p in p.config.flatMap { SandboxLink.exitOutbound($0, kind: p.kind) } != nil }
        func key(_ p: Profile) -> (Int, Int, String) { p.group.map { ($0.isManual ? 0 : 1, $0.sortIndex, p.name) } ?? (2, 0, p.name) }
        return profiles.sorted { key($0) < key($1) }
    }

    init() {
        Prefs.registerDefaults()
        // Spec 11.3: an update the last session staged but could not swap in. Nothing has started yet.
        if UpdateService.swapStagedOnLaunch() { exit(0) }
        AppPaths.prepare()
        OwnDNS.apply()
        #if DEBUG
        let demo = UserDefaults.standard.bool(forKey: "debugDemoData")
        let configuration = demo ? ModelConfiguration(isStoredInMemoryOnly: true) : ModelConfiguration(url: AppPaths.storeURL)
        #else
        let configuration = ModelConfiguration(url: AppPaths.storeURL)
        #endif
        do {
            container = try ModelContainer(for: ServerGroup.self, Profile.self, configurations: configuration)
        } catch {
            fatalError("Could not open the V2Mac database: \(error)")
        }
        #if DEBUG
        // `-debugTunCancelled YES`: every TUN start acts as if the password prompt was closed.
        let tun = UserDefaults.standard.bool(forKey: "debugTunCancelled") ? TunController(logs: logs, authorize: { _ in .cancelled }) : nil
        connection = ConnectionController(logs: logs, tun: tun)
        #else
        connection = ConnectionController(logs: logs)
        #endif
        subscriptions = SubscriptionService(container: container, connection: connection)
        latency = LatencyService(container: container)
        proxyServers = ProxyServerService(logs: logs)
        proxies = ProxyManager(processes: proxyServers)
        signIn = SignInService(connection: connection)
        ensureManualGroup()
        subscriptions.onMissingFavorites = { [weak self] ids in self?.missingFavoriteIDs.formUnion(ids) }
        let connection = self.connection
        latency.physicalInterface = { connection.testInterface }
        latency.beforeTesting = { hosts in await connection.killSwitch.allow(hosts) }
        proxyServers.outboundInterface = { connection.testInterface }
        proxyServers.beforeStarting = { hosts in await connection.killSwitch.allow(hosts) }
        let proxies = proxies
        proxies.mainPort = { connection.port }
        proxies.restartMainCore = { connection.reconnectIfRunning() }
        proxies.inCoreMetrics = { connection.isRunning ? connection.metricsPort : nil }
        proxies.inCoreState = { endpoint in
            guard connection.isRunning else { return connection.coreState == .starting ? .starting : .waiting }
            if let why = connection.skippedPortProxies[endpoint.tag] { return .failed(why) }
            return connection.runningPortProxies.contains(endpoint.tag) ? .running : .starting
        }
        connection.watcher.portProxyPorts = { Dictionary(proxies.endpoints.map { ($0.tag, $0.port) }, uniquingKeysWith: { a, _ in a }) }
        proxyServers.onAccess = { [weak self] id, seen in
            guard let self, let endpoint = proxies.endpoint(id: id) else { return }
            var seen = seen
            seen.inbound = endpoint.tag
            connection.watcher.record(seen)
        }
        connection.watcher.pinnedProxy = { [weak self] tag in
            guard let self, let endpoint = proxies.endpoints.first(where: { $0.tag == tag && $0.target.isPinned }) else { return nil }
            return (Self.profileRules(endpoint.ruleProfile), endpoint.mode, proxyServers.routings[endpoint.id] ?? [:])
        }
        connection.portProxies = { proxies.portProxies(plan: { connection.plan(for: $0) }, rules: AppModel.profileRules) }
        proxies.makeStandalone = { [weak self] endpoint, options in
            guard let self else { throw CancellationError() }
            return try await makeStandaloneProxy(endpoint, options: options)
        }
        connection.automaticCandidates = { [weak self] activeID in
            guard let self, let active = profile(id: activeID), let group = active.group else { return [] }
            return group.profiles.filter { !$0.isStale || $0.id == activeID }
                .sorted { $0.sortIndex == $1.sortIndex ? $0.id.uuidString < $1.id.uuidString : $0.sortIndex < $1.sortIndex }
                .compactMap { ActiveServer($0) }
        }
        rules.onApplied = {
            connection.reconnectIfRunning()
            // A pinned proxy's profile may have changed too.
            proxies.restartPinned { _ in true }
        }
        // A target's servers in config order, so names line up with the `-m<i>` outbounds.
        let viaProfiles: @MainActor (Rule.Via.Target) -> [Profile] = { [weak self] target in
            guard let self else { return [] }
            let profiles: [Profile] = switch target {
            case .server(let id): profile(id: id).map { [$0] } ?? []
            case .group(let id): (group(id: id)?.profiles ?? []).filter { !$0.isStale }.sorted { $0.sortIndex < $1.sortIndex }
            }
            return profiles.filter { $0.config != nil }
        }
        connection.viaServers = { targets in
            Dictionary(uniqueKeysWithValues: targets.map { t in (t, viaProfiles(t).compactMap { p in p.runnable.map { ViaServer(config: $0.config, kind: $0.kind) } }) })
        }
        connection.viaServerNames = { target in viaProfiles(target).map(\.name) }
        let latencyStore = latency.store
        connection.onAutomaticResults = { results in
            var histories: [UUID: ServerHistory]?
            if Prefs.preferStableServers { histories = [:] }
            for result in results {
                let history = try? await latencyStore.apply(id: result.id, outcome: result.outcome, kind: "real")
                histories?[result.id] = history
            }
            try? await latencyStore.flush()
            return histories
        }
        connection.onLiveProbe = { id, outcome in
            try? await latencyStore.recordLiveProbe(id: id, outcome: outcome)
        }
        let routes: () -> [FetchRoute] = {
            NetworkPolicy.routes(proxyPort: connection.isRunning ? connection.port : nil,
                                 strict: Prefs.killSwitch || connection.killSwitch.isBlocking)
        }
        regionPacks.downloadRoutes = routes
        connection.ruleSetRoutes = routes
        connection.sceneMode = {
            let scenes = Prefs.scenes
            // Without Location access every network would look like "other": scenes wait instead.
            guard !scenes.isEmpty, WiFiAccess.shared.isAllowed else { return nil }
            return scenes.mode(wifi: WiFiAccess.shared.currentSSID)
        }
        regionPacks.onChangeInUse = { connection.reconnectIfRunning() }
        updates.downloadRoutes = routes
        sandbox.downloadRoutes = routes
        // Sandbox plan §4: mini VMs exit through share-link servers and standalone JSON configs; V2Mac lets the kill switch pass them.
        sandbox.serverList = { [weak self] in
            ((self?.sandboxExits() ?? []).map { .init(id: $0.id.uuidString, name: $0.name, group: $0.group?.name) },
             connection.activeServer?.id.uuidString)
        }
        sandbox.serverSettings = { [weak self] in (self?.sandboxExits() ?? []).map(\.configJSON) }
        // A subscription update can add, remove or change servers a mini VM exits through.
        subscriptions.onUpdated = { [weak self] in self?.sandbox.serversChanged() }
        sandbox.outboundJSON = { [weak self] id in
            guard let uuid = UUID(uuidString: id), let profile = self?.profile(id: uuid),
                  let server = ActiveServer(profile), let exit = SandboxLink.exitOutbound(server.config, kind: server.kind) else { return nil }
            await connection.killSwitch.allow(KillSwitch.hosts(in: exit, kind: .outbound))
            let json = SandboxLink.outbound(exit, tag: "proxy", interface: connection.testInterface)
            return (try? json.data()).map { String(decoding: $0, as: UTF8.self) }
        }
        connection.onTunChanged = { [weak self] in self?.sandbox.serversChanged(force: true) }
        updates.isCoreRunning = { connection.isRunning }
        updates.restartCore = { connection.reconnectIfRunning() }
        warp.route = { routes().first ?? .localProxy(port: connection.port) }  // none: a closed port, nothing leaves
        warp.onAccountChanged = { if UserDefaults.standard.bool(forKey: "warpExit") { connection.reconnectIfRunning() } }
        let subscriptions = subscriptions
        warp.addServer = { try await subscriptions.addCustom($0) }
        regionPacks.startScheduler()
        proxies.restore()
        updates.startScheduler()
        Task { await updates.refreshCoreInfo() }
        cliService = CLIService(model: self)
        let packs = regionPacks
        connection.regionRoutes = { packs.usableRoutes }
        #if DEBUG
        if demo {
            setvbuf(stdout, nil, _IOLBF, 0)
            snapshotHook()
            seedDemoData()
            revealHook()
            editorHook()
            windowRequestHook()
            signInHook()
            backupHook()
            proxyServersHook()
            wireControls()
            if UserDefaults.standard.bool(forKey: "debugFakeUpdates") { updates.fakeUpdates() }
            AppDelegate.model = self
            return
        }
        #endif
        wireNotifications()
        restoreActiveServer()
        wireControls()
        watchServerIndex()
        if Prefs.reconnectOnLaunch, Prefs.wasRunning, connection.activeServer != nil {
            connection.connectActive()
        }
        subscriptions.startScheduler()
        AppDelegate.model = self
        #if DEBUG
        runDebugHooks()
        #endif
    }

    // MARK: Notifications

    /// Spec 12.6: every service reports events through a closure; the wording is decided here.
    private func wireNotifications() {
        let notifications = self.notifications
        let connection = self.connection
        notifications.onOpen = { [weak self] request, focus in self?.open(request, focus: focus) }
        notifications.onUsePort = { connection.useSuggestedPort() }
        proxies.onFailure = { endpoint, message in
            notifications.post(.proxyFailed, title: String(localized: "Proxy “\(endpoint.name)” failed"), body: message,
                               id: "proxy-\(endpoint.id.uuidString)", open: .proxies)
        }

        connection.onNotice = { notice in
            // One id: the latest state of the connection replaces the one before it.
            switch notice {
            case .failed(let server, let message):
                notifications.post(.connection, title: String(localized: "Could not connect"), body: "\(server): \(message)", id: "connection", focus: "connect")
            case .lost(let server):
                notifications.post(.connection, title: String(localized: "Connection lost"),
                                   body: String(localized: "\(server) stopped and could not be restarted."), id: "connection", focus: "connect")
            case .reconnected(let server):
                notifications.post(.reconnected, title: String(localized: "Reconnected"), body: String(localized: "Connected to \(server) again."), id: "connection", focus: "connect")
            case .portInUse(let busy, let suggested):
                notifications.post(
                    .connection, title: String(localized: "Port \(String(busy)) is in use"),
                    body: suggested.map { String(localized: "Another app is using it. V2Mac can use port \(String($0)) instead.") }
                        ?? String(localized: "Another app is using it. Choose another port in Settings."),
                    id: "connection", open: .settings(.proxy), focus: "port", usePort: suggested
                )
            case .networkGone(let name):
                notifications.post(.network, title: String(localized: "Network disconnected"),
                                   body: String(localized: "\(NetworkInterfaces.describe(name).title) is no longer connected. V2Mac uses the automatic network again."),
                                   id: "network", open: .settings(.connection), focus: "network")
            }
        }
        connection.onTrouble = { [weak self] in self?.signIn.check() }
        signIn.onNeeded = {
            notifications.post(.signIn, title: String(localized: "This network needs you to sign in"),
                               body: String(localized: "Nothing passes until you do. Click to open its page."), id: "signin", open: .signIn)
        }
        sandbox.onNotice = { kind, text in
            notifications.post(kind, title: kind.title, body: text, id: kind.rawValue, open: .settings(.sandbox), focus: "sandbox")
        }
        sandbox.onUpdateFound = { pin in
            // Once per sandbox release, like the app's own update.
            guard Prefs.announcedTag("notifiedSandboxPin") != pin.sha256 else { return }
            Prefs.setAnnouncedTag(pin.sha256, "notifiedSandboxPin")
            notifications.post(.appUpdate, title: String(localized: "Secure Sandbox (beta) update available"),
                               body: String(localized: "Open Settings to install it."), id: "sandboxUpdate", open: .settings(.sandbox), focus: "sandboxUpdate")
        }
        sandbox.checkForUpdate()
        connection.onTunFailure = { message in
            notifications.post(.tun, title: String(localized: "TUN mode stopped"), body: message, id: "tun", focus: "tun")
        }

        subscriptions.onNotice = { [weak self] notice in
            // Usage notices: the subscription in the title, what is left of time and traffic in one short line.
            @MainActor func usage(_ id: UUID, expiresAt: Date? = nil, used: Int64? = nil, total: Int64? = nil) -> String {
                let group = self?.group(id: id)
                var parts: [String] = []
                if let used = used ?? group?.usedBytes, let total = total ?? group?.totalBytes, total > 0 {
                    parts.append(String(localized: "\(String(Int(Double(used) / Double(total) * 100)) + "%") used"))
                    parts.append(String(localized: "\(ByteCountFormatter.string(fromByteCount: max(total - used, 0), countStyle: .binary)) left"))
                }
                if let date = expiresAt ?? group?.expiresAt { parts.append(Format.expiry(date, long: false).text) }
                return parts.joined(separator: " · ")
            }
            switch notice {
            case .updateFailed(let id, let group, let message):
                notifications.post(.updateFailed, title: String(localized: "Could not update \(group)"), body: message, open: .group(id), focus: "group")
            case .serversChanged(let id, let group, let added, let removed, let activeRemoved):
                var parts: [String] = []
                if added > 0 { parts.append(String(localized: "\(added) added")) }
                if removed > 0 { parts.append(String(localized: "\(removed) removed")) }
                var body = parts.joined(separator: ", ") + "."
                if activeRemoved { body += " " + String(localized: "The server in use is no longer in the subscription.") }
                notifications.post(.serversChanged, title: String(localized: "\(group) was updated"), body: body, open: .group(id), focus: "group")
            case .expiry(let id, let group, let level, let expiresAt):
                let title = level == .expired ? String(localized: "\(group) has expired") : String(localized: "\(group) expires soon")
                notifications.post(.expiry, title: title, body: usage(id, expiresAt: expiresAt), id: "expiry-\(id)", open: .group(id), focus: "group")
            case .traffic(let id, let group, let level, let used, let total):
                let title = level == .out ? String(localized: "\(group) is out of traffic") : String(localized: "\(group) is low on traffic")
                notifications.post(.traffic, title: title, body: usage(id, used: used, total: total), id: "traffic-\(id)", open: .group(id), focus: "group")
            }
        }

        updates.onFound = { found in
            // Once per release, not once per daily check.
            switch found {
            case .app(let tag):
                guard Prefs.announcedTag("notifiedAppTag") != tag else { return }
                Prefs.setAnnouncedTag(tag, "notifiedAppTag")
                notifications.post(.appUpdate, title: String(localized: "V2Mac \(VersionCompare.normalized(tag)) is available"),
                                   body: String(localized: "Open Settings to install it."), id: "appUpdate", open: .settings(.general), focus: "appUpdate")
            case .updated(let version):
                notifications.post(.appUpdate, title: String(localized: "V2Mac updated to \(version)"),
                                   body: String(localized: "Open Settings to read what changed."), id: "appUpdate", open: .settings(.general), focus: "appUpdate")
            }
        }

        latency.onFinished = { [weak self] tested, best in
            guard !NSApp.isActive else { return }
            let fastest = best.flatMap { best in self?.profile(id: best.id).map { String(localized: "Fastest: \($0.name), \(best.ms) ms.") } }
            let count = tested == 1 ? String(localized: "1 server tested.") : String(localized: "\(tested) servers tested.")
            notifications.post(.testFinished, title: String(localized: "Test finished"),
                               body: count + " " + (fastest ?? String(localized: "None answered.")), id: "test",
                               focus: best.map { "server:\($0.id.uuidString)" })
        }

        notifications.start()
    }

    // MARK: Control Center

    /// Spec 12.4: the switch in Control Center and the menu bar asks through `ControlBridge`,
    /// and is told when the connection goes on or off.
    private func wireControls() {
        guard #available(macOS 26, *) else { return }
        let connection = self.connection
        ControlBridge.handler = { on in
            switch (on, connection.phase) {
            case (true, .off), (true, .failed): connection.connectActive()
            case (false, .connecting), (false, .switching), (false, .connected): connection.disconnect()
            default: break
            }
        }
        var token: Int32 = 0
        notify_register_dispatch(ControlBridge.requestName, &token, .main) { _ in
            MainActor.assumeIsolated {
                if let connect = ControlBridge.pendingRequest() { ControlBridge.handler?(connect) }
            }
        }
        if let connect = ControlBridge.pendingRequest() { ControlBridge.handler?(connect) }
        publishControlState()
        publishWidgetStatus()
    }

    private func publishControlState() {
        guard #available(macOS 26, *) else { return }
        withObservationTracking {
            let on: Bool
            switch connection.phase {
            case .connecting, .switching, .connected: on = true
            case .off, .failed: on = false
            }
            if on != ControlBridge.isConnected {
                ControlBridge.publish(connected: on)
                ControlCenter.shared.reloadControls(ofKind: ControlBridge.kind)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.publishControlState() }
        }
    }

    /// Spec 12.4: what the desktop widget shows besides on/off.
    private func publishWidgetStatus() {
        withObservationTracking {
            var exit = ""
            if case .known(let info) = connection.exit {
                exit = ([info.flag, info.city ?? info.countryCode].compactMap { $0 } + [info.ip]).joined(separator: " ")
            }
            let phase: ControlBridge.Status.Phase = switch connection.phase {
            case .off: .off
            case .connecting, .switching: .connecting
            case .connected: .connected
            case .failed: .failed
            }
            let status = ControlBridge.Status(phase: phase, server: connection.activeServer?.name ?? "", exit: exit)
            if status != ControlBridge.status {
                ControlBridge.status = status
                WidgetCenter.shared.reloadTimelines(ofKind: ControlBridge.widgetKind)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.publishWidgetStatus() }
        }
    }

    // MARK: Reset settings

    /// Spec 13: puts one Settings tab, or all of them, back to the defaults. Servers, rules, the
    /// WARP account, language, Keychain and Touch ID choices and the login item are kept.
    func resetSettings(_ tab: SettingsTab?) {
        let tabs = tab.map { [$0] } ?? SettingsTab.allCases
        for tab in tabs {
            // First, so the system-wide changes are undone the way their switches undo them.
            switch tab {
            case .proxy:
                connection.setSystemProxyEnabled(false)
                do { try Prefs.setProxyPassword("") } catch { logs.append("[v2mac] Could not clear the proxy password: \(error.localizedDescription)") }
            case .routing: connection.setRoutingMode(.global)
            case .connection:
                connection.setKillSwitchEnabled(false); connection.setKillSwitchBlocksLAN(false)
                do { try Prefs.setUpstreamPassword("") } catch { logs.append("[v2mac] Could not clear the upstream proxy password: \(error.localizedDescription)") }
            default: break
            }
            for key in Prefs.resetKeys(tab) { UserDefaults.standard.removeObject(forKey: key) }
            if tab == .connection {
                connection.autoSelectionChanged()
                connection.tunFailurePolicyChanged()
            }
        }
        connection.reconnectIfRunning()
    }

    // MARK: Spotlight

    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var indexedServers: [ServerEntity]?

    /// Spec 12.4: servers in Spotlight and in Siri's phrases follow the list, a few seconds after
    /// a change is saved. Delay results are saved often too, so an unchanged list is not sent again.
    private func watchServerIndex() {
        NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleServerIndex() }
        }
        scheduleServerIndex()
    }

    private func scheduleServerIndex() {
        guard #available(macOS 15, *) else { return }
        indexTask?.cancel()
        indexTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            let servers = ServerEntity.all()
            guard servers != indexedServers else { return }
            indexedServers = servers
            let index = CSSearchableIndex.default()
            try? await index.deleteAppEntities(ofType: ServerEntity.self)
            try? await index.indexAppEntities(servers)
            V2MacShortcuts.updateAppShortcutParameters()
        }
    }

    // MARK: Active server

    private func restoreActiveServer() {
        guard let id = Prefs.activeProfileID, let profile = profile(id: id) else { return }
        connection.setActive(ActiveServer(profile))
    }

    /// Opens the list the active server belongs to, with its row selected and scrolled into view.
    func revealActiveServer() {
        if let id = connection.activeServer?.id { reveal(id) }
    }

    func reveal(_ id: UUID) {
        guard let profile = profile(id: id) else { return }
        // A search could be hiding the row.
        searchText = ""
        sidebarSelection = profile.group.map { .group($0.id) } ?? .all
        selectedProfileIDs = [id]
        revealProfileID = id
    }

    func profile(id: UUID) -> Profile? {
        try? context.fetch(FetchDescriptor<Profile>(predicate: #Predicate { $0.id == id })).first
    }

    func group(id: UUID) -> ServerGroup? {
        try? context.fetch(FetchDescriptor<ServerGroup>(predicate: #Predicate { $0.id == id })).first
    }

    func activate(_ profile: Profile) {
        guard let server = ActiveServer(profile) else { return }
        // A removed-upstream server is kept only while it is active or a favorite (spec 6.4).
        let staleDescriptor = FetchDescriptor<Profile>(predicate: #Predicate { $0.isStale && !$0.isFavorite })
        for stale in (try? context.fetch(staleDescriptor)) ?? [] where stale.id != profile.id {
            context.delete(stale)
        }
        save()
        connection.activate(server)
    }

    func activate(profileID: UUID) {
        if let p = profile(id: profileID) { activate(p) }
    }

    // MARK: Groups

    /// The Custom Configs group is always in the sidebar, also before anything was pasted.
    private func ensureManualGroup() {
        let groups = (try? context.fetch(FetchDescriptor<ServerGroup>())) ?? []
        guard !groups.contains(where: \.isManual) else { return }
        // Kept ahead of the subscriptions, whose indexes start at 0.
        let group = ServerGroup(name: ServerGroup.manualName, subscriptionURL: "", sortIndex: -1)
        group.autoUpdateEnabled = false
        context.insert(group)
        save()
    }

    /// Disabling removes a subscription's servers and keeps only its name and URL; enabling fetches them again.
    func setDisabled(_ group: ServerGroup, _ disabled: Bool) {
        if disabled {
            if let active = connection.activeServer, group.profiles.contains(where: { $0.id == active.id }) {
                connection.disconnect()
                connection.setActive(nil)
            }
            selectedProfileIDs.subtract(group.profiles.map(\.id))
            for profile in group.profiles { context.delete(profile) }
            group.lastUpdatedAt = nil
        }
        group.isDisabled = disabled
        save()
        sandbox.serversChanged()
        guard !disabled else { return }
        let id = group.id
        Task {
            await subscriptions.update(groupID: id, viaProxy: Prefs.subscriptionUpdateViaProxy && connection.isRunning)
            sandbox.serversChanged()
        }
    }

    /// Deletes a subscription. The Custom Configs group only loses its servers and stays in the sidebar.
    func deleteGroup(_ group: ServerGroup) {
        if let active = connection.activeServer, group.profiles.contains(where: { $0.id == active.id }) {
            connection.disconnect()
            connection.setActive(nil)
        }
        if group.isManual {
            selectedProfileIDs.subtract(group.profiles.map(\.id))
            for profile in group.profiles { context.delete(profile) }
        } else {
            if sidebarSelection == .group(group.id) { sidebarSelection = .all }
            context.delete(group)
        }
        save()
    }

    /// ⌘V in the main window: text, or a picture with QR codes in it (a screenshot).
    func pasteFromClipboard() {
        let pasteboard = NSPasteboard.general
        if let text = pasteboard.string(forType: .string) {
            importText(text)
        } else if let image = NSImage(pasteboard: pasteboard) {
            importImage(image)
        }
    }

    /// A file dropped on the window or opened with V2Mac: a backup, configs as text, or a picture
    /// of QR codes.
    func importFile(_ url: URL) {
        if url.pathExtension.lowercased() == Backup.fileExtension { return BackupFlow.restore(self, from: url) }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < 5_000_000 else { return }
        if let image = NSImage(contentsOf: url), image.isValid {
            importImage(image)
        } else if let text = try? String(contentsOf: url, encoding: .utf8) {
            importText(text)
        }
    }

    private func importImage(_ image: NSImage) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let found = QRCodeReader.messages(in: cgImage)
        if found.isEmpty {
            addDraft = AddDraft(kind: .custom, error: String(localized: "No QR code was found in the picture."))
            showAddSheet = true
        } else {
            importText(found.joined(separator: "\n"))
        }
    }

    /// A link opened from another app: `v2mac://install-config?url=<subscription>&name=<name>`
    /// from a provider's page, or a server's share link (`vless://…`). Both open the Add sheet
    /// filled in, so nothing is added without the user seeing it.
    func open(_ url: URL) {
        // From the Control Center switch while V2Mac was not running (`ControlBridge`).
        if url.scheme?.lowercased() == "v2mac", url.host() == "connect" {
            if case .off = connection.phase { connection.connectActive() }
            return
        }
        windowRequest = .main
        if url.isFileURL { return importFile(url) }
        guard !showAddSheet else { return }
        if url.scheme?.lowercased() == "v2mac" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let link = items.first(where: { $0.name == "url" })?.value, AddDraft.isSubscriptionURL(link) else { return }
            addDraft = AddDraft(kind: .subscription, url: link, name: items.first { $0.name == "name" }?.value ?? "")
        } else {
            addDraft = AddDraft(kind: .custom, configText: url.absoluteString)
        }
        showAddSheet = true
    }

    /// Configs are added straight away; a subscription URL opens the Add sheet with it filled in.
    func importText(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !showAddSheet, !text.isEmpty else { return }
        if AddDraft.isSubscriptionURL(text) {
            addDraft = AddDraft(kind: .subscription, url: text)
            showAddSheet = true
            return
        }
        Task {
            do {
                sidebarSelection = .group(try await subscriptions.addCustom(text: text))
            } catch AddSubscriptionError.alreadyAdded {
                if let existing = try? context.fetch(FetchDescriptor<ServerGroup>()).first(where: \.isManual) {
                    sidebarSelection = .group(existing.id)
                }
            } catch {
                addDraft = AddDraft(kind: .custom, configText: text, error: error.localizedDescription)
                showAddSheet = true
            }
        }
    }

    // MARK: Backup

    /// Spec 12.9: subscriptions with their servers, pasted configs, favorites and settings.
    func makeBackup() -> Backup {
        let groups = (try? context.fetch(FetchDescriptor<ServerGroup>(sortBy: [SortDescriptor(\.sortIndex)]))) ?? []
        let defaults = UserDefaults.standard
        var settings = Dictionary(uniqueKeysWithValues: Prefs.backupKeys.compactMap { key in
            defaults.object(forKey: key).flatMap(Backup.json(fromPreference:)).map { (key, $0) }
        })
        settings["enabledRegionPacks"] = .array(regionPacks.enabledIDs.sorted().map { .string($0) })
        // v2 rules even before they were first saved here (until then they are the 1.1 list, migrated).
        settings["rules"] = .string(Rule.encode(Prefs.rules))
        settings["ruleProfilesV2"] = .string(RuleProfileV2.encode(Prefs.ruleProfiles))
        return Backup(app: Prefs.appVersion, groups: groups.map { group in
            let profiles = group.profiles.filter { !$0.isStale || $0.isFavorite }.sorted { $0.sortIndex < $1.sortIndex }
            return Backup.Group(
                name: group.name, subscriptionURL: group.subscriptionURL, autoUpdate: group.autoUpdateEnabled,
                intervalHours: group.serverIntervalHours, color: group.colorName, userAgent: group.userAgent,
                servers: profiles.compactMap { p in
                    p.config.map { config in
                        Backup.Server(profile: ParsedProfile(
                            name: p.name, kind: p.kind, protocolName: p.protocolName, address: p.address, port: p.port,
                            transport: p.transport, security: p.security, config: config, originalLink: p.originalLink, warnings: p.warnings
                        ), favorite: p.isFavorite)
                    }
                }
            )
        }, settings: settings)
    }

    /// Adds what the backup has and this Mac does not: subscriptions it lacks come with their
    /// servers, so they work before their first update; a subscription that is already here
    /// only gets its favorites back; pasted configs are added unless they are here. Settings are
    /// taken from the backup. Returns the subscriptions and servers added.
    @discardableResult
    func restore(_ backup: Backup) -> (groups: Int, servers: Int) {
        let existing = (try? context.fetch(FetchDescriptor<ServerGroup>())) ?? []
        var nextIndex = (existing.map(\.sortIndex).max() ?? -1) + 1
        var added = (groups: 0, servers: 0)
        for item in backup.groups {
            let group: ServerGroup
            if let match = existing.first(where: { $0.subscriptionURL == item.subscriptionURL }) {
                group = match
            } else {
                group = ServerGroup(name: item.name, subscriptionURL: item.subscriptionURL, sortIndex: nextIndex)
                group.autoUpdateEnabled = item.autoUpdate
                group.serverIntervalHours = item.intervalHours
                group.colorName = item.color
                group.userAgent = item.userAgent
                context.insert(group)
                nextIndex += 1
                added.groups += 1
            }
            let known = Dictionary(group.profiles.map { ($0.fingerprint, $0) }, uniquingKeysWith: { first, _ in first })
            let addsServers = group.isManual || group.profiles.isEmpty
            var index = (group.profiles.map(\.sortIndex).max() ?? -1) + 1
            for server in item.servers {
                if let profile = known[server.profile.fingerprint] {
                    if server.favorite { profile.isFavorite = true }
                } else if addsServers {
                    let profile = Profile(parsed: server.profile, sortIndex: index, group: group)
                    profile.isFavorite = server.favorite
                    context.insert(profile)
                    index += 1
                    added.servers += 1
                }
            }
        }
        save()

        let allowed = Set(Prefs.backupKeys)
        Prefs.restoringRules(from: backup.settings)
        for (key, value) in backup.settings where allowed.contains(key) {
            if let preference = Backup.preference(from: value) { UserDefaults.standard.set(preference, forKey: key) }
        }
        Prefs.migrateCustomRules()
        let packs = Set(backup.settings["enabledRegionPacks"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        for pack in regionPacks.packs where packs.contains(pack.id) && !regionPacks.enabledIDs.contains(pack.id) {
            Task { await regionPacks.enable(pack) }
        }
        // State objects that keep a setting of their own take the restored one.
        connection.setRoutingMode(Prefs.routingMode)
        connection.setTunEnabled(Prefs.tunEnabled)
        connection.setSystemProxyEnabled(Prefs.systemProxy)
        connection.setKillSwitchEnabled(Prefs.killSwitch)
        connection.reconnectIfRunning()
        return added
    }

    // MARK: Server editor

    /// Pasted configs are changed in place. A subscription's server would be replaced by the
    /// next update, so the editor saves a copy of it instead.
    /// Spec 8.4, Proxy chain. `hop` nil connects directly; for a server in a chained subscription
    /// that is stored as the server itself, so its subscription's choice no longer applies.
    func setChain(_ ids: [UUID], hop: UUID?) {
        var chains = Prefs.serverChains
        for id in ids {
            let groupHop = profile(id: id)?.group.flatMap { chains[$0.id] }
            chains[id] = hop ?? (groupHop != nil ? id : nil)
        }
        Prefs.serverChains = chains
        chainsChanged()
    }

    func setChain(group: ServerGroup, hop: UUID?) {
        var chains = Prefs.serverChains
        chains[group.id] = hop
        Prefs.serverChains = chains
        chainsChanged()
    }

    /// The running connection picks up a new chain of its server or of a Via server.
    private func chainsChanged() {
        if let id = connection.activeServer?.id, let profile = profile(id: id), let server = ActiveServer(profile), server != connection.activeServer {
            connection.setActive(server)
            connection.reconnectIfRunning()
        } else if Prefs.rules.contains(where: { if case .via = $0.action { true } else { false } }) {
            connection.reconnectIfRunning()
        }
    }

    func editServer(_ id: UUID) {
        guard let profile = profile(id: id) else { return }
        serverEditor = ServerEditorRequest(target: profile.group?.isManual == true ? .edit(id) : .copy(id))
    }

    func saveServer(_ parsed: ParsedProfile, target: ServerEditorRequest.Target) {
        switch target {
        case .edit(let id):
            guard let profile = profile(id: id) else { return }
            profile.edit(from: parsed)
            save()
            if connection.activeServer?.id == id, let server = ActiveServer(profile) {
                connection.setActive(server)
                connection.reconnectIfRunning()
            }
        case .new, .copy:
            guard let group = (try? context.fetch(FetchDescriptor<ServerGroup>()))?.first(where: \.isManual) else { return }
            let profile = Profile(parsed: parsed, sortIndex: (group.profiles.map(\.sortIndex).max() ?? -1) + 1, group: group)
            context.insert(profile)
            save()
            searchText = ""
            sidebarSelection = .group(group.id)
            selectedProfileIDs = [profile.id]
            revealProfileID = profile.id
        }
    }

    /// Only pasted configs can be removed one by one; subscription servers follow their subscription.
    func deleteProfiles(_ ids: Set<UUID>) {
        let targets = ((try? context.fetch(FetchDescriptor<Profile>())) ?? [])
            .filter { ids.contains($0.id) && $0.group?.isManual == true }
        if let active = connection.activeServer, targets.contains(where: { $0.id == active.id }) {
            connection.disconnect()
            connection.setActive(nil)
        }
        selectedProfileIDs.subtract(ids)
        for profile in targets { context.delete(profile) }
        save()
    }

    // MARK: Favorites

    func setFavorite(_ ids: Set<UUID>, _ favorite: Bool) {
        let targets = ((try? context.fetch(FetchDescriptor<Profile>())) ?? []).filter { ids.contains($0.id) }
        for profile in targets {
            profile.isFavorite = favorite
            if !favorite { releaseFavorite(profile) }
        }
        save()
    }

    /// Answers the question about favorites their subscription dropped: remove them, or keep
    /// them and stop asking.
    func resolveMissingFavorites(remove: Bool) {
        let ids = missingFavoriteIDs
        missingFavoriteIDs = []
        // One that came back in a later update is no longer part of the question.
        let targets = ((try? context.fetch(FetchDescriptor<Profile>(predicate: #Predicate { $0.isFavorite && $0.isStale }))) ?? [])
            .filter { ids.contains($0.id) }
        for profile in targets {
            if remove {
                profile.isFavorite = false
                releaseFavorite(profile)
            } else {
                profile.keptAfterRemoval = true
            }
        }
        save()
    }

    /// A server its subscription dropped was only there as a favorite: it goes with the star,
    /// unless it is the one in use (spec 6.4).
    private func releaseFavorite(_ profile: Profile) {
        profile.keptAfterRemoval = false
        missingFavoriteIDs.remove(profile.id)
        guard profile.isStale, profile.id != connection.activeServer?.id else { return }
        selectedProfileIDs.remove(profile.id)
        context.delete(profile)
    }

    func moveGroups(_ groups: [ServerGroup], from source: IndexSet, to destination: Int) {
        var reordered = groups
        reordered.move(fromOffsets: source, toOffset: destination)
        for (index, group) in reordered.enumerated() { group.sortIndex = index }
        save()
    }

    func updateSelection(viaProxy: Bool) {
        let selection = sidebarSelection
        Task {
            switch selection {
            case .all, .favorites: await subscriptions.updateAll(viaProxy: viaProxy)
            case .group(let id): await subscriptions.update(groupID: id, viaProxy: viaProxy)
            }
        }
    }

    // MARK: Latency

    /// Selected rows, or every visible row when nothing is selected.
    func testTargets() -> [UUID] {
        // The selection outlives a group switch or search, so a hidden selected row doesn't count.
        let selected = visibleProfileIDs.filter(selectedProfileIDs.contains)
        return selected.isEmpty ? visibleProfileIDs : selected
    }

    func testReal(_ ids: [UUID]? = nil) { latency.testReal(ids ?? testTargets()) }
    func testSpeed(_ ids: [UUID]? = nil) { latency.testSpeed(ids ?? testTargets()) }
    func testTCP(_ ids: [UUID]? = nil) { latency.testTCP(ids ?? testTargets()) }

    /// Spec 12.4: the real delay of a group's servers, or of all, for Shortcuts actions. Fastest
    /// first, only those that answered; the results show in the list too.
    func measureDelays(groupID: UUID?) async -> [(id: UUID, ms: Int)] {
        let profiles = (try? context.fetch(FetchDescriptor<Profile>())) ?? []
        let targets = profiles.filter { !$0.isStale && (groupID == nil || $0.group?.id == groupID) }
            .compactMap { p in p.runnable.map { LatencyTarget(id: p.id, config: $0.config, kind: $0.kind) } }
        await latency.beforeTesting(targets.flatMap { KillSwitch.hosts(in: $0.config, kind: $0.kind) })
        let collector = AutomaticLatencyResults()
        await latency.tester(options: Prefs.latencyOptions).run(targets) { await collector.append($0) }
        let store = latency.store
        var answered: [(id: UUID, ms: Int)] = []
        for result in await collector.results {
            _ = try? await store.apply(id: result.id, outcome: result.outcome, kind: "real")
            if case .ok(let ms) = result.outcome { answered.append((result.id, ms)) }
        }
        try? await store.flush()
        return answered.sorted { $0.ms < $1.ms }
    }

    // MARK: Windows

    func openMainWindow(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate()
    }

    func openSettings(_ action: OpenSettingsAction, tab: SettingsTab? = nil) {
        settingsFromLink = tab != nil
        if let tab { settingsTab = tab == .sandbox && !SandboxService.isSupported ? .general : tab }
        NSApp.setActivationPolicy(.regular)
        action()
        NSApp.activate()
    }

    func openRules(_ openWindow: OpenWindowAction, selecting rule: UUID? = nil) {
        if let rule { rules.selection = [.rule(rule)] }
        NSApp.setActivationPolicy(.regular)
        openWindow(id: RulesWindow.windowID)
        NSApp.activate()
    }

    func openConnections(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: ConnectionsView.windowID)
        NSApp.activate()
    }

    func openProxies(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: ProxyManagerWindow.windowID)
        NSApp.activate()
    }

    func openSignIn(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: SignInWindow.windowID)
        NSApp.activate()
    }

    // MARK: Proxy Manager

    /// A rule profile's rules (spec 12.13); nil, or a profile that is gone, is the main rules.
    static func profileRules(_ id: UUID?) -> [Rule] {
        guard let id, id != Prefs.activeRuleProfile, let profile = Prefs.ruleProfiles.first(where: { $0.id == id }) else { return Prefs.rules }
        return profile.rules
    }

    /// A pinned proxy's config: its server, or its group through a balancer, with its own rules.
    private func makeStandaloneProxy(_ endpoint: ProxyEndpoint, options: RunOptions) async throws -> (config: JSONValue, hosts: [String]) {
        var custom = Prefs.customRules
        custom.rules = Self.profileRules(endpoint.ruleProfile)
        custom.proxyClientsRoute = nil
        custom.proxyClientsKeepVia = false
        custom.unmatchedRoute = endpoint.unmatched
        custom = await connection.resolving(custom)
        let plan = connection.plan(for: endpoint.mode)
        switch endpoint.target {
        case .server(let id):
            guard let server = profile(id: id).flatMap(ActiveServer.init) else {
                throw CoreError.startFailed(String(localized: "The proxy's server no longer exists."))
            }
            let config: JSONValue
            switch server.kind {
            case .outbound:
                var outbound = server.config
                if Prefs.allowInsecure, InsecureTLS.isRequested(by: outbound) { outbound = await InsecureTLS.pinning(outbound) }
                config = try ConfigBuilder.build(outbound: outbound, options: options, routing: plan, custom: custom)
            case .custom:
                config = try ConfigBuilder.buildCustom(config: server.config, options: options, routing: plan, custom: custom)
            }
            return (config, KillSwitch.hosts(in: server.config, kind: server.kind) + custom.viaHosts)
        case .group(let id):
            let servers = connection.viaServers([.group(id)])[.group(id)] ?? []
            guard !servers.isEmpty else { throw CoreError.startFailed(String(localized: "The proxy's group has no servers.")) }
            let config = try ConfigBuilder.buildGroupProxy(group: id, servers: servers, options: options, routing: plan, custom: custom)
            return (config, servers.flatMap { KillSwitch.hosts(in: $0.config, kind: $0.kind) } + custom.viaHosts)
        case .activeServer:
            throw CoreError.startFailed(String(localized: "This proxy runs in the main connection."))
        }
    }

    func openLogs(_ openWindow: OpenWindowAction) {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "logs")
        NSApp.activate()
    }

    // MARK: Debug

    #if DEBUG
    /// `-debugDemoData YES`: in-memory store with made-up servers, for README screenshots.
    private func seedDemoData() {
        let uuid = "b831381d-6324-4d53-ad4f-8cda48b30811"
        let key = "jmsHqm9I9NJN3d3cZmhU6iM3sFM0q9D9p1tBvXkQm2E"
        let groups: [(String, Int64, Int64, Int, [(String, String, Int?)])] = [
            ("Example Cloud", 38, 100, 21, [
                ("🇩🇪 Frankfurt 01", "reality", 86), ("🇳🇱 Amsterdam 02", "vmess", 112),
                ("🇫🇮 Helsinki 01", "xhttp", 143), ("🇹🇷 Istanbul 03", "trojan", 61),
                ("🇦🇪 Dubai 01", "hysteria2", 204), ("🇸🇪 Stockholm 01", "ss", nil),
                ("🇺🇸 New York 02", "wireguard", 267), ("🇬🇧 London 01", "grpc", 98),
            ]),
            ("Demo VPN", 12, 50, 48, [
                ("🇫🇷 Paris 01", "ws", 121), ("🇯🇵 Tokyo 01", "socks", 231), ("🇨🇦 Toronto 01", "http", 189),
            ]),
        ]
        for (gi, g) in groups.enumerated() {
            let group = ServerGroup(name: g.0, subscriptionURL: "https://sub.example.com/\(gi)", sortIndex: gi)
            group.usedBytes = g.1 * 1_073_741_824
            group.totalBytes = g.2 * 1_073_741_824
            group.expiresAt = Date().addingTimeInterval(Double(g.3) * 86_400)
            group.lastUpdatedAt = Date().addingTimeInterval(-1_800)
            group.supportURL = "https://example.com/support"
            group.webPageURL = "https://example.com/account"
            context.insert(group)
            for (i, s) in g.4.enumerated() {
                let host = "node\(gi)\(i).example.com"
                // One server per supported protocol, so the list shows them all.
                let link = switch s.1 {
                case "ws": "vless://\(uuid)@\(host):443?type=ws&security=tls&sni=\(host)&path=%2Fws#\(s.0)"
                case "xhttp": "vless://\(uuid)@\(host):443?type=xhttp&security=tls&sni=\(host)&path=%2Fx#\(s.0)"
                case "grpc": "vless://\(uuid)@\(host):443?type=grpc&security=tls&sni=\(host)&serviceName=demo#\(s.0)"
                case "vmess": "vmess://\(uuid)@\(host):443?type=ws&security=tls&sni=\(host)&path=%2Fvm#\(s.0)"
                case "trojan": "trojan://demo-password@\(host):443?security=tls&sni=\(host)&type=tcp#\(s.0)"
                case "ss": "ss://\(Data("chacha20-ietf-poly1305:demo-password".utf8).base64EncodedString())@\(host):8388#\(s.0)"
                case "hysteria2": "hysteria2://demo-password@\(host):443/?sni=\(host)#\(s.0)"
                case "wireguard": "wireguard://yAnz5TF%2BlXXJte14tji3zlMNq%2Bhd2rYUIgJBgB3fBmk%3D@\(host):51820?publickey=xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg%3D&address=10.0.0.2%2F32#\(s.0)"
                case "socks": "socks5://demo:demo-password@\(host):1080#\(s.0)"
                case "http": "http://demo:demo-password@\(host):8080#\(s.0)"
                default: "vless://\(uuid)@\(host):443?type=tcp&security=reality&encryption=none&flow=xtls-rprx-vision&sni=www.microsoft.com&fp=chrome&pbk=\(key)&sid=ab12#\(s.0)"
                }
                guard let parsed = try? ShareLinkParser.parse(link) else { continue }
                let p = Profile(parsed: parsed, sortIndex: i, group: group)
                if let ms = s.2 {
                    p.delayState = .ok; p.delayMs = ms; p.delayKindRaw = "real"
                    p.speedBps = Double(40 + (i * 37) % 90) * 125_000
                } else {
                    p.delayState = .timeout; p.delayKindRaw = "real"
                }
                p.delayTestedAt = Date()
                p.isFavorite = i == 0 || (gi == 0 && i == 3)
                context.insert(p)
                // `-debugMissingFavorites YES`: one favorite its subscription dropped, with the question showing.
                if gi == 1, i == 0, UserDefaults.standard.bool(forKey: "debugMissingFavorites") {
                    p.isStale = true
                    missingFavoriteIDs.insert(p.id)
                }
            }
        }
        if UserDefaults.standard.bool(forKey: "debugShowFavorites") { sidebarSelection = .favorites }
        save()
        // `-debugSelect <part of a name>`: that server selected, so the inspector shows it.
        if let part = UserDefaults.standard.string(forKey: "debugSelect"),
           let match = (try? context.fetch(FetchDescriptor<Profile>()))?.first(where: { $0.name.contains(part) }) {
            selectedProfileIDs = [match.id]
        }
        // `-debugActivateFirst YES`: an active server, so the bar and the menu bar panel are filled in.
        if UserDefaults.standard.bool(forKey: "debugActivateFirst"),
           let first = (try? context.fetch(FetchDescriptor<Profile>()))?.first(where: { $0.name.contains("Frankfurt") }) {
            // Two earlier connections, so the panel's "Recent" list has rows.
            for name in ["Tokyo", "Paris"] {
                if let p = (try? context.fetch(FetchDescriptor<Profile>()))?.first(where: { $0.name.contains(name) }) { connection.noteRecent(p.id) }
            }
            activate(first)
        }
        if UserDefaults.standard.bool(forKey: "debugFakeRates") {
            Task {
                try? await Task.sleep(for: .seconds(3))
                connection.fakeRates()
            }
        }
    }

    /// `-debugDemoData YES -debugRevealActive YES`: a long list whose last server is the active
    /// one, then what a click on the server name in the connection bar does.
    private func revealHook() {
        guard UserDefaults.standard.bool(forKey: "debugRevealActive") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        Task {
            try? await Task.sleep(for: .seconds(2))
            let groups = (try? context.fetch(FetchDescriptor<ServerGroup>(sortBy: [SortDescriptor(\.sortIndex)]))) ?? []
            guard let group = groups.first(where: { !$0.profiles.isEmpty }),
                  let template = group.profiles.first?.originalLink.flatMap({ try? ShareLinkParser.parse($0) }) else { return }
            // `-debugRevealRow <n>` picks another filler row than the last.
            let target = UserDefaults.standard.string(forKey: "debugRevealRow").flatMap(Int.init) ?? 59
            var last: Profile?
            for i in 0..<60 {
                let p = Profile(parsed: template, sortIndex: 100 + i, group: group)
                p.name = "Filler \(i)"
                context.insert(p)
                if i == target { last = p }
            }
            save()
            connection.setActive(last.flatMap(ActiveServer.init))
            revealActiveServer()
            print("[v2mac-debug] reveal: sidebar \(sidebarSelection), selected \(selectedProfileIDs.count)")
        }
    }

    /// `-debugDemoData YES -debugEditServer new|<row>`: opens the server editor empty, or on that
    /// row of the first subscription.
    private func editorHook() {
        guard let target = UserDefaults.standard.string(forKey: "debugEditServer") else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            let groups = (try? context.fetch(FetchDescriptor<ServerGroup>(sortBy: [SortDescriptor(\.sortIndex)]))) ?? []
            let rows = groups.first { !$0.profiles.isEmpty }?.profiles.sorted { $0.sortIndex < $1.sortIndex } ?? []
            if let index = Int(target), rows.indices.contains(index) {
                editServer(rows[index].id)
            } else if target == "save", let first = rows.first, let config = first.config,
                      var draft = ServerDraft(outbound: config, name: first.name) {
                // What Save does with a subscription's server, then with the copy it made.
                setvbuf(stdout, nil, _IOLBF, 0)
                draft.name = "Edited Copy"
                draft.muxEnabled = true
                guard let parsed = try? draft.profile() else { return }
                saveServer(parsed, target: .copy(first.id))
                guard let copyID = selectedProfileIDs.first, let copy = profile(id: copyID) else { return }
                print("[v2mac-debug] editor: copy in \(copy.group?.name ?? "?"), mux \(copy.config?["mux"]?["enabled"]?.boolValue == true), link \(copy.originalLink != nil)")
                draft.name = "Edited Twice"
                draft.transport = "ws"
                draft.path = "/edited"
                guard let again = try? draft.profile() else { return }
                saveServer(again, target: .edit(copyID))
                print("[v2mac-debug] editor: now \(copy.name), \(copy.typeSummary), same row \(copy.id == copyID), rows \(copy.group?.profiles.count ?? 0)")
            } else {
                serverEditor = ServerEditorRequest(target: .new)
            }
        }
    }

    /// `-debugDemoData YES -debugBackupRoundTrip <path>`: writes a backup there, removes every
    /// server, restores the file, and prints what came back.
    private func backupHook() {
        guard let path = UserDefaults.standard.string(forKey: "debugBackupRoundTrip") else { return }
        Task {
            try? await Task.sleep(for: .seconds(1))
            @MainActor func counts() -> String {
                let groups = (try? context.fetch(FetchDescriptor<ServerGroup>())) ?? []
                let profiles = (try? context.fetch(FetchDescriptor<Profile>())) ?? []
                return "\(groups.count) groups, \(profiles.count) servers, \(profiles.filter(\.isFavorite).count) favorites"
            }
            let before = counts()
            do {
                try makeBackup().fileData().write(to: URL(fileURLWithPath: path))
                for group in (try? context.fetch(FetchDescriptor<ServerGroup>())) ?? [] where !group.isManual { context.delete(group) }
                save()
                let emptied = counts()
                let added = restore(try Backup.read(Data(contentsOf: URL(fileURLWithPath: path))))
                print("[v2mac-debug] backup: before \(before); emptied \(emptied); added \(added.groups) groups, \(added.servers) servers; after \(counts())")
                let again = restore(try Backup.read(Data(contentsOf: URL(fileURLWithPath: path))))
                print("[v2mac-debug] backup: restored twice adds \(again.groups) groups, \(again.servers) servers; \(counts())")
            } catch {
                print("[v2mac-debug] backup failed: \(error)")
            }
        }
    }

    /// `-debugSnapshot <path prefix>`: after `-debugSnapshotDelay` seconds (default 4) each open
    /// window draws itself, title bar and toolbar included, into `<prefix>-<n>.png`. The app
    /// renders its own views, so this needs no screen recording permission. Works with demo data.
    private func snapshotHook() {
        let defaults = UserDefaults.standard
        guard let prefix = defaults.string(forKey: "debugSnapshot") else { return }
        let delay = max(defaults.integer(forKey: "debugSnapshotDelay"), 4)
        Task {
            try? await Task.sleep(for: .seconds(delay))
            // Titled windows, the menu bar item (its own small window) and its panel when open.
            let windows = NSApp.windows.filter {
                $0.isVisible && ($0.styleMask.contains(.titled) || $0.className.contains("StatusBar") || $0.frame.width >= 200)
            }
            for (index, window) in windows.enumerated() {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                let png = rep.representation(using: .png, properties: [:])
                try? png?.write(to: URL(fileURLWithPath: "\(prefix)-\(index).png"))
            }
            // Frames in screen points from the top left, as synthetic clicks and System Events use them.
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let frames = windows.map { "\(Int($0.frame.minX)),\(Int(top - $0.frame.maxY)) \(Int($0.frame.width))x\(Int($0.frame.height))" }
            print("[v2mac-debug] snapshot: \(windows.count) windows: \(frames.joined(separator: " | "))")
            print("[v2mac-debug] sandbox supported: \(SandboxService.isSupported)")
            print("[v2mac-debug] layout \(NSApp.userInterfaceLayoutDirection == .rightToLeft ? "rtl" : "ltr"), localizations \(Bundle.main.preferredLocalizations)")
        }
    }

    /// `-debugSignIn <url>` (also with demo data): runs the sign-in check against that page, whose host is
    /// this Mac whatever its name, and opens the window; prints each state. `-debugSignInNoticeOnly YES`
    /// leaves the window closed.
    private func signInHook() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "debugSignIn") != nil else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        signIn.check()
        Task {
            var last: SignInService.State?
            while true {
                if signIn.state != last {
                    last = signIn.state
                    print("[v2mac-debug] sign-in \(signIn.state)")
                    if signIn.state == .needed, !defaults.bool(forKey: "debugSignInNoticeOnly") { open(.signIn, focus: nil) }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    /// `-debugWindowRequest <settings tab>|main|rules`: what a click on a notification does. Works with
    /// demo data, so `-debugSnapshot` can show a settings tab.
    private func windowRequestHook() {
        guard let target = UserDefaults.standard.string(forKey: "debugWindowRequest") else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            if let path = UserDefaults.standard.string(forKey: "debugRulesFile"),
               let text = try? String(contentsOfFile: path, encoding: .utf8), let list = Rule.decode(text) {
                rules.showForDebug(list)
            }
            // `-debugSelectRule <part of a name>` shows that rule's detail.
            if let name = UserDefaults.standard.string(forKey: "debugSelectRule"),
               let rule = rules.draft.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
                rules.selection = [.rule(rule.id)]
            }
            // `-debugFocus <anchor>` flashes that spot, as a notification click does.
            open(WindowRequest(code: ["main", RulesWindow.windowID, ConnectionsView.windowID, "proxies"].contains(target) ? target : "settings:\(target)"),
                 focus: UserDefaults.standard.string(forKey: "debugFocus"))
            try? await Task.sleep(for: .seconds(1))
            print("[v2mac-debug] window request handled: \(windowRequest == nil), settings tab \(settingsTab.rawValue)")
        }
    }

    /// `-debugSandbox install|boot|stop|probe|update|remove` (with `-debugSandboxPin <pin.json>`): downloads and
    /// installs the newest sandbox; boots its VM (and keeps it running); boots and then stops it;
    /// runs the leak probes (the report arrives as a `probe` link line); or removes it. Prints each step and the VM's states; the helper's own lines share stdout.
    private func sandboxHook(_ action: String) {
        let sandbox = self.sandbox
        let start = ContinuousClock.now
        sandbox.onEvent = { event in print("[v2mac-debug] sandbox link: \(event) after \(ContinuousClock.now - start)") }
        Task {
            await sandbox.refresh()
            guard sandbox.pin != nil else { return print("[v2mac-debug] sandbox: no release found") }
            switch action {
            case "install":
                sandbox.download()
                while case .downloading = sandbox.phase { try? await Task.sleep(for: .milliseconds(200)) }
                print("[v2mac-debug] sandbox install: \(sandbox.phase), \(sandbox.diskUsage()) bytes on disk")
            case "boot", "stop":
                sandbox.open()
                while sandbox.vmState != "running", ContinuousClock.now - start < .seconds(60) { try? await Task.sleep(for: .milliseconds(100)) }
                print("[v2mac-debug] sandbox boot: \(sandbox.vmState) after \(ContinuousClock.now - start)")
                guard action == "stop" else { return }
                await sandbox.stop()
                print("[v2mac-debug] sandbox stop: helper running \(sandbox.isRunning), after \(ContinuousClock.now - start)")
            case "probe":
                sandbox.open()
                sandbox.probe()
            case "update":
                try? await Task.sleep(for: .seconds(1)) // checkForUpdate hashes the installed helper first
                await sandbox.planUpdate()
                print("[v2mac-debug] sandbox update available: \(sandbox.updateAvailable), downloads \(sandbox.updateSize.map(String.init) ?? "?") bytes")
                sandbox.update()
                try? await Task.sleep(for: .seconds(1))
                while case .downloading = sandbox.phase { try? await Task.sleep(for: .milliseconds(200)) }
                print("[v2mac-debug] sandbox update: \(sandbox.phase), update still available: \(sandbox.updateAvailable)")
            case "remove":
                await sandbox.remove()
                print("[v2mac-debug] sandbox remove: \(sandbox.phase), folder exists \(FileManager.default.fileExists(atPath: sandbox.files.root.path))")
            default:
                print("[v2mac-debug] sandbox: unknown action \(action)")
            }
        }
    }

    /// `-debugAddSubscription <url> -debugActivateFirst YES` for scripted verification.
    private func proxyServersHook() {
        let defaults = UserDefaults.standard
        // `-debugProxyServers <n>`: the first 80 servers tested, then a proxy server
        // for each of the n fastest; prints their states.
        let proxyCount = defaults.integer(forKey: "debugProxyServers")
        if proxyCount > 0 {
            Task {
                try? await Task.sleep(for: .seconds(2))
                let all: [Profile] = (try? container.mainContext.fetch(FetchDescriptor<Profile>())) ?? []
                let demo = defaults.bool(forKey: "debugDemoData")
                if !demo { latency.testReal(all.prefix(80).map(\.id)) }
                while latency.isRunning { try? await Task.sleep(for: .seconds(1)) }
                // Made-up servers never answer: they get proxies as listed, which start but carry nothing.
                let fastest = demo ? all : all.filter { $0.delayState == .ok }.sorted { ($0.delayMs ?? .max) < ($1.delayMs ?? .max) }
                let servers = fastest.prefix(proxyCount).compactMap(ActiveServer.init)
                proxies.addPinned(Array(servers), firstPort: 20800, allowLAN: false, username: "", password: "")
                try? await Task.sleep(for: .seconds(3))
                for proxy in proxies.endpoints { print("[v2mac-debug] proxy \(proxy.port) \(proxies.state(of: proxy))") }
            }
        }
    }

    private func runDebugHooks() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let defaults = UserDefaults.standard
        snapshotHook()
        proxyServersHook()
        // `-debugIntent servers|test|fastest|exit`: runs that Shortcuts action and prints what it found.
        if let name = defaults.string(forKey: "debugIntent") {
            Task {
                try? await Task.sleep(for: .seconds(2))
                switch name {
                case "servers":
                    let groups = (try? await GroupQuery().suggestedEntities()) ?? []
                    let matches = (try? await ServerQuery().entities(matching: String(ServerEntity.all().first?.name.prefix(4) ?? ""))) ?? []
                    print("[v2mac-debug] intent servers: \(ServerEntity.all().count), groups: \(groups.map(\.name)), matching: \(matches.count)")
                case "test":
                    let results = await measureDelays(groupID: nil)
                    print("[v2mac-debug] intent test: \(results.count) answered, fastest \(results.first.map { "\($0.ms) ms" } ?? "none")")
                case "fastest":
                    _ = try? await ConnectToFastestIntent().perform()
                    print("[v2mac-debug] intent fastest: active \(connection.activeServer?.name ?? "none")")
                case "exit":
                    _ = try? await GetExitIPIntent().perform()
                    print("[v2mac-debug] intent exit: \(connection.exit)")
                default: break
                }
            }
        }
        // `-debugCleanIP YES|<transport>` opens Find Clean IP on the first server it applies to.
        if let wanted = defaults.string(forKey: "debugCleanIP") {
            let all = (try? context.fetch(FetchDescriptor<Profile>(sortBy: [SortDescriptor(\.sortIndex)]))) ?? []
            if let first = all.first(where: { $0.kind == .outbound && $0.config.flatMap(CleanIPScanner.hostName(of:)) != nil && (wanted == "YES" || $0.transport == wanted) }) {
                windowRequest = .main
                cleanIPScan = CleanIPRequest(id: first.id)
            }
        }
        if let packID = defaults.string(forKey: "debugEnablePack"), let pack = regionPacks.packs.first(where: { $0.id == packID }) {
            Task {
                await regionPacks.enable(pack)
                print("[v2mac-debug] pack \(packID): \(regionPacks.status(pack))")
                if defaults.bool(forKey: "debugActivateFirst") { connection.connectActive() }
            }
        }
        // `-debugLoginItem on|off|status`: the same calls as the "Launch at login" toggle.
        if let action = defaults.string(forKey: "debugLoginItem") {
            let service = SMAppService.mainApp
            do {
                if action == "on" { try service.register() }
                if action == "off" { try service.unregister() }
                print("[v2mac-debug] login item \(action): status \(service.status.rawValue)")
            } catch {
                print("[v2mac-debug] login item \(action) failed: \(error)")
            }
        }
        if let action = defaults.string(forKey: "debugSandbox") { sandboxHook(action) }
        signInHook()
        windowRequestHook()
        // `-debugQueueTests <part of a subscription name>`: a speed test of that subscription, then a
        // real delay test of every other server asked for while it runs, as from the menu bar and
        // then the window. Prints the live speed and what the tests left in the store.
        if let groupName = defaults.string(forKey: "debugQueueTests") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                let all = (try? container.mainContext.fetch(FetchDescriptor<Profile>())) ?? []
                let first = all.filter { $0.group?.name.localizedCaseInsensitiveContains(groupName) == true }
                let rest = all.filter { p in !first.contains { $0.id == p.id } }.map(\.id)
                latency.testSpeed(first.map(\.id))
                try? await Task.sleep(for: .milliseconds(300))
                latency.testReal(rest)
                print("[v2mac-debug] queued: speed \(first.count), real \(rest.count), total \(latency.total)")
                var last: LatencyService.LiveSpeed?
                while latency.isRunning {
                    if latency.liveSpeed != last {
                        last = latency.liveSpeed
                        if let live = last { print("[v2mac-debug] live \(live.id.uuidString.prefix(8)): \(live.bps.map(Format.rate) ?? "connecting")") }
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                let states = ((try? container.mainContext.fetch(FetchDescriptor<Profile>())) ?? []).map { "\($0.delayState.rawValue)\($0.speedBps.map { "+" + Format.rate($0) } ?? "")" }
                print("[v2mac-debug] after run: \(Dictionary(grouping: states) { $0 }.mapValues(\.count))")
            }
        }
        // `-debugListDelivered <seconds>`: what Notification Center holds after that long.
        if defaults.integer(forKey: "debugListDelivered") > 0 {
            Task {
                try? await Task.sleep(for: .seconds(defaults.integer(forKey: "debugListDelivered")))
                let delivered = await UNUserNotificationCenter.current().deliveredNotifications().map { "\($0.request.content.title): \($0.request.content.body)" }
                print("[v2mac-debug] delivered \(delivered.count): \(delivered.sorted().joined(separator: " / "))")
            }
        }
        // `-debugNotices YES`: one sample of every notification, through the same closures.
        if defaults.bool(forKey: "debugNotices") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                connection.onNotice(.failed(server: "Sample server", message: "sample reason"))
                connection.onNotice(.lost(server: "Sample server"))
                connection.onNotice(.reconnected(server: "Sample server"))
                connection.onNotice(.portInUse(busy: 10808, suggested: 10809))
                connection.onNotice(.networkGone(name: "en9"))
                signIn.onNeeded()
                connection.tun.onFailure("Sample TUN failure.")
                subscriptions.onNotice(.updateFailed(groupID: UUID(), group: "Sample", message: "sample reason"))
                subscriptions.onNotice(.serversChanged(groupID: UUID(), group: "Sample", added: 2, removed: 1, activeRemoved: true))
                subscriptions.onNotice(.expiry(groupID: UUID(), group: "Sample", level: .soon, expiresAt: Date().addingTimeInterval(2.5 * 86400)))
                subscriptions.onNotice(.traffic(groupID: UUID(), group: "Sample", level: .low, used: 85 << 30, total: 100 << 30))
                updates.onFound(.app("v9.9.9"))
                latency.onFinished(12, nil)
                try? await Task.sleep(for: .seconds(4))
                let delivered = await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.content.title)
                print("[v2mac-debug] notices: delivered \(delivered.count): \(delivered.sorted().joined(separator: " / "))")
            }
        }
        // `-debugNotify YES`: ask for permission and post one local notification.
        if defaults.bool(forKey: "debugNotify") {
            Task {
                let center = UNUserNotificationCenter.current()
                print("[v2mac-debug] notify: status before \(await center.notificationSettings().authorizationStatus.rawValue)")
                do {
                    let granted = try await center.requestAuthorization(options: [.alert, .sound])
                    print("[v2mac-debug] notify: granted \(granted), status \(await center.notificationSettings().authorizationStatus.rawValue)")
                    let content = UNMutableNotificationContent()
                    content.title = "V2Mac Dev"
                    content.body = "Test notification from the debug hook."
                    try await center.add(UNNotificationRequest(identifier: "debug-notify", content: content, trigger: nil))
                    try? await Task.sleep(for: .seconds(2))
                    print("[v2mac-debug] notify: posted, delivered \(await center.deliveredNotifications().count)")
                } catch {
                    print("[v2mac-debug] notify failed: \(error)")
                }
            }
        }
        if let manifest = defaults.string(forKey: "debugAppUpdate").flatMap(URL.init(string:)) {
            Task { await updates.debugPrepare(manifest) }
        }
        if let mode = defaults.string(forKey: "debugCoreUpdate") {
            Task {
                await updates.refreshCoreInfo()
                print("[v2mac-debug] core before: \(updates.coreVersion ?? "?")")
                await updates.checkCore()
                print("[v2mac-debug] check: \(updates.coreStatus)")
                var release: CoreRelease?
                if case .available(let r) = updates.coreStatus { release = r }
                if mode == "force", release == nil, let r = try? await CoreUpdater.discover(downloader: FileDownloader(routes: [.direct])) { release = r }
                if let release {
                    await updates.installCore(release)
                    print("[v2mac-debug] install: \(updates.coreStatus); version now \(updates.coreVersion ?? "?"); updatedCopy=\(updates.coreIsUpdatedCopy)")
                    if defaults.bool(forKey: "debugUpdateAll") {
            Task { await subscriptions.updateAll(viaProxy: false); print("[v2mac-debug] updateAll finished") }
        }
        if defaults.bool(forKey: "debugConnect") == false { connection.connectActive() }
                    try? await Task.sleep(for: .seconds(5))
                    print("[v2mac-debug] running core: \(AppPaths.coreExecutable.path)")
                    await updates.revertToBundled()
                    print("[v2mac-debug] reverted; version \(updates.coreVersion ?? "?"); updatedCopy=\(updates.coreIsUpdatedCopy)")
                }
            }
        }
        if defaults.bool(forKey: "debugConnect") { connection.connectActive() }
        if defaults.bool(forKey: "debugUseSuggestedPort") {
            Task {
                try? await Task.sleep(for: .seconds(4))
                connection.useSuggestedPort()
            }
        }
        if defaults.bool(forKey: "debugSwitchTest") {
            // Connects to one share-link server, then picks another: the second should be a live switch.
            Task {
                let all = (try? context.fetch(FetchDescriptor<Profile>(sortBy: [SortDescriptor(\.sortIndex)]))) ?? []
                let servers = all.filter { $0.kind == .outbound }.sorted { ($0.delayMs ?? .max) < ($1.delayMs ?? .max) }
                guard servers.count >= 2 else { print("[v2mac-debug] switch test: needs two share-link servers"); return }
                self.activate(servers[0])
                for _ in 0..<40 where !connection.isRunning { try? await Task.sleep(for: .milliseconds(250)) }
                print("[v2mac-debug] switch test: first server up, running=\(connection.isRunning)")
                self.activate(servers[1])
                try? await Task.sleep(for: .seconds(2))
                print("[v2mac-debug] switch test: after second server, phase=\(connection.phase)")
            }
        }
        // `-debugAddCustom YES`: a few made-up servers of different protocols in Custom Configs, for
        // trying the lists by hand with the dev build's own data. They do not connect anywhere.
        if defaults.bool(forKey: "debugAddCustom") {
            let uuid = "b831381d-6324-4d53-ad4f-8cda48b30811"
            let key = "jmsHqm9I9NJN3d3cZmhU6iM3sFM0q9D9p1tBvXkQm2E"
            let links = [
                "vless://\(uuid)@custom1.example.com:443?type=tcp&security=reality&encryption=none&flow=xtls-rprx-vision&sni=www.microsoft.com&fp=chrome&pbk=\(key)&sid=ab12#🇩🇪 Custom Berlin",
                "vless://\(uuid)@custom2.example.com:443?type=ws&security=tls&sni=custom2.example.com&path=%2Fws#🇳🇱 Custom Amsterdam",
                "trojan://demo-password@custom3.example.com:443?security=tls&sni=custom3.example.com&type=tcp#🇫🇷 Custom Paris",
                "ss://YWVzLTI1Ni1nY206ZGVtby1wYXNzd29yZA@custom4.example.com:8388#🇯🇵 Custom Tokyo",
            ]
            Task {
                do {
                    sidebarSelection = .group(try await subscriptions.addCustom(text: links.joined(separator: "\n")))
                    print("[v2mac-debug] added custom servers")
                } catch {
                    print("[v2mac-debug] add custom failed: \(error)")
                }
            }
        }
        guard let url = defaults.string(forKey: "debugAddSubscription") else { return }
        let activate = defaults.bool(forKey: "debugActivateFirst")
        let testMode = defaults.string(forKey: "debugTest")
        let viaProxy = defaults.bool(forKey: "debugAddViaProxy")
        Task {
            if viaProxy {
                // Connect through an already-saved server first, as a user would.
                if let first = (try? context.fetch(FetchDescriptor<Profile>(sortBy: [SortDescriptor(\.sortIndex)])))?.first { self.activate(first) }
                for _ in 0..<40 where !connection.isRunning { try? await Task.sleep(for: .milliseconds(500)) }
                print("[v2mac-debug] core running for proxy fetch: \(connection.isRunning)")
            }
            do {
                let id = try await subscriptions.add(urlString: url, name: "", viaProxy: viaProxy)
                sidebarSelection = .group(id)
                logs.append("[v2mac] debug: added subscription")
                print("[v2mac-debug] added subscription")
            } catch {
                logs.append("[v2mac] debug: add failed: \(error.localizedDescription)")
                print("[v2mac-debug] add failed: \(error) | \(error.localizedDescription)")
            }
            if activate, let first = (try? context.fetch(FetchDescriptor<Profile>(sortBy: [SortDescriptor(\.sortIndex)])))?.first {
                self.activate(first)
            }
            if let testMode {
                let ids = ((try? context.fetch(FetchDescriptor<Profile>())) ?? []).map(\.id)
                if testMode == "tcp" { latency.testTCP(ids) } else if testMode == "speed" { latency.testSpeed(ids) } else { latency.testReal(ids) }
            }
        }
    }
    #endif
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var model: AppModel?
    private var closeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The main window opens on launch, so show the Dock icon until it closes.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if #unavailable(macOS 15) {
            // SwiftUI on Sonoma restores auxiliary windows without a launch-behaviour API.
            DispatchQueue.main.async {
                let hidden = ["logs", RulesWindow.windowID, ConnectionsView.windowID]
                for window in NSApp.windows {
                    let id = window.identifier?.rawValue ?? ""
                    if hidden.contains(id) || (id == "main" && ProcessInfo.processInfo.arguments.contains("--cli-background")) {
                        window.close()
                    }
                }
                Self.dockCheck(excluding: nil)
            }
        }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            let closing = (note.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { AppDelegate.dockCheck(excluding: closing) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Share links and `v2mac://` links clicked in other apps, and files opened with V2Mac.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { Self.model?.open(url) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        Task { @MainActor in
            // Sandbox plan "Quit": the helper never outlives V2Mac, so its open apps are asked about first.
            if await model.sandbox.appsOpen() {
                let alert = NSAlert()
                alert.messageText = String(localized: "Quit the sandbox apps too?")
                alert.informativeText = String(localized: "Apps open in the Secure Sandbox (beta) close when V2Mac quits.")
                alert.addButton(withTitle: String(localized: "Quit All"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else { return sender.reply(toApplicationShouldTerminate: false) }
            }
            await model.sandbox.stop()
            await model.proxyServers.stopAll()
            await model.connection.shutdown()
            model.updates.swapOnQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Drop back to a menu-bar-only app once no regular window is left.
    private static func dockCheck(excluding closing: ObjectIdentifier?) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            let hasWindow = NSApp.windows.contains { w in
                ObjectIdentifier(w) != closing && w.isVisible && w.styleMask.contains(.titled) && !(w is NSPanel)
            }
            if !hasWindow { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
