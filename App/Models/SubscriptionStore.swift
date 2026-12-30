import Foundation
import SwiftData
import V2MacCore

/// A fetched subscription plus the User-Agent that produced it.
struct FetchOutcome: Sendable {
    var result: SubscriptionResult
    var userAgent: String?
    var probed: Bool
}

extension SubscriptionMetadata {
    /// The provider sent traffic or expiry information.
    var hasUsageInfo: Bool { usedBytes != nil || totalBytes != nil || expiresAt != nil }
}

/// Background writer for subscription data (spec 6.4 reconcile).
@ModelActor
actor SubscriptionStore {
    func createGroup(url: String, name: String, outcome: FetchOutcome, viaProxy: Bool) throws -> UUID {
        let all = try modelContext.fetch(FetchDescriptor<ServerGroup>())
        let group = ServerGroup(name: name, subscriptionURL: url, sortIndex: (all.map(\.sortIndex).max() ?? -1) + 1)
        modelContext.insert(group)
        reconcile(group, with: outcome.result, viaProxy: viaProxy, activeProfileID: nil, favoriteIDs: [])
        group.userAgent = outcome.userAgent
        group.userAgentProbed = outcome.probed
        try modelContext.save()
        return group.id
    }

    /// Appends pasted configs to the one group without a subscription URL, creating it on first use.
    /// Configs the group already has are left alone. Returns the group and how many were new.
    func addManual(_ parsed: [ParsedProfile], groupName: String, skipped: [SkippedEntry] = []) throws -> (groupID: UUID, added: Int) {
        let all = try modelContext.fetch(FetchDescriptor<ServerGroup>())
        let group: ServerGroup
        if let existing = all.first(where: \.isManual) {
            group = existing
        } else {
            // Kept ahead of the subscriptions, whose indexes start at 0.
            group = ServerGroup(name: groupName, subscriptionURL: "", sortIndex: -1)
            group.autoUpdateEnabled = false
            modelContext.insert(group)
        }
        var known = Set(group.profiles.map(\.fingerprint))
        var nextIndex = (group.profiles.map(\.sortIndex).max() ?? -1) + 1
        var added = 0
        for profile in parsed where known.insert(profile.fingerprint).inserted {
            modelContext.insert(Profile(parsed: profile, sortIndex: nextIndex, group: group))
            nextIndex += 1
            added += 1
        }
        if added > 0 { group.recordSkipped(skipped) }
        try modelContext.save()
        return (group.id, added)
    }

    /// What an update changed, and the account figures it left the group with.
    struct Summary: Sendable {
        var groupName: String
        var added = 0
        var removed = 0
        var activeRemoved = false
        /// Favorites the subscription no longer lists; they were kept, marked as removed.
        var missingFavorites: [UUID] = []
        var usedBytes: Int64?
        var totalBytes: Int64?
        var expiresAt: Date?
    }

    /// `favoriteIDs` comes from the caller: favorites are set on the main context, and this one
    /// must not decide what to delete from a copy that may not have caught up.
    @discardableResult
    func apply(_ outcome: FetchOutcome, to groupID: UUID, viaProxy: Bool, activeProfileID: UUID?, favoriteIDs: Set<UUID>) throws -> Summary? {
        guard let group = try fetchGroup(groupID) else { return nil }
        // Read the owning side. An inverse collection can miss rows after background saves.
        let rows = try modelContext.fetch(FetchDescriptor<Profile>(
            predicate: #Predicate { $0.group?.id == groupID }
        ))
        var summary = reconcile(group, existing: rows, with: outcome.result, viaProxy: viaProxy, activeProfileID: activeProfileID, favoriteIDs: favoriteIDs)
        group.userAgent = outcome.userAgent
        group.userAgentProbed = outcome.probed
        try modelContext.save()
        summary.usedBytes = group.usedBytes
        summary.totalBytes = group.totalBytes
        summary.expiresAt = group.expiresAt
        return summary
    }

    /// A failed fetch never touches the group's servers.
    func recordFailure(groupID: UUID, message: String) throws {
        guard let group = try fetchGroup(groupID) else { return }
        group.lastUpdateError = message
        try modelContext.save()
    }

    private func fetchGroup(_ id: UUID) throws -> ServerGroup? {
        try modelContext.fetch(FetchDescriptor<ServerGroup>(predicate: #Predicate { $0.id == id })).first
    }

    @discardableResult
    private func reconcile(_ group: ServerGroup, existing rows: [Profile] = [], with result: SubscriptionResult, viaProxy: Bool, activeProfileID: UUID?, favoriteIDs: Set<UUID>) -> Summary {
        var summary = Summary(groupName: group.name)
        let existing = rows.sorted { $0.sortIndex < $1.sortIndex }
        let matches = Self.matches(existing, result.profiles, activeProfileID, favoriteIDs)
        var reused = Set<UUID>()
        for (index, parsed) in result.profiles.enumerated() {
            if let match = matches[index] {
                match.edit(from: parsed)
                match.sortIndex = index
                reused.insert(match.id)
            } else {
                modelContext.insert(Profile(parsed: parsed, sortIndex: index, group: group))
                summary.added += 1
            }
        }

        for old in existing where !reused.contains(old.id) {
            // A server already marked as removed upstream is not removed a second time.
            if !old.isStale { summary.removed += 1 }
            let isFavorite = favoriteIDs.contains(old.id)
            // A favorite is never deleted here: only the user removes it (spec 6.6).
            if old.id == activeProfileID || isFavorite {
                if old.id == activeProfileID, !old.isStale { summary.activeRemoved = true }
                if isFavorite { summary.missingFavorites.append(old.id) }
                old.isStale = true
                old.sortIndex = result.profiles.count + 1000
            } else {
                modelContext.delete(old)
            }
        }

        let m = result.metadata
        group.serverIntervalHours = m.updateIntervalHours ?? group.serverIntervalHours
        // A response without usage headers keeps the last known account info instead of blanking it.
        if m.hasUsageInfo {
            group.usedBytes = m.usedBytes
            group.totalBytes = m.totalBytes
            group.expiresAt = m.expiresAt
            group.uploadBytes = m.uploadBytes
            group.downloadBytes = m.downloadBytes
        }
        group.supportURL = m.supportURL?.absoluteString ?? group.supportURL
        group.webPageURL = m.webPageURL?.absoluteString ?? group.webPageURL
        group.lastUpdatedAt = Date()
        group.lastUpdateViaProxy = viaProxy
        group.recordSkipped(result.skipped)
        group.lastUpdateError = nil
        return summary
    }

    // Reserve exact matches before considering rotations. Never identify a server by name alone.
    static func matches(_ old: [Profile], _ incoming: [ParsedProfile],
                        _ active: UUID?, _ favorites: Set<UUID>) -> [Int: Profile] {
        func rank(_ p: Profile) -> Int {
            if p.id == active { return 0 }
            if favorites.contains(p.id) { return 1 }
            return p.isStale ? 3 : 2
        }
        var buckets = Dictionary(grouping: old.reversed(), by: { $0.fingerprint })
        var matches: [Int: Profile] = [:]
        var used = Set<UUID>()
        for (i, p) in incoming.enumerated() {
            if let exact = buckets[p.fingerprint]?.popLast() {
                matches[i] = exact
                used.insert(exact.id)
            }
        }
        guard matches.count < incoming.count, !old.isEmpty else { return matches }
        let ordered = old.sorted { rank($0) < rank($1) }
        let byName = Dictionary(grouping: ordered, by: { $0.name })
        let counts = Dictionary(grouping: incoming.indices, by: { incoming[$0].name })
        for (i, p) in incoming.enumerated() where matches[i] == nil {
            guard counts[p.name]?.count == 1, let candidates = byName[p.name],
                  let key = rotationKey(p.config) else { continue }
            matches[i] = candidates.first {
                !used.contains($0.id) && $0.kindRaw == p.kind.rawValue &&
                $0.protocolName == p.protocolName && $0.config.flatMap(rotationKey) == key
            }
        }
        return matches
    }

    // Compare copies only. A refresh always saves the complete incoming config.
    private static func rotationKey(_ config: JSONValue) -> JSONValue? {
        let full = config["outbounds"]?.arrayValue
        var outbounds = full ?? [config]
        var found = false
        var candidates: [String: Int] = [:]
        for (i, outbound) in outbounds.enumerated() {
            guard let stream = outbound["streamSettings"], stream["security"] == "reality",
                  let reality = stream["realitySettings"], reality["shortId"]?.stringValue != nil else { continue }
            found = true
            let normalized = stream.setting("realitySettings", to: reality.removing("shortId"))
            outbounds[i] = outbound.setting("streamSettings", to: normalized)

            guard outbound["protocol"] == "vless", let tag = outbound["tag"]?.stringValue, !tag.isEmpty,
                  let key = reality["publicKey"]?.stringValue, !key.isEmpty,
                  let nodes = outbound["settings"]?["vnext"]?.arrayValue, nodes.count == 1,
                  let address = nodes[0]["address"]?.stringValue, !address.isEmpty,
                  let users = nodes[0]["users"]?.arrayValue, !users.isEmpty,
                  users.allSatisfy({ $0["id"]?.stringValue?.isEmpty == false }) else { continue }
            candidates[tag] = i
        }
        guard found else { return nil }
        guard full != nil else { return outbounds[0] }

        // Xray balancer selectors are tag prefixes. A direct outbound is not a second server.
        for balancer in config["routing"]?["balancers"]?.arrayValue ?? [] {
            let prefixes = balancer["selector"]?.arrayValue?.compactMap(\.stringValue).filter { !$0.isEmpty } ?? []
            let members = candidates.filter { tag, _ in prefixes.contains { tag.hasPrefix($0) } }
            guard members.count > 1 else { continue }
            for i in members.values {
                guard let settings = outbounds[i]["settings"], let node = settings["vnext"]?[0] else { continue }
                let pool = settings.setting("vnext", to: .array([node.removing("address")]))
                outbounds[i] = outbounds[i].setting("settings", to: pool)
            }
        }
        return config.setting("outbounds", to: .array(outbounds))
    }
}
