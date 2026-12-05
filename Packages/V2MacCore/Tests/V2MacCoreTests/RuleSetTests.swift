import Foundation
import Testing
@testable import V2MacCore

@Suite struct RuleSetTests {
    static let url = "https://lists.example/ads.txt"

    @Test func urlsAreTheirOwnKind() {
        #expect(Rule.Item.host(Self.url).kind == .ruleSet)
        #expect(Rule.Item.host("http://lists.example/a").kind == .invalid)
        let parsed = Rule.Item.parse("\(Self.url)\nexample.com")
        #expect(parsed.items == [.host(Self.url), .host("domain:example.com")] && parsed.skipped.isEmpty)
    }

    @Test func expandingCompilesTheList() {
        let rule = Rule(name: "Ads", action: .block, items: [.host(Self.url), .host("domain:x.example")])
        let disabled = Rule(name: "Off", action: .block, items: [.host("https://other.example/l")], enabled: false)
        #expect(RuleSets.urls(in: [rule, disabled, rule]) == [Self.url])
        let list = "payload:\n  - DOMAIN-SUFFIX,ads.example\n  - '+.track.example'\n0.0.0.0 pixel.example\n||banner.example^\nIP-CIDR,10.9.0.0/16,no-resolve"
        let expanded = RuleSets.expanding([rule], lists: [Self.url: list])[0]
        let json = expanded.xrayRules(apps: [], siteTags: [], target: (key: "outboundTag", tag: "block"))
        #expect(json[0]["domain"] == ["domain:ads.example", "domain:track.example", "full:pixel.example", "domain:banner.example", "domain:x.example"])
        #expect(json[1]["ip"] == ["10.9.0.0/16"])
    }

    @Test func listsCannotBreakTheCoreOrTakeEverything() {
        let list = "DOMAIN-SUFFIX,ok.example\ngeosite:nonexistent\next:missing.dat:tag\nregexp:([\nGEOIP,zz\n0.0.0.0/0\n::/0\n::ffff:0:0/96\n::ffff:0.0.0.0/96\n0:0:0:0:0:ffff:0:0/96\n0000::ffff:0:0/96\n2000::/3\n2001:db8::/32\n10.0.0.0/8\n1.2.3.4"
        let rule = Rule(name: "L", action: .direct, items: [.host(Self.url)])
        let json = RuleSets.expanding([rule], lists: [Self.url: list])[0].xrayRules(apps: [], siteTags: [], target: (key: "outboundTag", tag: "direct"))
        #expect(json[0]["domain"] == ["domain:ok.example"])
        #expect(json[1]["ip"] == ["2001:db8::/32", "10.0.0.0/8", "1.2.3.4"])
    }

    @Test func aListNeverFetchedMatchesNothing() {
        let rule = Rule(name: "Ads", action: .block, items: [.host(Self.url)], only: .init(ports: "443"))
        let expanded = RuleSets.expanding([rule], lists: [:])[0]
        #expect(expanded.xrayRules(apps: [], siteTags: [], target: (key: "outboundTag", tag: "block")).isEmpty)
    }

    @Test func loadKeepsAFreshCopyAndRefreshesAStaleOne() async throws {
        let hits = Counter()
        let server = try await TestHTTPServer.start { _ in hits.add(); return .init(body: Data("DOMAIN,new.example".utf8)) }
        // `load` takes any URL; plain HTTP lets the test serve it.
        let url = "http://127.0.0.1:\(server.port)/list"
        let dir = try TestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let downloader = FileDownloader(routes: [.direct], timeout: 5)
        try Data("DOMAIN,old.example".utf8).write(to: RuleSets.file(for: url, in: dir))
        #expect(await RuleSets.load([url], directory: dir, downloader: downloader)[url] == "DOMAIN,old.example")
        #expect(hits.value == 0)
        let later = Date().addingTimeInterval(2 * RuleSets.maxAge)
        #expect(await RuleSets.load([url], directory: dir, downloader: downloader, now: later)[url] == "DOMAIN,new.example")
        #expect(hits.value == 1)
        server.stop()
        // A failed fetch keeps the last copy.
        let muchLater = later.addingTimeInterval(2 * RuleSets.maxAge)
        #expect(await RuleSets.load([url], directory: dir, downloader: downloader, now: muchLater)[url] == "DOMAIN,new.example")
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
