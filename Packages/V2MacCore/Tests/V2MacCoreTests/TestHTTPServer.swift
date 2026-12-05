import Foundation
import Network
import os

/// Tiny loopback HTTP server for fetcher tests.
final class TestHTTPServer: Sendable {
    struct Response: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var withholdResponse = false
        var responseDelay: TimeInterval = 0
    }

    typealias Responder = @Sendable (_ path: String) -> Response

    let port: Int
    private let listener: NWListener
    private let lastHeaders = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private let connections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])

    /// Headers of the last request, names lowercased.
    var requestHeaders: [String: String] { lastHeaders.withLock { $0 } }
    var userAgent: String? { requestHeaders["user-agent"] }

    private init(listener: NWListener, port: Int) {
        self.listener = listener
        self.port = port
    }

    static func start(_ responder: @escaping Responder) async throws -> TestHTTPServer {
        let listener = try NWListener(using: .tcp, on: .any)
        let box = OSAllocatedUnfairLock<TestHTTPServer?>(initialState: nil)

        listener.newConnectionHandler = { connection in
            box.withLock { $0 }?.connections.withLock { $0.append(connection) }
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let lines = request.components(separatedBy: "\r\n")
                let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                let captured = headers
                box.withLock { $0 }?.lastHeaders.withLock { $0 = captured }
                let r = responder(path)
                guard !r.withholdResponse else { return }
                var head = "HTTP/1.1 \(r.status) X\r\nContent-Length: \(r.body.count)\r\nConnection: close\r\n"
                for (k, v) in r.headers { head += "\(k): \(v)\r\n" }
                head += "\r\n"
                var out = Data(head.utf8)
                out.append(r.body)
                let response = out
                Task {
                    if r.responseDelay > 0 { try? await Task.sleep(for: .seconds(r.responseDelay)) }
                    connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }

        let port: Int = try await withCheckedThrowingContinuation { cont in
            let done = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if done.withLock({ let was = $0; $0 = true; return was }) { return }
                    cont.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    if done.withLock({ let was = $0; $0 = true; return was }) { return }
                    cont.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        let server = TestHTTPServer(listener: listener, port: port)
        box.withLock { $0 = server }
        return server
    }

    func stop() {
        listener.cancel()
        connections.withLock { connections in
            for connection in connections { connection.cancel() }
            connections = []
        }
    }
}
