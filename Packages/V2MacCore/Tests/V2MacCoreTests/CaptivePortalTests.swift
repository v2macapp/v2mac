import Foundation
import os
import Testing
@testable import V2MacCore

@Suite struct CaptivePortalTests {
    static let success = Data("<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>".utf8)

    /// Both check pages answered by one local server, the way a sign-in network answers every name.
    private func verdict(_ answer: TestHTTPServer.Response) async throws -> CaptivePortal.Verdict {
        let server = try await TestHTTPServer.start { _ in answer }
        defer { server.stop() }
        let dialer = DirectDialer(interface: nil, resolvers: [], hosts: ["check.test": "127.0.0.1"])
        return await CaptivePortal.check(dialer, page: URL(string: "http://check.test:\(server.port)/hotspot-detect.html")!)
    }

    @Test func theRightPageMeansOnline() async throws {
        #expect(try await verdict(.init(body: Self.success)) == .online)
    }

    @Test func aRedirectOrAnotherPageMeansSignIn() async throws {
        #expect(try await verdict(.init(status: 302, headers: ["Location": "http://login.test/"])) == .signIn)
        #expect(try await verdict(.init(body: Data("<html>Welcome to the hotel</html>".utf8))) == .signIn)
    }

    @Test func noAnswerIsNotASignInPage() async {
        #expect(await CaptivePortal.check(DirectDialer(interface: nil, resolvers: [])) == .unknown)
    }

    @Test func nameServersAreLetThroughApartFromThePage() async {
        let asked = OSAllocatedUnfairLock(initialState: (resolvers: [String](), pages: [String]()))
        // Too long a name to be asked for, so no name server is needed.
        let dialer = DirectDialer(interface: nil, resolvers: ["127.0.0.1"],
                                  allow: { new in asked.withLock { $0.pages += new }; return false },
                                  allowResolvers: { new in asked.withLock { $0.resolvers += new }; return false })
        #expect(await dialer.addresses(of: String(repeating: "a", count: 64)) == [])
        #expect(asked.withLock { $0.resolvers } == ["127.0.0.1"])
        #expect(asked.withLock { $0.pages } == [])
    }

    @Test func judgesAnswers() {
        #expect(CaptivePortal.isRight(.init(status: 204, body: "")))
        #expect(!CaptivePortal.isRight(.init(status: 511, body: "<TITLE>Success</TITLE>")))
        #expect(CaptivePortal.parse(Data("HTTP/1.1 302 Found\r\nLocation: /\r\n\r\nhi".utf8)) == .init(status: 302, body: "hi"))
        #expect(CaptivePortal.parse(Data("SSH-2.0-x\r\n".utf8)) == nil)
    }

    @Test func writesAQuery() throws {
        let query = try #require(DNSMessage.query("a.example", type: 1, id: 0x1234))
        #expect(Array(query) == [0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 97, 7] + Array("example".utf8) + [0, 0, 1, 0, 1])
        #expect(DNSMessage.query("", type: 1, id: 1) == nil)
        #expect(DNSMessage.query(String(repeating: "a", count: 64), type: 1, id: 1) == nil)
    }

    @Test func readsAnAnswerBehindACNAME() throws {
        var answer = try #require(DNSMessage.query("a.example", type: 1, id: 7))
        answer[2] = 0x81; answer[3] = 0x80; answer[7] = 2
        answer += [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 9, 0, 3, 1, 98, 0]
        answer += [0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 9, 0, 4, 10, 0, 0, 1]
        #expect(DNSMessage.addresses(in: answer, type: 1, id: 7) == ["10.0.0.1"])
        #expect(DNSMessage.addresses(in: answer, type: 1, id: 8) == [])
        // Cut short anywhere, it is read as far as it goes and never past the end.
        for length in 0..<answer.count { #expect(DNSMessage.addresses(in: answer.prefix(length), type: 1, id: 7) == []) }
    }

    @Test func relayReachesTheNamedHostAndAsksForItFirst() async throws {
        let server = try await TestHTTPServer.start { _ in .init(body: Data("portal".utf8)) }
        defer { server.stop() }
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let relay = try SignInRelay(dialer: DirectDialer(interface: nil, resolvers: [], hosts: ["login.test": "127.0.0.1"]) { addresses in
            asked.withLock { $0 += addresses }
            return false
        })
        let port = try #require(await relay.start())
        defer { relay.stop() }
        func body(password: String) async -> String? {
            let session = SessionFactory.make(route: .proxy(host: "127.0.0.1", port: port, username: relay.username, password: password), timeout: 5)
            defer { session.invalidateAndCancel() }
            return try? await String(decoding: session.data(from: URL(string: "http://login.test:\(server.port)/")!).0, as: UTF8.self)
        }
        #expect(await body(password: relay.password) == "portal")
        #expect(asked.withLock { $0 } == ["127.0.0.1"])
        // Another app on this Mac does not know the password, so it gets nothing through.
        #expect(await body(password: "guess") == nil)
        #expect(asked.withLock { $0 } == ["127.0.0.1"])
    }
}
