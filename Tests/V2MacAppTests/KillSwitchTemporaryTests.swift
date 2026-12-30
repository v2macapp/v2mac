import Foundation
import Testing
import V2MacCore

/// Spec 9.11: what a sign-in page's network gets from the kill switch, and for how long.
@MainActor @Suite struct KillSwitchTemporaryTests {
    private func withArmed(_ body: (KillSwitchController, TunController, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("v2mac-ks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("state")
        let tun = TunController(logs: LogStore(), stateDirectory: state, rootDirectory: directory.appendingPathComponent("helper"),
                                authorize: { _ in .cancelled })
        let killSwitch = KillSwitchController(session: tun, marker: directory.appendingPathComponent("marker"))
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data().write(to: state.appendingPathComponent(KillSwitch.flag))
        try body(killSwitch, tun, state)
    }

    @Test func aScopedAddressNeverMakesTheRequestInvalid() throws {
        try withArmed { killSwitch, tun, _ in
            let token = killSwitch.beginTemporary()
            #expect(killSwitch.allowResolversTemporarily(["fe80::1%en0"], token: token))
            #expect(killSwitch.allowTemporarily(["fe80::2%en0", "not an address"], token: token))
            #expect(tun.privilegedState.resolverAddresses == ["fe80::1"])
            #expect(tun.privilegedState.allowedAddresses == ["fe80::2"])
            try tun.privilegedState.validate()
        }
    }

    @Test func nameServersGetOnlyTheResolverList() throws {
        try withArmed { killSwitch, tun, state in
            #expect(killSwitch.allowResolversTemporarily(["9.9.9.9"], token: killSwitch.beginTemporary()))
            #expect(tun.privilegedState.allowedAddresses == [])
            let file = try String(contentsOf: state.appendingPathComponent(KillSwitch.resolverFile), encoding: .utf8)
            #expect(file == "9.9.9.9\n")
            killSwitch.endTemporary()
            #expect(tun.privilegedState.resolverAddresses == [])
        }
    }

    /// The block failed (its flag is gone) while a sign-in was open: the next one must not start with its addresses.
    @Test func theEndCountsWhileTheBlockIsDownToo() throws {
        try withArmed { killSwitch, tun, state in
            let token = killSwitch.beginTemporary()
            #expect(killSwitch.allowTemporarily(["203.0.113.1"], token: token))
            #expect(killSwitch.allowResolversTemporarily(["203.0.113.2"], token: token))
            try FileManager.default.removeItem(at: state.appendingPathComponent(KillSwitch.flag))
            killSwitch.endTemporary()
            #expect(tun.privilegedState.allowedAddresses == [])
            #expect(tun.privilegedState.resolverAddresses == [])
            let file = try String(contentsOf: state.appendingPathComponent(KillSwitch.allowFile), encoding: .utf8)
            #expect(!file.contains("203.0.113.1"))
        }
    }

    @Test func nothingIsLetThroughAfterTheEnd() throws {
        try withArmed { killSwitch, tun, _ in
            let old = killSwitch.beginTemporary()
            #expect(killSwitch.allowTemporarily(["203.0.113.1"], token: old))
            killSwitch.endTemporary()
            #expect(!killSwitch.allowTemporarily(["203.0.113.2"], token: old))
            let new = killSwitch.beginTemporary()
            #expect(!killSwitch.allowResolversTemporarily(["203.0.113.3"], token: old))
            #expect(tun.privilegedState.allowedAddresses == [])
            #expect(tun.privilegedState.resolverAddresses == [])
            #expect(killSwitch.allowTemporarily(["203.0.113.4"], token: new))
        }
    }

    @Test func rearmKeepsMonitoringAndAcceptsRotatedAddresses() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("v2mac-ks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let status = directory.appendingPathComponent(KillSwitch.statusFile)
        let tun = TunController(logs: LogStore(), stateDirectory: directory, rootDirectory: directory,
                                authorize: { _ in
                                    do { try Data("armed".utf8).write(to: status); return .started }
                                    catch { return .failed(error.localizedDescription) }
                                }, helperIsAlive: { _ in true }, core: { URL(fileURLWithPath: #filePath) })
        var answer = "192.0.2.1"
        var duringLookup: (@MainActor () async -> Void)?
        let controller = KillSwitchController(session: tun, marker: directory.appendingPathComponent("marker")) { hosts in
            let callback = duringLookup
            duringLookup = nil
            await callback?()
            return hosts == ["cdn.example"] ? [answer] : hosts
        }
        defer { controller.endSession() }
        #expect(await controller.arm(allowing: ["cdn.example"], resolvers: []) == true)
        answer = "192.0.2.2"
        await controller.refreshAddresses()
        #expect(tun.privilegedState.allowedAddresses == ["192.0.2.1", "192.0.2.2"])

        // A proxy lookup remains valid across a re-arm. The previous arm's DNS refresh does not.
        duringLookup = { #expect(await controller.arm(allowing: ["cdn.example"], resolvers: []) == true) }
        await controller.allow(["192.0.2.3"])
        answer = "192.0.2.4"
        duringLookup = { #expect(await controller.arm(allowing: ["192.0.2.5"], resolvers: []) == true) }
        await controller.refreshAddresses()
        #expect(tun.privilegedState.allowedAddresses == ["192.0.2.1", "192.0.2.2", "192.0.2.3", "192.0.2.5"])

        try Data("unavailable".utf8).write(to: status)
        let deadline = ContinuousClock.now + .seconds(5)
        while controller.state == .armed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard case .failed = controller.state else { Issue.record("Firewall status watch stopped"); return }

        duringLookup = { await controller.lift() }
        await controller.allow(["192.0.2.6"])
        #expect(tun.privilegedState.allowedAddresses.isEmpty)
        duringLookup = { await controller.lift() }
        #expect(await controller.arm(allowing: ["192.0.2.7"], resolvers: []) == nil)
        #expect(!tun.privilegedState.killSwitchEnabled)
        #expect(tun.privilegedState.allowedAddresses.isEmpty)
    }
}
