import Foundation
import Network
import Observation
import V2MacCore

/// Spec 9.11. Notices networks that want a sign-in on their own page first, and lets that page alone
/// past the connection: the TUN, the system proxy and the kill switch stay up meanwhile.
@MainActor @Observable
final class SignInService {
    enum State { case none, needed, open }
    struct Page: Equatable {
        let url: URL
        let port: Int
        let username: String
        let password: String
    }

    private(set) var state: State = .none
    /// What the window shows; nil while it is being prepared.
    private(set) var page: Page?
    private(set) var failed = false
    @ObservationIgnored var onNeeded: () -> Void = {}
    private let connection: ConnectionController
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var relay: SignInRelay?
    @ObservationIgnored private var dialer: DirectDialer?

    init(connection: ConnectionController) {
        self.connection = connection
    }

    #if DEBUG
    /// `-debugSignIn <url>`: that page is the check, its host is this Mac, and no connection is needed.
    private static let debugURL = UserDefaults.standard.string(forKey: "debugSignIn").flatMap(URL.init(string:))
    private var checkURL: URL { Self.debugURL ?? CaptivePortal.page }
    private var isWanted: Bool { Self.debugURL != nil || connection.userWantsRunning }
    #else
    private var checkURL: URL { CaptivePortal.page }
    private var isWanted: Bool { connection.userWantsRunning }
    #endif

    /// Looks for a sign-in page: after a network change, a wake, or when nothing passes. Without a
    /// wanted connection macOS shows the page itself, so nothing is asked then.
    func check() {
        guard state != .open else { return }
        task?.cancel()
        guard Prefs.detectSignIn, isWanted else {
            stop()
            return
        }
        task = Task { [weak self] in
            var attempts = 0
            while !Task.isCancelled, let self, isWanted {
                let verdict = await look()
                if Task.isCancelled { return }
                connection.killSwitch.endTemporary()
                attempts += 1
                switch verdict {
                case .online:
                    if state == .needed { finish() }
                    return
                case .signIn:
                    if state == .none {
                        state = .needed
                        onNeeded()
                    }
                case .unknown:
                    // A network that was just joined may need a moment.
                    if state == .none, attempts >= 3 { return }
                }
                // Once it is needed, until it was done somewhere else.
                try? await Task.sleep(for: .seconds(state == .needed ? 10 : 3))
            }
            if !Task.isCancelled { self?.stop() }
        }
    }

    /// The window came up: its page gets a way out, until it is closed or this Mac is online.
    func open() {
        guard state != .open else { return }
        task?.cancel()
        guard isWanted else {
            stop()
            return
        }
        state = .open
        failed = false
        task = Task { [weak self] in
            guard let self else { return }
            guard let dialer = await makeDialer(), let relay = try? SignInRelay(dialer: dialer) else {
                if !Task.isCancelled { failed = true }
                return
            }
            let port = await relay.start()
            guard !Task.isCancelled, let port else {
                relay.stop()
                if !Task.isCancelled { failed = true }
                return
            }
            self.dialer = dialer
            self.relay = relay
            page = Page(url: checkURL, port: port, username: relay.username, password: relay.password)
            while !Task.isCancelled, isWanted {
                try? await Task.sleep(for: .seconds(3))
                if await CaptivePortal.check(dialer, page: checkURL) == .online, !Task.isCancelled {
                    finish()
                    return
                }
            }
            if !Task.isCancelled { stop() }
        }
    }

    /// The window was closed. The network may still want the sign-in, so it is looked at again.
    func close() {
        guard state == .open else { return }
        stop()
        check()
    }

    /// WebKit goes straight to private addresses, whatever proxy it has: with "Block local network
    /// too" on, the sign-in page's own address has to be let through here.
    func prepare(_ host: String) async {
        await dialer?.prepare(host)
    }

    private func finish() {
        stop()
        connection.networkOpened()
    }

    private func stop() {
        task?.cancel()
        relay?.stop()
        relay = nil
        dialer = nil
        page = nil
        failed = false
        state = .none
        connection.killSwitch.endTemporary()
    }

    private func look() async -> CaptivePortal.Verdict {
        guard let dialer = await makeDialer() else { return .unknown }
        return await CaptivePortal.check(dialer, page: checkURL)
    }

    /// Nil when there is no network to go out on: never a way around through another interface.
    private func makeDialer() async -> DirectDialer? {
        #if DEBUG
        if let host = Self.debugURL?.host() { return DirectDialer(interface: nil, resolvers: [], hosts: [host: "127.0.0.1"]) }
        #endif
        guard let name = connection.testInterface ?? NetworkInterfaces.primary(excluding: connection.tun.interfaceName),
              let interface = await NetworkInterfaces.nwInterface(named: name),
              // A check that was stopped meanwhile must not take over from the one after it.
              !Task.isCancelled else { return nil }
        let killSwitch = connection.killSwitch
        let token = killSwitch.beginTemporary()
        return DirectDialer(interface: interface, resolvers: NetworkInterfaces.ownDNSServers(on: name),
                            allow: { await killSwitch.allowTemporarily($0, token: token) },
                            allowResolvers: { await killSwitch.allowResolversTemporarily($0, token: token) })
    }
}
