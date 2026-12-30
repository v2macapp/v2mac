import Foundation
import SwiftData
import V2MacCore

@Model
final class ServerGroup {
    @Attribute(.unique) var id: UUID
    var name: String
    var subscriptionURL: String
    var sortIndex: Int
    var createdAt: Date
    var autoUpdateEnabled: Bool = true
    var serverIntervalHours: Int?
    var lastUpdatedAt: Date?
    var lastUpdateViaProxy: Bool?
    var lastUpdateError: String?
    var lastSkippedCount: Int = 0
    var lastSkippedData: Data?
    var usedBytes: Int64?
    var totalBytes: Int64?
    var expiresAt: Date?
    var uploadBytes: Int64?
    var downloadBytes: Int64?
    /// A client User-Agent that made this provider send its usage headers (found automatically).
    var userAgent: String?
    /// True once the automatic User-Agent search has run, so it is not repeated on every update.
    var userAgentProbed: Bool = false
    /// A `GroupColor`; nil until the user picks one.
    var colorName: String?
    var supportURL: String?
    var webPageURL: String?
    /// Disabled subscriptions keep only their name and URL: no servers, no updates.
    var isDisabled: Bool = false
    @Relationship(deleteRule: .cascade, inverse: \Profile.group)
    var profiles: [Profile] = []

    init(name: String, subscriptionURL: String, sortIndex: Int) {
        id = UUID()
        self.name = name
        self.subscriptionURL = subscriptionURL
        self.sortIndex = sortIndex
        createdAt = Date()
    }
}

extension ServerGroup {
    /// Every new store already has an empty Custom Configs group.
    static func needsSetup(_ groups: [ServerGroup]) -> Bool {
        groups.allSatisfy { $0.isManual && $0.profiles.isEmpty }
    }

    func recordSkipped(_ entries: [SkippedEntry]) {
        lastSkippedCount = entries.count
        lastSkippedData = entries.isEmpty ? nil : (try? JSONEncoder().encode(SkippedEntry.counts(entries)))
    }

    var lastSkippedSummary: String? {
        guard let lastSkippedData, let counts = try? JSONDecoder().decode([SkipReason: Int].self, from: lastSkippedData) else { return nil }
        return SkipReason.summary(counts)
    }

    static let manualName = "Custom Configs"

    /// The group for pasted configs: it has no subscription to update from.
    var isManual: Bool { subscriptionURL.isEmpty }

    /// The stored name is English for Custom Configs; it is shown in the user's language.
    var displayName: String { isManual ? String(localized: "Custom Configs") : name }
}
