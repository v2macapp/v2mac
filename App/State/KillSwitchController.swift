import Foundation
import Observation
import V2MacCore

/// Spec 9.8. The block goes up before a connection starts and stays through restarts, crashes
/// and failures; only a disconnect, turning the setting off or quitting lifts it. The root
/// helper holds the rules, so they also outlive an app that stopped unexpectedly. What it shows
/// comes from the helper reading pf back (`KillSwitch.statusFile`), not from the request (F02).
@MainActor @Observable
final class KillSwitchController {
    enum State: Equatable {
        case off
        case arming
        case armed
        /// A block nobody asked for any more: V2Mac stopped while it was up.
        case leftOver
        case failed(String)
    }

    private(set) var state: State = .off
    private let session: TunController
    private let marker: URL
    private let lookup: @MainActor ([String]) async -> [String]
    /// Addresses handed to the helper this session. The list only grows, so a server used or
    /// tested earlier stays reachable.
    @ObservationIgnored private var allowed: Set<String> = []
    /// Let through only while a network's sign-in page needs them (spec 9.11).
    @ObservationIgnored private var temporary: Set<String> = []
    /// The core's resolvers, and that network's own, which are open only as long as `temporary`.
    @ObservationIgnored private var resolvers: [String] = []
    @ObservationIgnored private var temporaryResolvers: Set<String> = []
    /// Whose addresses are taken: a look-up that ends after `endTemporary` must not open anything again.
    @ObservationIgnored private var temporaryToken: UUID?
    /// Bumped by every arm and lift, so a slower earlier one does not set the state.
    @ObservationIgnored private var generation = 0
    /// A new arm supersedes the server lookup, but other proxies' lookups last until disconnect.
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var activeNames: [String] = []
    @ObservationIgnored private var addressRefresh: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// Spec 9.8: the block covers the local network too. Takes effect at once while it is up.
    var blocksLAN = false {
        didSet {
            session.requestKillSwitchBlocksLAN(blocksLAN)
            if blocksLAN { FileManager.default.createFile(atPath: blockLANFlag.path, contents: nil) }
            else { try? FileManager.default.removeItem(at: blockLANFlag) }
        }
    }

    /// Traffic outside the connection is refused right now.
    var isBlocking: Bool { state == .armed || state == .leftOver }

    init(session: TunController, marker: URL = KillSwitch.marker(name: AppPaths.dataFolderName),
         lookup: @escaping @MainActor ([String]) async -> [String] = { await KillSwitch.addresses(of: $0) }) {
        self.session = session
        self.marker = marker
        self.lookup = lookup
        if FileManager.default.fileExists(atPath: marker.path) { state = .leftOver }
    }

    private var flag: URL { session.stateDirectory.appendingPathComponent(KillSwitch.flag) }
    private var allowFile: URL { session.stateDirectory.appendingPathComponent(KillSwitch.allowFile) }
    private var resolverFile: URL { session.stateDirectory.appendingPathComponent(KillSwitch.resolverFile) }
    private var blockLANFlag: URL { session.stateDirectory.appendingPathComponent(KillSwitch.blockLANFlag) }

