import Foundation
import Testing
import V2MacCore

/// Spec 9.9, with a made-up `networksetup` that refuses, as on a standard account.
@Suite(.serialized) @MainActor
struct SystemProxyControllerTests {
    @Test func rememberedSwitchNeverPromptsByItself() async throws {
        let old = UserDefaults.standard.object(forKey: "systemProxy")
        defer { UserDefaults.standard.set(old, forKey: "systemProxy") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("v2mac-proxy-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("networksetup")
        try "#!/bin/sh\n[ \"$1\" = -listnetworkserviceorder ] && printf '(1) Demo\\n(Hardware Port: Wi-Fi, Device: en0)\\n'\nexit 14\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        UserDefaults.standard.set(true, forKey: "systemProxy")
        Prefs.registerDefaults()
        #expect(Prefs.systemProxy)
        var prompts = 0
        let session = TunController(logs: LogStore(), stateDirectory: directory.appendingPathComponent("run"),
                                    rootDirectory: directory.appendingPathComponent("helper"),
                                    authorize: { _ in prompts += 1; return .cancelled }, helperIsAlive: { _ in false },
                                    core: { tool })
        let proxy = SystemProxyController(session: session, agent: UserProxyAgent(path: directory.path + ":/usr/bin:/bin"))
        #expect(proxy.isEnabled)
        await proxy.apply(port: 10818)
        #expect(prompts == 0 && proxy.needsAccess && proxy.failure != nil)
        await proxy.giveAccess(port: 10818)
        #expect(prompts == 1 && proxy.needsAccess)
        // Closed once: the next reconnect does not ask again.
        await proxy.apply(port: 10818)
        #expect(prompts == 1)
        await proxy.shutdown()
        #expect(!proxy.needsAccess && proxy.failure == nil && session.privilegedState.proxyPort == nil)
    }
}
