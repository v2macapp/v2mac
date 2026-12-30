/// Bounded, local measurements. Never store URLs, addresses, or errors returned by a server.
public struct ServerHistory: Codable, Sendable, Equatable {
    public static let pingsPerTest = 10
    public private(set) var delays: [Int?] = []
    private var speeds: [Double] = []
    private var missedPings: [Int] = []

    public init() {}

    public mutating func recordProbe(_ outcome: LatencyOutcome) {
        switch outcome {
        case .ok(let ms): delays.append(ms)
        case .timeout: delays.append(nil)
        case .invalid: return // A local configuration error isn't a failed HTTP request.
        }
        if delays.count > 20 { delays.removeFirst() }
    }

    public mutating func recordSpeed(_ outcome: SpeedOutcome) {
        switch outcome {
        case .ok(let bps) where bps.isFinite && bps > 0: speeds.append(bps)
        case .failed: speeds.append(0)
        default: return
        }
        if speeds.count > 5 { speeds.removeFirst() }
    }

    public mutating func recordPacketLoss(_ missed: Int) {
        guard (0...Self.pingsPerTest).contains(missed) else { return }
        missedPings.append(missed)
        if missedPings.count > 5 { missedPings.removeFirst() }
    }

    public var failures: Int { delays.count { $0 == nil } }
    public var meanDelay: Int? {
        let replies = delays.compactMap { $0 }
        return replies.isEmpty ? nil : replies.reduce(0, +) / replies.count
    }
    public var meanSpeed: Double? {
        speeds.isEmpty ? nil : speeds.reduce(0, +) / Double(speeds.count)
    }
    public var packetLoss: Double? {
        guard !missedPings.isEmpty else { return nil }
        return Double(missedPings.reduce(0, +)) / Double(missedPings.count * Self.pingsPerTest)
    }

    /// Fewer HTTP failures first. Within a 100 ms delay band, prefer measured throughput.
    /// ICMP can be blocked even when HTTP works, so it is informational only.
    func rank(liveDelay: Int) -> (Double, Int, Double, Int) {
        let failureRate = Double(failures) / Double(max(1, delays.count))
        let delay = (liveDelay + (meanDelay ?? liveDelay)) / 2
        return (failureRate, delay / 100, -(meanSpeed ?? 0), liveDelay)
    }
}
