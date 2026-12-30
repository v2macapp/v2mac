import Foundation
import SwiftData
import Testing
import V2MacCore

@Suite @MainActor
struct SubscriptionSummaryTests {
    @Test func storesOnlyCategoryCountsAndClearsThemOnSuccess() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ServerGroup.self, Profile.self, configurations: configuration)
        let group = ServerGroup(name: "Demo", subscriptionURL: "", sortIndex: 0)
        container.mainContext.insert(group)
        #expect(ServerGroup.needsSetup([group]))
        let profile = try #require(SubscriptionParser.parse(text: "socks://example.invalid:1080").profiles.first)
        group.profiles.append(Profile(parsed: profile, sortIndex: 0, group: nil))
        #expect(!ServerGroup.needsSetup([group]))
        let result = try SubscriptionParser.parse(text: """
        socks://example.invalid:1080
        vless://fake@example.invalid:443?type=private-option
        """)
        group.recordSkipped(result.skipped)
        try container.mainContext.save()
        let context = ModelContext(container)
        let saved = try #require(context.fetch(FetchDescriptor<ServerGroup>()).first)
        #expect(saved.lastSkippedCount == 1)
        #expect(saved.lastSkippedSummary == SkipReason.summary([.unsupportedOption: 1]))
        let data = try #require(saved.lastSkippedData)
        #expect(!String(decoding: data, as: UTF8.self).contains("private-option"))
        saved.recordSkipped([])
        #expect(saved.lastSkippedCount == 0 && saved.lastSkippedData == nil)
    }
}
