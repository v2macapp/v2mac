import Foundation
import Testing
import V2MacCore

/// A made-up `networksetup` keeps its settings in a file; the Mac's own are never touched.
@Suite(.serialized) @MainActor struct UserProxyAgentTests {
    private func withFake(refusing: Bool = false, _ body: @MainActor (UserProxyAgent, String, @MainActor () -> String) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("v2mac-proxy-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("web")
        let tool = directory.appendingPathComponent("networksetup")
        try """
        #!/bin/sh
        case "$1" in
          -listnetworkserviceorder) printf '(1) Demo Wi-Fi\\n(Hardware Port: Wi-Fi, Device: en0)\\n' ;;
          -getwebproxy) [ -s '\(state.path)' ] && printf 'Enabled: Yes\\nServer: 127.0.0.1\\nPort: %s\\n' "$(cat '\(state.path)')" || echo 'Enabled: No' ;;
          -setwebproxy) \(refusing ? "exit 14" : "[ \"$2\" = 'Demo Wi-Fi' ] && printf %s \"$4\" > '\(state.path)'") ;;
          -setwebproxystate) : > '\(state.path)' ;;
        esac
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let path = directory.path + ":/usr/bin:/bin"
        let agent = UserProxyAgent(path: path)
        try await body(agent, path) { (try? String(contentsOf: state, encoding: .utf8)) ?? "" }
        await agent.stop()
    }

    @Test func setsChangesAndClears() async throws {
        try await withFake { agent, _, port in
            #expect(await agent.set(port: 10818) == .set)
            #expect(port() == "10818")
            agent.clear()
            #expect(await agent.set(port: 10819) == .set)
            #expect(port() == "10819")
            await agent.stop()
            #expect(port() == "")
            // Used again after a stop.
            #expect(await agent.set(port: 10818) == .set)
            #expect(port() == "10818")
        }
    }

    @Test func reportsARefusal() async throws {
        try await withFake(refusing: true) { agent, _, port in
            #expect(await agent.set(port: 10818) == .denied)
            #expect(port() == "")
        }
    }

    /// The writer is killed with SIGKILL, as in a crash of the app: the pipe closes and the shell cleans up.
    @Test func clearsWhenTheAppIsGone() async throws {
        try await withFake { _, path, port in
            let writer = Process(), shell = Process(), pipe = Pipe()
            writer.executableURL = URL(fileURLWithPath: "/bin/sh")
            writer.arguments = ["-c", "echo 10818; exec sleep 60"]
            writer.standardOutput = pipe
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", SystemProxy.agentScript, "test", ""]
            shell.environment = ["PATH": path]
            shell.standardInput = pipe
            shell.standardOutput = FileHandle.nullDevice
            try writer.run()
            try shell.run()
            try pipe.fileHandleForWriting.close()
            @MainActor func wait(for value: String) async -> Bool {
                let deadline = ContinuousClock.now + .seconds(5)
                while port() != value, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
                return port() == value
            }
            #expect(await wait(for: "10818"))
            kill(writer.processIdentifier, SIGKILL)
            #expect(await wait(for: ""))
        }
    }
}
