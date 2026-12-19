import AppKit
import Observation
import UserNotifications

/// One switch in Settings → Notifications (spec 12.6). The raw value is part of the settings key.
enum NotificationKind: String, CaseIterable, Identifiable, Sendable {
    case connection, reconnected, tun, network, signIn
    case expiry, traffic, updateFailed, serversChanged
    case appUpdate
    case testFinished
    case sandboxReady, sandboxExitDown
    case proxyFailed

    var id: String { rawValue }
    var key: String { "notify_\(rawValue)" }

    var title: String {
        switch self {
        case .connection: String(localized: "Connection lost or failed")
        case .reconnected: String(localized: "Reconnected")
        case .tun: String(localized: "TUN mode stopped")
        case .network: String(localized: "Chosen network disconnected")
        case .signIn: String(localized: "Wi-Fi sign-in needed")
        case .expiry: String(localized: "Subscription expiring")
        case .traffic: String(localized: "Traffic running out")
        case .updateFailed: String(localized: "Automatic update failed")
        case .serversChanged: String(localized: "Servers added or removed")
        case .appUpdate: String(localized: "V2Mac update available")
        case .testFinished: String(localized: "Delay test finished")
        case .sandboxReady: String(localized: "Sandbox (beta) downloaded")
        case .sandboxExitDown: String(localized: "Sandbox (beta) exit stopped working")
        case .proxyFailed: String(localized: "A proxy failed")
        }
    }

    var defaultOn: Bool {
        switch self {
        case .connection, .tun, .network, .signIn, .expiry, .traffic, .appUpdate, .sandboxReady, .sandboxExitDown, .proxyFailed: true
        case .reconnected, .updateFailed, .serversChanged, .testFinished: false
        }
    }

    /// The list behind the bell shows each kind with its own symbol and colour.
    var symbol: String {
        switch self {
        case .connection: "wifi.exclamationmark"
        case .reconnected: "checkmark"
        case .tun: "network.slash"
        case .network: "cable.connector"
        case .signIn: "wifi.exclamationmark"
        case .expiry: "calendar.badge.clock"
        case .traffic: "chart.pie"
        case .updateFailed: "exclamationmark.arrow.circlepath"
        case .serversChanged: "list.bullet"
        case .appUpdate: "arrow.down"
        case .testFinished: "speedometer"
        case .sandboxReady: "shippingbox"
        case .sandboxExitDown: "shippingbox"
        case .proxyFailed: "server.rack"
        }
    }

    /// Kinds the sandbox helper may post through the link (spec 12.11).
    var isSandbox: Bool { self == .sandboxReady || self == .sandboxExitDown }

    /// The window already shows these, so they stay out of the way while the app is in front.
    var isQuietWhileActive: Bool {
        switch self {
        case .connection, .reconnected, .tun, .testFinished: true
        default: false
        }
    }
}

/// Where a click on a notification leads.
enum WindowRequest: Equatable, Sendable {
    case main
    case settings(SettingsTab)
    case rules
    case connections
    /// The Proxy Manager (spec 12.13).
    case proxies
    /// The network's sign-in page (spec 9.11).
    case signIn
    /// The main window with this subscription selected.
    case group(UUID)

    var code: String {
        switch self {
        case .main: "main"
        case .rules: "rules"
        case .connections: "connections"
        case .proxies: "proxies"
        case .signIn: "signin"
        case .group(let id): "group:\(id.uuidString)"
        case .settings(let tab): "settings:\(tab.rawValue)"
        }
    }

    init(code: String) {
        if code.hasPrefix("settings:"), let tab = SettingsTab(rawValue: String(code.dropFirst(9))) {
            self = .settings(tab)
        } else if ["rules", "rule-editor", "rule-builder"].contains(code) {
            // The last two from notifications delivered by 1.1, whose windows the Rules window replaced.
            self = .rules
        } else if code.hasPrefix("group:"), let id = UUID(uuidString: String(code.dropFirst(6))) {
            self = .group(id)
        } else if code == "connections" {
            self = .connections
        } else if code == "proxies" {
            self = .proxies
        } else if code == "signin" {
            self = .signIn
        } else {
            self = .main
        }
    }
}

