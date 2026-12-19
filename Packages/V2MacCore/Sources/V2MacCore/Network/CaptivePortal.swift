import Foundation
import Network
import os

/// Spec 9.11. Networks in hotels, airports and trains answer every page with their own sign-in page
/// until the user has signed in. The check asks two well-known pages, outside the connection.
public enum CaptivePortal {
    public enum Verdict: Sendable, Equatable {
        case online
        case signIn
        /// Nothing answered: no network, or one that drops everything.
        case unknown
    }

    /// Plain HTTP on purpose: a sign-in page can only take the place of a page without TLS. It is
    /// also the page to open, because the network answers it with its own.
    public static let page = URL(string: "http://captive.apple.com/hotspot-detect.html")!
    static let secondPage = URL(string: "http://connectivitycheck.gstatic.com/generate_204")!

    struct Answer: Sendable, Equatable {
        var status: Int
        var body: String
    }

    /// One right answer is enough: a network that blocks or replaces only one of the pages is no sign-in network.
    public static func check(_ dialer: DirectDialer, page: URL = page) async -> Verdict {
        let first = await fetch(page, dialer)
        if let first, isRight(first) { return .online }
        let second = await fetch(secondPage, dialer)
        if let second, isRight(second) { return .online }
        return first == nil && second == nil ? .unknown : .signIn
    }

    static func isRight(_ answer: Answer) -> Bool {
        answer.status == 204 || answer.status == 200 && answer.body.contains("<TITLE>Success</TITLE>")
    }

    static func parse(_ data: Data) -> Answer? {
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasPrefix("HTTP/1."), let status = text.split(separator: " ", maxSplits: 2).dropFirst().first.flatMap({ Int($0.prefix(3)) }) else { return nil }
        return Answer(status: status, body: text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? "")
    }

    private static func fetch(_ url: URL, _ dialer: DirectDialer) async -> Answer? {
        guard let host = url.host(), let connection = await dialer.connect(host: host, port: UInt16(clamping: url.port ?? 80)) else { return nil }
        defer { connection.cancel() }
        let deadline = DispatchWorkItem { connection.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: deadline)
        defer { deadline.cancel() }
        let path = url.path().isEmpty ? "/" : url.path()
        guard await connection.write(Data("GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n".utf8)) else { return nil }
        var data = Data()
        while data.count < 65_536, let more = await connection.read(1, 16_384) { data += more }
        return parse(data)
    }
}

/// Connects on one network interface, past the TUN and the system proxy, with names looked up at that
/// network's own name servers: only they know a sign-in page's name.
public struct DirectDialer: Sendable {
    let interface: NWInterface?
    let resolvers: [String]
    let hosts: [String: String]
    /// Called with the addresses before they are dialled. True when the kill switch has to let new
    /// ones through first, which takes its helper a moment.
    let allow: @Sendable ([String]) async -> Bool
    /// The same for the name servers, which are only asked on port 53.
    let allowResolvers: @Sendable ([String]) async -> Bool

    public init(interface: NWInterface?, resolvers: [String], hosts: [String: String] = [:],
                allow: @escaping @Sendable ([String]) async -> Bool = { _ in false },
                allowResolvers: @escaping @Sendable ([String]) async -> Bool = { _ in false }) {
        self.interface = interface
        self.resolvers = resolvers
        self.hosts = hosts
        self.allowResolvers = allowResolvers
        self.allow = allow
    }

    public func addresses(of host: String) async -> [String] {
        if let known = hosts[host] { return [known] }
        let host = host.trimmingCharacters(in: ["[", "]"])
        if IPv4Address(host) != nil || IPv6Address(host) != nil { return [host] }
        let wait = await allowResolvers(resolvers)
        for attempt in 0..<(wait ? 3 : 2) {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            for type in [DNSMessage.a, DNSMessage.aaaa] {
                for server in resolvers {
                    let found = await ask(server, host, type)
                    if !found.isEmpty { return found }
                }
            }
        }
        return []
    }

