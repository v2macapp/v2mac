import Foundation
import SwiftData
import Testing
import V2MacCore

@Suite @MainActor
struct SubscriptionStoreTests {
    private func feed(_ shortID: String, host: String = "one.example", key: String = "test-key") throws -> FetchOutcome {
        let json = #"""
        {
          "remarks": "Pool",
          "routing": {"rules": []},
          "outbounds": [
            {
              "protocol": "vless",
              "settings": {"vnext": [{"address": "\#(host)", "port": 443, "users": [{"id": "test-user"}]}]},
              "streamSettings": {
                "security": "reality",
                "realitySettings": {"publicKey": "\#(key)", "shortId": "\#(shortID)"}
              }
            },
            {"protocol": "freedom"}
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
}
