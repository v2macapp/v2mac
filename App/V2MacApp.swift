import SwiftData
import SwiftUI

@main
struct V2MacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel

    init() {
        AppLanguage.applyLayoutDirection()
        _model = State(initialValue: AppModel())
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel()
                .environment(model)
                .modelContainer(model.container)
        } label: {
            MenuBarIcon(connection: model.connection, badge: model.updates.badge)
                .background(WindowRequestHandler(model: model))
        }
        .menuBarExtraStyle(.window)

        Window("V2Mac", id: "main") {
            MainView()
                .environment(model)
                .modelContainer(model.container)
        }
        .defaultSize(width: 980, height: 620)
        .launchSuppressed(ProcessInfo.processInfo.arguments.contains("--cli-background"))
        .commands { AppCommands(model: model) }

        Window("Connection Doctor", id: ConnectionDoctor.windowID) {
            ConnectionDoctor()
                .environment(model)
        }
        .defaultSize(width: 480, height: 540)
        .launchSuppressed()

        Window("Logs", id: "logs") {
            LogView()
                .environment(model)
        }
        .defaultSize(width: 760, height: 460)
        .launchSuppressed()

        Window("Rules", id: RulesWindow.windowID) {
            RulesWindow()
                .environment(model)
                .modelContainer(model.container)
        }
        .defaultSize(width: 1040, height: 660)
        .launchSuppressed()

        Window("Connections", id: ConnectionsView.windowID) {
            ConnectionsView()
                .environment(model)
        }
        .defaultSize(width: 1040, height: 680)
        .launchSuppressed()

        Window("Proxy Manager", id: ProxyManagerWindow.windowID) {
            ProxyManagerWindow()
                .environment(model)
                .modelContainer(model.container)
        }
        .defaultSize(width: 820, height: 480)
        .launchSuppressed()

        Window("Wi-Fi Sign-In", id: SignInWindow.windowID) {
            SignInWindow()
                .environment(model)
        }
        .defaultSize(width: 520, height: 680)
        .launchSuppressed()

        Settings {
            SettingsView()
                .environment(model)
                .modelContainer(model.container)
        }
    }
}

/// Opens the window a notification click asked for. It lives in the menu bar label, the one
/// view that exists whichever windows are open.
struct WindowRequestHandler: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .onChange(of: model.windowRequest) { _, request in
                guard let request else { return }
                model.windowRequest = nil
                switch request {
                case .main: model.openMainWindow(openWindow)
                case .rules: model.openRules(openWindow)
                case .connections: model.openConnections(openWindow)
                case .proxies: model.openProxies(openWindow)
                case .signIn: model.openSignIn(openWindow)
                case .group(let id):
                    if model.group(id: id) != nil { model.sidebarSelection = .group(id) }
                    model.openMainWindow(openWindow)
                case .settings(let tab): model.openSettings(openSettings, tab: tab)
                }
            }
    }
}

struct AppCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About \(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "V2Mac")") {
                AboutLinks.showAboutPanel()
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("Add Subscription or Config…") { model.showAddSheet = true }
                .keyboardShortcut("n")
            Button("New Server…") { model.serverEditor = ServerEditorRequest(target: .new) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandMenu("Subscriptions") {
            Button("Update without Proxy") { model.updateSelection(viaProxy: false) }
                .keyboardShortcut("r")
            Button("Update via Proxy") { model.updateSelection(viaProxy: true) }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!model.connection.isRunning)
        }
        CommandMenu("Servers") {
            Button("Edit Server…") {
                if let id = model.selectedProfileIDs.first { model.editServer(id) }
            }
            .keyboardShortcut("e")
            .disabled(model.selectedProfileIDs.count != 1)
            Divider()
            Button("Test Real Delay") { model.testReal() }
                .keyboardShortcut("t")
            Button("Speed Test") { model.testSpeed() }
                .keyboardShortcut("t", modifiers: [.command, .option])
            Button("TCP Ping") { model.testTCP() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Stop Testing") { model.latency.cancel() }
                .disabled(!model.latency.isRunning)
            Divider()
            Button("Create Proxy Servers…") {
                let ids = model.visibleProfileIDs.filter(model.selectedProfileIDs.contains)
                model.proxyServersRequest = ProxyServersRequest(profileIDs: ids)
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(model.selectedProfileIDs.isEmpty)
            Menu("Proxies") {
                let proxies = model.proxies.endpoints.filter { model.proxies.state(of: $0) != .off }
                if proxies.isEmpty {
                    Text("No Proxies Running")
                }
                ForEach(proxies) { proxy in
                    Menu {
                        Button("Copy address") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(proxy.address, forType: .string)
                        }
                        Button("Stop") { model.proxies.setEnabled(proxy.id, false) }
                    } label: {
                        Text(verbatim: "\(proxy.name)  :\(proxy.port)")
                    }
                }
                if !proxies.isEmpty {
                    Button("Stop All") { model.proxies.stopAll() }
                }
                Divider()
                Button("Open Proxy Manager…") { model.openProxies(openWindow) }
            }
        }
        CommandGroup(after: .windowArrangement) {
            Button("Connection Doctor") { ConnectionDoctor.open(openWindow) }
            Button("Show Logs") { model.openLogs(openWindow) }
                .keyboardShortcut("l", modifiers: [.command, .shift])
        }
        CommandGroup(after: .sidebar) {
            Button(model.showInspector ? "Hide Inspector" : "Show Inspector") {
                model.showInspector.toggle()
            }
            .keyboardShortcut("i")
        }
        CommandGroup(before: .help) {
            Button("Setup Guide") {
                UserDefaults.standard.set(true, forKey: "showSetupGuide")
                model.openMainWindow(openWindow)
            }
        }
    }
}