    /// Lets `host` through for something that connects to it by itself.
    public func prepare(_ host: String) async { _ = await allow(await addresses(of: host)) }

    func connect(host: String, port: UInt16) async -> NWConnection? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let addresses = Array(await addresses(of: host).prefix(3))
        guard !addresses.isEmpty else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now + (await allow(addresses) ? .seconds(3) : .zero)
        // The kill switch refuses an address until its helper has read the list.
        while true {
            for address in addresses {
                let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: parameters(.tcp))
                if await connection.open(timeout: 5) { return connection }
            }
            guard clock.now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func parameters(_ kind: NWParameters) -> NWParameters {
        kind.requiredInterface = interface
        kind.preferNoProxies = true
        return kind
    }

    private func ask(_ server: String, _ host: String, _ type: UInt16) async -> [String] {
        let id = UInt16.random(in: .min ... .max)
        guard let query = DNSMessage.query(host, type: type, id: id) else { return [] }
        let connection = NWConnection(host: NWEndpoint.Host(server), port: 53, using: parameters(.udp))
        defer { connection.cancel() }
        guard await connection.open(timeout: 1), await connection.write(query) else { return [] }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { connection.cancel() }
        return await connection.read(1, 4096).map { DNSMessage.addresses(in: $0, type: type, id: id) } ?? []
    }
}

/// The little of DNS that asking one name server for a host's addresses takes.
enum DNSMessage {
    static let a: UInt16 = 1, aaaa: UInt16 = 28

    static func query(_ host: String, type: UInt16, id: UInt16) -> Data? {
        var data = Data([UInt8(id >> 8), UInt8(id & 255), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in host.split(separator: ".") {
            let bytes = Array(label.utf8)
            guard bytes.count < 64 else { return nil }
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        guard data.count > 12, data.count < 266 else { return nil }
        return data + [0, UInt8(type >> 8), UInt8(type & 255), 0, 1]
    }

    /// Every record of `type` in the answer, whatever name it is for: with a CNAME that is another one.
    static func addresses(in data: Data, type: UInt16, id: UInt16) -> [String] {
        let bytes = Array(data)
        func number(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        guard bytes.count > 12, number(0) == Int(id), bytes[2] & 0x80 != 0, bytes[3] & 15 == 0 else { return [] }
        var at = 12
        /// Moves past a name; false when it runs off the end.
        func skipName() -> Bool {
            while at < bytes.count {
                let length = Int(bytes[at])
                if length == 0 { at += 1; return true }
                if length >= 0xC0 { at += 2; return at <= bytes.count }
                at += length + 1
            }
            return false
        }
        for _ in 0..<number(4) {
            guard skipName() else { return [] }
            at += 4
        }
        var found: [String] = []
        for _ in 0..<number(6) {
            guard skipName(), at + 10 <= bytes.count else { break }
            let kind = number(at), length = number(at + 8)
            at += 10
            guard at + length <= bytes.count else { break }
            let value = Data(bytes[at..<at + length])
            if kind == Int(type) {
                if type == a, let address = IPv4Address(value) { found.append("\(address)") }
                if type == aaaa, let address = IPv6Address(value) { found.append("\(address)") }
            }
            at += length
        }
        return found
    }
}

/// A SOCKS5 proxy on loopback for the sign-in window alone (spec 9.11). What it is asked for goes out
/// through a `DirectDialer`. A random password keeps every other app on this Mac out.
public final class SignInRelay: Sendable {
    public let username = "signin"
    public let password = UUID().uuidString
    private let dialer: DirectDialer
    private let listener: NWListener
    private let connections = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: NWConnection]())

    public init(dialer: DirectDialer) throws {
        self.dialer = dialer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// The port it listens on, or nil when it could not start.
    public func start() async -> Int? {
        listener.newConnectionHandler = { [weak self] client in
            Task { await self?.serve(client) }
        }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: once.resume(listener.port.map { Int($0.rawValue) })
                case .failed, .cancelled: once.resume(nil)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "v2mac.signin-relay"))
        }
    }

    public func stop() {
        listener.cancel()
        connections.withLock { all in
            all.values.forEach { $0.cancel() }
            all = [:]
        }
    }

