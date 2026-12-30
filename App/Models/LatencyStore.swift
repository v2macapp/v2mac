import Foundation
import SwiftData
import V2MacCore

/// Background writer for latency results.
@ModelActor
actor LatencyStore {
    /// Every save makes the server list fetch and rebuild all its rows, which with a long
    /// subscription froze the window, so results are saved a few times a second; `flush` saves the rest.
    private var lastSave = ContinuousClock.now

    private func saveSoon() throws {
        if ContinuousClock.now - lastSave > .milliseconds(400) { try flush() }
    }

    func flush() throws {
        lastSave = .now
        if modelContext.hasChanges { try modelContext.save() }
    }

    func apply(id: UUID, outcome: LatencyOutcome?, kind: String) throws -> ServerHistory? {
        guard let profile = try modelContext.fetch(FetchDescriptor<Profile>(predicate: #Predicate { $0.id == id })).first else { return nil }
        var history: ServerHistory?
        if kind == "real", let outcome {
            var updated = profile.history
            updated.recordProbe(outcome)
            profile.history = updated
            history = updated
        }
        profile.delayKindRaw = kind
        profile.delayTestedAt = Date()
        switch outcome {
        case .ok(let ms)?:
            profile.delayState = .ok
            profile.delayMs = ms
        case .timeout?:
            profile.delayState = .timeout
            profile.delayMs = nil
        case .invalid?:
            profile.delayState = .invalid
            profile.delayMs = nil
        case nil:
            profile.delayState = .na
            profile.delayMs = nil
        }
        try saveSoon()
        return history
    }

    /// Live checks include connection setup. Keep the last warmed delay in the server list.
    func recordLiveProbe(id: UUID, outcome: LatencyOutcome) throws {
        guard let profile = try modelContext.fetch(FetchDescriptor<Profile>(predicate: #Predicate { $0.id == id })).first else { return }
        profile.history.recordProbe(outcome)
        try flush()
    }

    func recordPacketLoss(id: UUID, fingerprint: String, missed: Int) throws {
        guard let profile = try modelContext.fetch(FetchDescriptor<Profile>(predicate: #Predicate { $0.id == id })).first,
              profile.fingerprint == fingerprint else { return }
        profile.history.recordPacketLoss(missed)
        try flush()
    }

    func applySpeed(id: UUID, outcome: SpeedOutcome?) throws {
        guard let profile = try modelContext.fetch(FetchDescriptor<Profile>(predicate: #Predicate { $0.id == id })).first else { return }
        if let outcome { profile.history.recordSpeed(outcome) }
        switch outcome {
        case .ok(let bps)?: profile.speedBps = bps
        case .failed?: profile.speedBps = 0
        case nil: profile.speedBps = nil
        }
        try saveSoon()
    }
}