    /// What the helper last read back from pf, and when; nil when it wrote nothing.
    private func status() -> (text: String, date: Date)? {
        let url = session.rootDirectory.appendingPathComponent(KillSwitch.statusFile)
        guard let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), date)
    }

    /// Puts the block up with `hosts` reachable and port 53 open only to `resolvers`; true once
    /// the helper reads it back from pf. A newer arm or lift supersedes the request (nil).
    func arm(allowing hosts: [String], resolvers: [String]) async -> Bool? {
        generation += 1
        let current = generation
        addressRefresh?.cancel()
        activeNames = []
        let addresses = await lookup(hosts)
        guard current == generation else { return nil }
        activeNames = hosts.filter { KillSwitch.usable([$0]).isEmpty }
        allowed.formUnion(addresses)
        // Even with no new host: the lists may have been cleared with the last session.
        publish()
        self.resolvers = resolvers
        publishResolvers()
        if state == .armed, session.isSessionAlive, FileManager.default.fileExists(atPath: flag.path) {
            watchStatus()
            return true
        }
        watch?.cancel()
        state = .arming
        // A block left from before is replaced; the helper's read-back of the new one is newer than this.
        let start = Date()
        FileManager.default.createFile(atPath: flag.path, contents: nil)
        session.requestKillSwitch(true)
        let result = await session.startSession()
        guard current == generation else { return nil }
        switch result {
        case .started: break
        case .cancelled: return fail(String(localized: "Administrator access was cancelled."), current)
        case .failed(let message): return fail(message, current)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, current == generation {
            if let status = status(), status.date >= start, status.text == "armed" {
                state = .armed
                watchStatus()
                return true
            }
            // The helper takes the request back when the rules cannot be loaded.
            if !FileManager.default.fileExists(atPath: flag.path) {
                let file = session.rootDirectory.appendingPathComponent(KillSwitch.errorFile)
                let detail = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                return fail(detail.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "The firewall rules could not be loaded."), current)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return current == generation ? fail(String(localized: "The firewall did not answer."), current) : nil
    }

    /// Lets the core reach these servers while the block is up, for tests and new servers.
    func allow(_ hosts: [String]) async {
        // Also while `.failed` from the watch: the request stands and the helper re-arms.
        guard FileManager.default.fileExists(atPath: flag.path) else { return }
        let current = sessionGeneration
        let addresses = await lookup(hosts)
        guard current == sessionGeneration else { return }
        add(addresses)
    }

    /// DNS rotation can change where the core connects while the firewall is already armed.
    func refreshAddresses() async {
        guard !activeNames.isEmpty, FileManager.default.fileExists(atPath: flag.path) else { return }
        let current = generation
        let addresses = await lookup(activeNames)
        guard current == generation, !Task.isCancelled else { return }
        add(addresses)
    }

    /// Starts a sign-in check or window; what an earlier one let through ends.
    func beginTemporary() -> UUID {
        endTemporary()
        let token = UUID()
        temporaryToken = token
        return token
    }

    /// Lets a sign-in page's addresses through until `endTemporary`; true when some are new, which
    /// the helper takes a moment to load. The page chooses them, so there is a limit.
    func allowTemporarily(_ addresses: [String], token: UUID) -> Bool {
        guard token == temporaryToken, FileManager.default.fileExists(atPath: flag.path) else { return false }
        let new = Set(KillSwitch.usable(addresses)).subtracting(allowed).subtracting(temporary)
        guard !new.isEmpty, temporary.count + new.count <= 64 else { return false }
        temporary.formUnion(new)
        publish()
        return true
    }

    /// The same for the network's name servers, on port 53 only.
    func allowResolversTemporarily(_ addresses: [String], token: UUID) -> Bool {
        guard token == temporaryToken, FileManager.default.fileExists(atPath: flag.path) else { return false }
        let new = Set(KillSwitch.usable(addresses)).subtracting(resolvers).subtracting(temporaryResolvers)
        guard !new.isEmpty, temporaryResolvers.count + new.count <= 16 else { return false }
        temporaryResolvers.formUnion(new)
        publishResolvers()
        return true
    }

    func endTemporary() {
        temporaryToken = nil
        let hadAddresses = !temporary.isEmpty, hadResolvers = !temporaryResolvers.isEmpty
        temporary = []
        temporaryResolvers = []
        // Also while the block is down: the next one starts from these lists.
        if hadAddresses { publish() }
        if hadResolvers { publishResolvers() }
    }

    /// Lifts the block. A helper is needed for that: when the one that put it up is gone, a new
    /// one is started without the request, and it takes the rules away.
    func lift() async {
        endSession()
        let current = generation
        guard FileManager.default.fileExists(atPath: marker.path) else {
            state = .off
            return
        }
        if !session.isSessionAlive {
            guard case .started = await session.startSession() else {
                if current == generation { state = .leftOver }
                return
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline, FileManager.default.fileExists(atPath: marker.path) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard current == generation else { return }
        state = FileManager.default.fileExists(atPath: marker.path) ? .leftOver : .off
    }

    func endSession() {
        generation += 1
        sessionGeneration += 1
        watch?.cancel()
        addressRefresh?.cancel()
        activeNames = []
        temporaryToken = nil
        try? FileManager.default.removeItem(at: flag)
        try? FileManager.default.removeItem(at: allowFile)
        try? FileManager.default.removeItem(at: resolverFile)
        allowed = []
        temporary = []
        resolvers = []
        temporaryResolvers = []
        session.requestKillSwitch(false)
        session.requestAllowedAddresses([])
        session.requestResolvers([])
    }

    private func add(_ addresses: [String]) {
        let new = Set(addresses).subtracting(allowed)
        guard !new.isEmpty else { return }
        allowed.formUnion(new)
        publish()
    }

    private func publish() {
        let all = allowed.union(temporary).sorted()
        session.requestAllowedAddresses(all)
        try? (all.joined(separator: "\n") + "\n").write(to: allowFile, atomically: true, encoding: .utf8)
    }

    private func publishResolvers() {
        let all = resolvers + temporaryResolvers.subtracting(resolvers).sorted()
        session.requestResolvers(all)
        try? (all.joined(separator: "\n") + "\n").write(to: resolverFile, atomically: true, encoding: .utf8)
    }

    /// Follows the helper's read-back while the block is up: the helper checks pf every few
    /// seconds and puts the rules back when they were changed, so `.failed` can turn back into `.armed`.
    private func watchStatus() {
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                let status = self.status()
                if let status, status.date.timeIntervalSinceNow > -15 {
                    // The helper's English reasons are catalog keys.
                    self.state = status.text == "armed" ? .armed : .failed(String(localized: String.LocalizationValue(status.text)))
                } else {
                    self.state = .failed(String(localized: "The firewall did not answer."))
                }
            }
        }
        // Slow DNS responses must never delay the independent firewall check.
        guard !activeNames.isEmpty else { return }
        addressRefresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                await self.refreshAddresses()
            }
        }
    }

    private func fail(_ message: String, _ current: Int) -> Bool {
        guard current == generation else { return false }
        watch?.cancel()
        try? FileManager.default.removeItem(at: flag)
        session.requestKillSwitch(false)
        state = .failed(message)
        return false
    }
}