    private func serve(_ client: NWConnection) async {
        guard await client.open(timeout: 5) else { return }
        keep(client)
        defer { drop(client) }
        guard let (host, port) = await request(client) else { return }
        guard let server = await dialer.connect(host: host, port: port) else {
            _ = await client.write(Data([5, 4, 0, 1, 0, 0, 0, 0, 0, 0]))
            return
        }
        keep(server)
        defer { drop(server) }
        guard await client.write(Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0])) else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await Self.copy(client, server) }
            group.addTask { await Self.copy(server, client) }
        }
    }

    /// The SOCKS5 greeting with the password, and the one CONNECT that follows.
    private func request(_ client: NWConnection) async -> (String, UInt16)? {
        guard let hello = await client.read(2, 2), hello[0] == 5, let methods = await client.read(Int(hello[1]), Int(hello[1])) else { return nil }
        guard methods.contains(2) else {
            _ = await client.write(Data([5, 0xFF]))
            return nil
        }
        guard await client.write(Data([5, 2])), let start = await client.read(2, 2), start[0] == 1,
              let user = await client.read(Int(start[1]), Int(start[1])),
              let length = await client.read(1, 1), let secret = await client.read(Int(length[0]), Int(length[0])) else { return nil }
        guard user == Data(username.utf8), secret == Data(password.utf8) else {
            _ = await client.write(Data([1, 1]))
            return nil
        }
        guard await client.write(Data([1, 0])), let head = await client.read(4, 4), head[0] == 5, head[1] == 1 else { return nil }
        let host: String
        switch head[3] {
        case 1:
            guard let raw = await client.read(4, 4), let address = IPv4Address(raw) else { return nil }
            host = "\(address)"
        case 4:
            guard let raw = await client.read(16, 16), let address = IPv6Address(raw) else { return nil }
            host = "\(address)"
        case 3:
            guard let length = await client.read(1, 1), let raw = await client.read(Int(length[0]), Int(length[0])) else { return nil }
            host = String(decoding: raw, as: UTF8.self)
        default: return nil
        }
        guard let port = await client.read(2, 2) else { return nil }
        return (host, UInt16(port[0]) << 8 | UInt16(port[1]))
    }

    private static func copy(_ from: NWConnection, _ to: NWConnection) async {
        while let data = await from.read(1, 65_536) {
            guard await to.write(data) else { from.cancel(); return }
        }
        await to.finish()
    }

    private func keep(_ connection: NWConnection) { connections.withLock { $0[ObjectIdentifier(connection)] = connection } }
    private func drop(_ connection: NWConnection) {
        connection.cancel()
        connections.withLock { $0[ObjectIdentifier(connection)] = nil }
    }
}

/// Resumes a continuation the first time only.
private final class Once<Value: Sendable>: Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Value, Never>?>
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = OSAllocatedUnfairLock(uncheckedState: continuation) }
    func resume(_ value: Value) {
        let waiting = continuation.withLock { held in
            defer { held = nil }
            return held
        }
        waiting?.resume(returning: value)
    }
}

private extension NWConnection {
    /// False when it is refused or takes too long; it is cancelled then.
    func open(timeout: TimeInterval) async -> Bool {
        let queue = DispatchQueue(label: "v2mac.direct")
        let ready: Bool = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(true)
                case .waiting, .failed, .cancelled: once.resume(false)
                default: break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.resume(false) }
        }
        if !ready { cancel() }
        return ready
    }

    /// Between `least` and `most` bytes, or nil at the end.
    func read(_ least: Int, _ most: Int) async -> Data? {
        guard most > 0 else { return Data() }
        return await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: least, maximumLength: most) { data, _, _, _ in
                continuation.resume(returning: data.flatMap { $0.count >= least ? Data($0) : nil })
            }
        }
    }

    func write(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
        }
    }

    /// Ends this side's half, so the other can still answer.
    func finish() async {
        await withCheckedContinuation { continuation in
            send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in continuation.resume() })
        }
    }
}
