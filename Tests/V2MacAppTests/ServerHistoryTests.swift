import Foundation
import SwiftData
import Testing
import V2MacCore

@Suite @MainActor
struct ServerHistoryTests {
    @Test func liveChecksPreserveListValuesAndEditsResetHistory() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Profile.self, ServerGroup.self, configurations: configuration)
        func server(_ port: Int) -> ParsedProfile {
            ParsedProfile(name: "Demo", kind: .outbound, protocolName: "socks", address: "example.com",
                          port: port, transport: "raw", security: "none",
                          config: ["protocol": "socks", "settings": ["port": .number(Double(port))]])
        }
        let saved = Profile(parsed: server(443), sortIndex: 0, group: nil)
        container.mainContext.insert(saved)
        try container.mainContext.save()
        let id = saved.id
        let store = LatencyStore(modelContainer: container)
        _ = try await store.apply(id: id, outcome: .ok(ms: 81), kind: "real")
        _ = try await store.apply(id: id, outcome: .ok(ms: 5), kind: "tcp")
        try await store.applySpeed(id: id, outcome: .ok(bytesPerSecond: 1_024))
        try await store.recordLiveProbe(id: id, outcome: .timeout)
        try await store.recordPacketLoss(id: id, fingerprint: saved.fingerprint, missed: 3)
        let context = ModelContext(container)
        let row = try #require(context.fetch(FetchDescriptor<Profile>()).first)
        #expect(row.delayMs == 5)
        #expect(row.history.delays == [81, nil])
        #expect(row.history.meanSpeed == 1_024)
        #expect(row.history.packetLoss == 0.3)
        row.update(from: server(443), sortIndex: 1)
        #expect(row.history.delays == [81, nil])
        row.edit(from: server(8443))
        #expect(row.history == ServerHistory())
    }
}
