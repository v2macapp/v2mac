import Foundation
import Observation
import V2MacCore

/// Spec 9.9. While the switch is on and a connection is wanted, the system's web, secure web and
/// SOCKS proxies point at the local port; they are restored on disconnect and when the app
/// quits or stops. `UserProxyAgent` does it without administrator access; only where macOS refuses
/// that does the root helper take over.
@MainActor @Observable
final class SystemProxyController {
    private(set) var isEnabled = Prefs.systemProxy
    /// Where the system's settings point now; the badge next to the switch.
    private(set) var status: SystemProxyState = .none
    private(set) var failure: String?
    /// The proxy is not set because that needs the administrator prompt, which only the user's own
    /// click may show; the switch offers it.
    private(set) var needsAccess = false
    private let session: TunController
    private let agent: UserProxyAgent
    /// The switch is remembered, so at launch it must not bring up a password prompt by itself.
    @ObservationIgnored private var mayAsk = false
    /// The port asked for last; a slower answer to an earlier request changes nothing.
    @ObservationIgnored private var wanted: Int?

    init(session: TunController, agent: UserProxyAgent = UserProxyAgent()) {
        self.session = session
        self.agent = agent
    }

    private var flag: URL { session.stateDirectory.appendingPathComponent(SystemProxy.flag) }

    func setEnabled(_ on: Bool) {
        isEnabled = on
        Prefs.systemProxy = on
        mayAsk = on
        failure = nil
    }

    /// Points the system proxy at `port`.
    func apply(port: Int) async {
        guard isEnabled else { return }
        wanted = port
        let reply = await agent.set(port: port)
        guard isEnabled, wanted == port else { return }
        switch reply {
        case .set:
            failure = nil
            needsAccess = false
        case .changed:
            needsAccess = false
            failure = String(localized: "Another app changed the proxy settings. V2Mac left them unchanged.")
        case .protectedSettings:
            needsAccess = false
            failure = String(localized: "An authenticated proxy is already configured. Its settings were left unchanged.")
        case .failed:
            failure = String(localized: "The system proxy could not be set: \(String(localized: "macOS did not answer."))")
        case .denied:
            guard mayAsk || session.startsWithoutAsking else {
                failure = String(localized: "Setting the system proxy needs administrator access on this Mac.")
                needsAccess = true
                return
            }
            await applyAsRoot(port: port)
        }
    }

    private func applyAsRoot(port: Int) async {
        session.requestSystemProxy(port: port)
        try? "\(port)\n".write(to: flag, atomically: true, encoding: .utf8)
        switch await session.startSession() {
        case .started:
            failure = nil
            needsAccess = false
        case .cancelled:
            clear()
            failure = String(localized: "Administrator access was cancelled, so the system proxy was not set.")
            needsAccess = true
            mayAsk = false
        case .failed(let message):
            clear()
            failure = String(localized: "The system proxy could not be set: \(message)")
        }
    }

    /// The Give Access button: this time the administrator prompt may come up.
    func giveAccess(port: Int) async {
        mayAsk = true
        await apply(port: port)
    }

    /// Previous settings are restored within a moment.
    func clear() {
        wanted = nil
        failure = nil
        needsAccess = false
        agent.clear()
        session.requestSystemProxy(port: nil)
        try? FileManager.default.removeItem(at: flag)
    }

    /// Restores the proxies and waits for it; used on quit.
    func shutdown() async {
        clear()
        await agent.stop()
    }

    func refresh(port: Int) {
        let now = SystemProxy.state(port: port)
        if now != status { status = now }
    }
}
