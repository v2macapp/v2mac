import Foundation

/// Only a fresh HTTP response qualifies. Optional history ranks the qualifying peers.
public struct AutoSelectionPolicy: Sendable {
    /// `degraded`: a switch condition the user set was met (spec 9.7, conditions); the
    /// fastest other server that answers is taken.
    public enum Reason: Sendable { case initial, faster, fallback, degraded }

    public private(set) var manualOverride = false
    public private(set) var consecutiveFailures = 0
    public private(set) var consecutiveSlow = 0
    private var lastSwitch: Date?
    private var unavailableUntil: [UUID: Date] = [:]
    public let switchCooldown: TimeInterval
    public let failureCooldown: TimeInterval

    public init(switchCooldown: TimeInterval = 60, failureCooldown: TimeInterval = 120) {
        self.switchCooldown = switchCooldown
        self.failureCooldown = failureCooldown
    }

    public mutating func selectManually() {
        manualOverride = true
        consecutiveFailures = 0
        lastSwitch = nil
        unavailableUntil = [:]
    }

    /// Two consecutive failed live HTTP requests are needed before trying another server.
    public mutating func recordHealth(_ outcome: LatencyOutcome) -> Bool {
        if case .ok = outcome { consecutiveFailures = 0 } else { consecutiveFailures += 1 }
        return consecutiveFailures >= 2
    }

    /// Two health checks in a row that answered slower than `limit` milliseconds ask for a
    /// faster server, and the count starts again. A failed check neither counts nor resets:
    /// failures have their own rule.
    public mutating func recordDelay(_ outcome: LatencyOutcome, limit: Int) -> Bool {
        guard case .ok(let ms) = outcome else { return false }
        consecutiveSlow = ms > limit ? consecutiveSlow + 1 : 0
        guard consecutiveSlow >= 2 else { return false }
        consecutiveSlow = 0
        return true
    }

    public mutating func didSwitch(at now: Date) {
        lastSwitch = now
        consecutiveFailures = 0
        consecutiveSlow = 0
    }

    /// With history off, fallback takes the first responding peer in group order.
    public mutating func choose(
        results: [LatencyResult], currentID: UUID, reason: Reason, now: Date,
        histories: [UUID: ServerHistory]? = nil
    ) -> UUID? {
        unavailableUntil = unavailableUntil.filter { $0.value > now }
        if reason == .fallback || reason == .degraded {
            manualOverride = false
            unavailableUntil[currentID] = now.addingTimeInterval(failureCooldown)
        }
        if reason != .initial, let lastSwitch, now.timeIntervalSince(lastSwitch) < switchCooldown { return nil }
        if manualOverride, reason != .fallback, reason != .degraded { return nil }
        let responding = results.compactMap { result -> (id: UUID, ms: Int)? in
            guard unavailableUntil[result.id] == nil, case .ok(let ms) = result.outcome, ms > 0 else { return nil }
            return (result.id, ms)
        }
        let candidate: (id: UUID, ms: Int)?
        if let histories {
            candidate = responding.min {
                (histories[$0.id] ?? ServerHistory()).rank(liveDelay: $0.ms) <
                (histories[$1.id] ?? ServerHistory()).rank(liveDelay: $1.ms)
            }
        } else {
            candidate = reason == .fallback ? responding.first : responding.min { $0.ms < $1.ms }
        }
        guard let candidate, candidate.id != currentID else { return nil }
        if reason == .faster {
            guard let current = responding.first(where: { $0.id == currentID }),
                  current.ms - candidate.ms >= max(100, Int(Double(current.ms) * 0.25)) else { return nil }
        }
        return candidate.id
    }
}
