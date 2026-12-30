import Foundation

extension ConnectionController {
    /// The power button still controls the local core when only the tunnel has failed.
    enum DisplayStatus: Equatable {
        case off, connecting, switching, reconnecting, tunnel, local, tunnelUnavailable, blocked, firewallFailed, failed

        var title: String {
            switch self {
            case .off: String(localized: "Off")
            case .connecting: String(localized: "Connecting…")
            case .switching: String(localized: "Switching…")
            case .reconnecting: String(localized: "Reconnecting…")
            case .tunnel: String(localized: "System tunnel active")
            case .local: String(localized: "Local proxy connected")
            case .tunnelUnavailable: String(localized: "TUN unavailable · Local proxy only")
            case .blocked: String(localized: "Kill switch is blocking traffic")
            case .firewallFailed: String(localized: "Kill switch unavailable")
            case .failed: String(localized: "Connection failed")
            }
        }

        static func resolve(phase: Phase, recovering: Bool, tunRequested: Bool, tun: TunController.State,
                            firewall: KillSwitchController.State) -> Self {
            if case .failed = firewall { return .firewallFailed }
            if firewall == .leftOver { return .blocked }
            if recovering { return .reconnecting }
            switch phase {
            case .off: return firewall == .armed ? .blocked : .off
            case .failed: return firewall == .armed ? .blocked : .failed
            case .connecting: return .connecting
            case .switching: return .switching
            case .connected:
                if tun == .on { return .tunnel }
                guard tunRequested else { return .local }
                if tun == .starting || tun == .authorizing { return .connecting }
                return .tunnelUnavailable
            }
        }
    }

    var displayStatus: DisplayStatus {
        .resolve(phase: phase, recovering: isRecovering, tunRequested: tun.isEnabled, tun: tun.state, firewall: killSwitch.state)
    }
}
