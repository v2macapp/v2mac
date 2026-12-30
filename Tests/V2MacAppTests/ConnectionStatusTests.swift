import Testing

@MainActor struct ConnectionStatusTests {
    @Test func requestedProtectionAndRunningCoreAreIndependent() {
        typealias Status = ConnectionController.DisplayStatus
        func connected(_ tun: TunController.State, requested: Bool = true) -> Status {
            .resolve(phase: .connected, recovering: false, tunRequested: requested, tun: tun, firewall: .off)
        }
        #expect(connected(.on) == .tunnel)
        #expect(connected(.off, requested: false) == .local)
        #expect(connected(.failed("test")) == .tunnelUnavailable)
        #expect(connected(.starting) == .connecting)
        #expect(Status.resolve(phase: .off, recovering: false, tunRequested: false, tun: .off, firewall: .leftOver) == .blocked)
        #expect(Status.resolve(phase: .connected, recovering: false, tunRequested: false, tun: .off, firewall: .failed("test")) == .firewallFailed)
        #expect(Status.resolve(phase: .switching, recovering: true, tunRequested: true, tun: .off, firewall: .armed) == .reconnecting)
    }
}