@MainActor @Observable
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    private static let portCategory = "port"
    private static let usePortAction = "usePort"

    private(set) var authorization: UNAuthorizationStatus = .notDetermined

    /// What was posted, newest first, for the list behind the toolbar's bell (spec 12.6).
    struct Entry: Codable, Identifiable {
        let id: String
        var kind: String? = nil
        let title: String
        let body: String
        let date: Date
        let open: String
        var focus: String? = nil
    }
    private(set) var history: [Entry] = {
        let data = UserDefaults.standard.data(forKey: "notificationHistory") ?? Data()
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }()
    private(set) var seenAt = UserDefaults.standard.object(forKey: "notificationsSeenAt") as? Date ?? .distantPast
    var unseenCount: Int { history.count { $0.date > seenAt } }

    func markSeen() {
        seenAt = Date()
        UserDefaults.standard.set(seenAt, forKey: "notificationsSeenAt")
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    private func record(_ entry: Entry) {
        // Same id replaces the earlier one, as Notification Center does.
        history = [entry] + history.filter { $0.id != entry.id }.prefix(49)
        saveHistory()
    }

    private func saveHistory() {
        UserDefaults.standard.set(try? JSONEncoder().encode(history), forKey: "notificationHistory")
    }
    /// Set by `AppModel`: open a window, and the "Use port" button.
    /// The second value is the spot in that window to scroll to and flash (`flashTarget`).
    @ObservationIgnored var onOpen: @MainActor (WindowRequest, String?) -> Void = { _, _ in }
    @ObservationIgnored var onUsePort: @MainActor () -> Void = {}

    private var center: UNUserNotificationCenter { .current() }

    /// Asks for permission the first time, so the first real notification is not lost to the prompt.
    func start() {
        center.delegate = self
        Task {
            await refreshAuthorization()
            if authorization == .notDetermined { await requestPermission() }
        }
    }

    func refreshAuthorization() async {
        authorization = await center.notificationSettings().authorizationStatus
    }

    func requestPermission() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        await refreshAuthorization()
    }

    /// `id` replaces an earlier notification with the same id instead of stacking another one.
    func post(_ kind: NotificationKind, title: String, body: String, id: String? = nil,
              open: WindowRequest = .main, focus: String? = nil, usePort: Int? = nil) {
        guard Prefs.notify(kind) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["kind": kind.rawValue, "open": open.code, "focus": focus ?? ""]
        if let usePort {
            // The button's title carries the port, so the category is registered per notification.
            let action = UNNotificationAction(identifier: Self.usePortAction, title: String(localized: "Use Port \(String(usePort))"))
            center.setNotificationCategories([
                UNNotificationCategory(identifier: Self.portCategory, actions: [action], intentIdentifiers: []),
            ])
            content.categoryIdentifier = Self.portCategory
        }
        let identifier = id ?? UUID().uuidString
        record(Entry(id: identifier, kind: kind.rawValue, title: title, body: body, date: Date(), open: open.code, focus: focus))
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { error in
            #if DEBUG
            print("[v2mac-debug] notification \(kind.rawValue): \(title) | \(body)\(error.map { " | error \($0)" } ?? "")")
            #endif
        }
    }

    /// The Settings button: goes out whatever the switches say.
    func sendTest() {
        let content = UNMutableNotificationContent()
        content.title = "V2Mac"
        content.body = String(localized: "Notifications are working.")
        content.sound = .default
        content.userInfo = ["open": WindowRequest.settings(.notifications).code]
        center.add(UNNotificationRequest(identifier: "test", content: content, trigger: nil))
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let raw = notification.request.content.userInfo["kind"] as? String
        let quiet = raw.flatMap(NotificationKind.init(rawValue:))?.isQuietWhileActive ?? false
        if quiet, await MainActor.run(body: { NSApp.isActive }) { return [.list] }
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let action = response.actionIdentifier
        let info = response.notification.request.content.userInfo
        let open = info["open"] as? String ?? "main"
        let focus = (info["focus"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        await MainActor.run {
            if action == Self.usePortAction {
                onUsePort()
            } else if action == UNNotificationDefaultActionIdentifier {
                onOpen(WindowRequest(code: open), focus)
            }
        }
    }
}
