import Foundation
import Observation
import os
import V2MacCore

/// Spec 9.5: the root helper that stays installed, so the administrator password is asked for once.
/// Needs a build signed with an Apple certificate, whose team ID tells the helper which app is
/// genuine; ad-hoc builds use the prompt of `TunController` at every launch.
@MainActor @Observable
final class PrivilegedHelperService {
    static let shared = PrivilegedHelperService()
    enum Status { case notInstalled, outdated, installed, unavailable }
    private(set) var status: Status = .notInstalled
    private(set) var errorMessage: String?
    let teamIdentifier = PeerCodeSigning.teamIdentifier()
    var isSupported: Bool { teamIdentifier != nil }
    @ObservationIgnored private var connection: NSXPCConnection?
    @ObservationIgnored private var synchronizer: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var stopError: String?
    /// The version macOS did not accept, so the next launch does not ask for a password in vain.
    @ObservationIgnored private var refusedVersion: Int {
        get { UserDefaults.standard.integer(forKey: "helperRefusedVersion") }
        set { UserDefaults.standard.set(newValue, forKey: "helperRefusedVersion") }
    }

    /// The installed copy must be this publisher's, of the version this app speaks to.
    func refresh() {
        let label = PrivilegedHelperIdentity.serviceName
        guard let teamIdentifier, let version = HelperInstaller.installedVersion(label: label) else { status = .notInstalled; return }
        let valid = (try? PeerCodeSigning.validate(HelperInstaller.tool(label: label), identifier: label, team: teamIdentifier)) != nil
        if !valid || version != HelperInstaller.version { status = .outdated }
        else if status != .unavailable { status = .installed }
    }

    /// True when a session starts without a password.
    var isReady: Bool {
        refresh()
        return status == .installed
    }

    private func openConnection() throws -> NSXPCConnection {
        guard let teamIdentifier else { throw CocoaError(.executableNotLoadable) }
        let connection = NSXPCConnection(machServiceName: PrivilegedHelperIdentity.serviceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: PrivilegedHelperProtocol.self)
        connection.setCodeSigningRequirement(try PeerCodeSigning.requirement(identifier: PrivilegedHelperIdentity.serviceName, team: teamIdentifier))
        connection.resume()
        return connection
    }

    /// stopSession only affects its own XPC token. A fresh probe cannot stop an existing session.
    @discardableResult
    func retry() async -> Bool {
        refresh()
        guard status == .unavailable else { return status == .installed }
        let current = generation
        do {
            let probe = try openConnection()
            defer { probe.invalidate() }
            let error = await call({ $0.stopSession(withReply: $1) }, on: probe)
            guard current == generation, status == .unavailable else { return status == .installed }
            errorMessage = error
            if error == nil { status = .installed }
        } catch {
            errorMessage = error.localizedDescription
        }
        return status == .installed
    }

    /// Asks for the administrator password; macOS shows the dialog and V2Mac never sees it.
    @discardableResult
    func install() async -> TunController.LaunchResult {
        errorMessage = nil
        guard AdminConsent.confirm() else { return .cancelled }
        let result: TunController.LaunchResult
        do {
            guard let teamIdentifier else { throw CocoaError(.executableNotLoadable) }
            let label = PrivilegedHelperIdentity.serviceName
            let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/HelperTools/V2MacPrivilegedHelper")
            try PeerCodeSigning.validate(source, identifier: label, team: teamIdentifier)
            let command = try HelperInstaller.installCommand(
                source: source, sha256: try await TunHelper.sha256(of: source), label: label,
                appIdentifier: PrivilegedHelperIdentity.appIdentifier,
                requirement: try PeerCodeSigning.requirement(identifier: label, team: teamIdentifier))
            result = await TunController.askForRoot(command)
        } catch { result = .failed(error.localizedDescription) }
        refresh()
        switch result {
        case .started: refusedVersion = 0
        case .cancelled: break
        case .failed(let message): refusedVersion = HelperInstaller.version; errorMessage = message
        }
        return result
    }

