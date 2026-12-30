import Foundation
import SwiftData
import Testing
import V2MacCore

@Suite @MainActor
struct SubscriptionStoreTests {
    private func feed(_ shortID: String, host: String = "one.example", key: String = "test-key", pool: Bool = true) throws -> FetchOutcome {
        let other = pool ? #"""
            {"protocol": "vless", "tag": "pool-b",
             "settings": {"vnext": [{"address": "other.example", "port": 443, "users": [{"id": "other-user"}]}]},
             "streamSettings": {"security": "reality", "realitySettings": {"publicKey": "other-key", "shortId": "ab"}}}
            """# : #"{"protocol": "freedom", "tag": "direct"}"#
        let json = #"""
        {
          "remarks": "Pool",
          "routing": {
            "rules": [{"type": "field", "network": "tcp,udp", "balancerTag": "servers"}],
            "balancers": [{"tag": "servers", "selector": ["pool-"]}]
          },
          "outbounds": [
            {
              "protocol": "vless", "tag": "pool-a",
              "settings": {"vnext": [{"address": "\#(host)", "port": 443, "users": [{"id": "test-user"}]}]},
              "streamSettings": {
                "security": "reality",
                "realitySettings": {"publicKey": "\#(key)", "shortId": "\#(shortID)"}
              }
            },
            \#(other)
          ]
        }
        """#
        return FetchOutcome(result: try SubscriptionParser.parse(text: json), userAgent: nil, probed: false)
    }

    @Test func refreshPreservesSelectionAndIsolatesGroups() async throws {
        let container = try ModelContainer(for: Profile.self, ServerGroup.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = SubscriptionStore(modelContainer: container)
        let initial = try feed("00")
        let group = try await store.createGroup(url: "https://one.example", name: "One", outcome: initial, viaProxy: false)
        let other = try await store.createGroup(url: "https://two.example", name: "Two", outcome: initial, viaProxy: false)
        func snapshot(_ groupID: UUID) throws -> (UUID, Data, String, Bool) {
            let context = ModelContext(container)
            let rows = try context.fetch(FetchDescriptor<Profile>()).filter { $0.group?.id == groupID }
            try #require(rows.count == 1)
            let row = rows[0]
            return (row.id, row.configJSON, row.fingerprint, row.isStale)
        }
        let selected = try snapshot(group).0
        let untouched = try snapshot(other)
        for outcome in [try feed("01"), try feed("02", host: "two.example"), try feed("02", host: "two.example")] {
            let summary = try await store.apply(outcome, to: group, viaProxy: false, activeProfileID: selected, favoriteIDs: [])
            #expect(summary?.added == 0)
            #expect(summary?.removed == 0)
            let fresh = try snapshot(group)
            let expected = try #require(outcome.result.profiles.first)
            let config = try JSONValue.parse(fresh.1)
            #expect(fresh.0 == selected)
            #expect(config == expected.config)
            #expect(fresh.2 == expected.fingerprint)
            #expect(!fresh.3)
            let second = try snapshot(other)
            #expect(second.0 == untouched.0)
            #expect(second.1 == untouched.1)
        }
    }

    @Test func exactMatchesTakePriorityAndKeyChangesDoNotMatch() throws {
        let original = try feed("00").result.profiles[0]
        let row = Profile(parsed: original, sortIndex: 0, group: nil)
        let rotated = try feed("01").result.profiles[0]
        let changed = try feed("01", key: "different-key").result.profiles[0]
        let matches = SubscriptionStore.matches([row], [rotated, original], row.id, [])
        #expect(matches.count == 1)
        #expect(matches[1]?.id == row.id)
        #expect(SubscriptionStore.matches([row], [changed], row.id, []).isEmpty)
    }

    @Test func unchangedDuplicatesKeepActiveAndFavoriteIDs() throws {
        let first = try feed("00").result.profiles[0]
        var second = first
        second.name = "Second"
        let a = Profile(parsed: first, sortIndex: 0, group: nil)
        let b = Profile(parsed: second, sortIndex: 1, group: nil)
        for active in [true, false] {
            let matches = SubscriptionStore.matches([a, b], [first, second], active ? b.id : nil, active ? [] : [b.id])
            #expect(matches[0]?.id == a.id)
            #expect(matches[1]?.id == b.id)
        }
    }

    @Test func singleProxyWithDirectOutboundOnlyAllowsShortIDRotation() throws {
        let original = try feed("00", pool: false).result.profiles[0]
        let row = Profile(parsed: original, sortIndex: 0, group: nil)
        let rotated = try feed("01", pool: false).result.profiles[0]
        let moved = try feed("01", host: "two.example", pool: false).result.profiles[0]
        #expect(SubscriptionStore.matches([row], [rotated], nil, [row.id])[0]?.id == row.id)
        #expect(SubscriptionStore.matches([row], [moved], nil, [row.id]).isEmpty)
    }

    @Test func standaloneOutboundKeepsIdentityAcrossShortIDRotation() throws {
        func outbound(_ shortID: String) throws -> ParsedProfile {
            let config = try feed(shortID).result.profiles[0].config
            let value = try #require(config["outbounds"]?[0])
            return try SubscriptionParser.parse(body: value.data()).profiles[0]
        }
        let row = Profile(parsed: try outbound("00"), sortIndex: 0, group: nil)
        let updated = try outbound("01")
        #expect(SubscriptionStore.matches([row], [updated], row.id, [])[0]?.id == row.id)
    }

    @Test func unrelatedProxiesCannotRotateAddresses() throws {
        func unbalanced(_ host: String) throws -> ParsedProfile {
            let config = try feed("00", host: host).result.profiles[0].config.setting("routing", to: ["rules": []])
            return try SubscriptionParser.parse(body: config.data()).profiles[0]
        }
        let row = Profile(parsed: try unbalanced("one.example"), sortIndex: 0, group: nil)
        let moved = try unbalanced("two.example")
        #expect(SubscriptionStore.matches([row], [moved], row.id, []).isEmpty)
    }
}