    func remove() async {
        if let error = await endSession() { errorMessage = error; return }
        errorMessage = nil
        if case .failed(let message) = await TunController.askForRoot(HelperInstaller.removeCommand(label: PrivilegedHelperIdentity.serviceName)) {
            errorMessage = message
        }
        refresh()
    }

    /// nil when the helper cannot be used on this Mac: the caller asks for this app session instead.
    func startSession(port: Int, interfaceName: String, snapshot: @escaping @MainActor () -> PrivilegedSessionState,
                      onFailure: @escaping @MainActor (String) -> Void) async -> TunController.LaunchResult? {
        generation += 1
        let current = generation
        guard isSupported else { return nil }
        refresh()
        guard status != .unavailable else { return nil }
        if status != .installed {
            guard refusedVersion != HelperInstaller.version else { return nil }
            switch await install() {
            case .started: break
            case .cancelled: return .cancelled
            case .failed: return nil
            }
        }
        guard generation == current else { return .cancelled }
        do {
            try PrivilegedSessionState.validate(port: port, interfaceName: interfaceName)
            let state = try JSONEncoder().encode(snapshot())
            connection?.invalidate()
            let connection = try openConnection()
            self.connection = connection
            // It answers this at once, or launchd has no helper to start (it was turned off in Login Items).
            if await call({ $0.stopSession(withReply: $1) }) != nil {
                connection.invalidate()
                guard generation == current else { return .cancelled }
                self.connection = nil
                status = .unavailable
                errorMessage = String(localized: "The privileged helper did not answer.")
                return nil
            }
            let error = await call { $0.startSession(port: port, interfaceName: interfaceName, state: state, withReply: $1) }
            guard generation == current else { connection.invalidate(); return .cancelled }
            if let error {
                connection.invalidate()
                self.connection = nil
                errorMessage = error
                return .failed(error)
            }
            errorMessage = nil
            stopError = nil
            synchronizer?.cancel()
            synchronizer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, let self, generation == current else { return }
                    do {
                        let state = try JSONEncoder().encode(snapshot())
                        if let error = await call({ $0.updateSession(state: state, withReply: $1) }) {
                            throw NSError(domain: "V2MacPrivilegedHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        errorMessage = error.localizedDescription
                        self.connection?.invalidate()
                        self.connection = nil
                        onFailure(error.localizedDescription)
                        return
                    }
                }
            }
            return .started
        } catch {
            errorMessage = error.localizedDescription
            return .failed(error.localizedDescription)
        }
    }

    @discardableResult
    func endSession() async -> String? {
        generation += 1
        synchronizer?.cancel()
        synchronizer = nil
        guard let connection else { return stopError }
        let error = await call { $0.stopSession(withReply: $1) }
        connection.invalidate()
        if self.connection === connection {
            self.connection = nil
            stopError = error
            if let error { errorMessage = error }
        }
        return error
    }

    /// Reply, transport error and timeout compete to resume exactly one continuation.
    private func call(_ operation: (PrivilegedHelperProtocol, @escaping @Sendable (String?) -> Void) -> Void,
                      on probe: NSXPCConnection? = nil) async -> String? {
        guard let connection = probe ?? connection else { return String(localized: "The privileged helper connection is unavailable.") }
        return await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<String?, Never>?>(initialState: continuation)
            let finish: @Sendable (String?) -> Void = { error in
                let continuation = pending.withLock { value in let old = value; value = nil; return old }
                continuation?.resume(returning: error)
            }
            // `@Sendable`: XPC calls it on its own queue, where main-actor code would trap.
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable in finish($0.localizedDescription) }) as? PrivilegedHelperProtocol else {
                finish(String(localized: "The privileged helper connection is unavailable."))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                finish(String(localized: "The privileged helper did not answer."))
            }
            operation(proxy, finish)
        }
    }
}
