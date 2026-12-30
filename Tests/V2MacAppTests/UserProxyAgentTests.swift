import Foundation
import Testing
import V2MacCore

/// A made-up `networksetup` keeps its settings in a file; the Mac's own are never touched.
@Suite(.serialized) @MainActor struct UserProxyAgentTests {
    private func withFake(refusing: Bool = false, _ body: @MainActor (UserProxyAgent, String, @MainActor () -> String) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("v2mac-proxy-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("webproxy")
        let tool = directory.appendingPathComponent("networksetup")
        let script = #"""
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        key=${1#-???}
        case "$1" in
          -listnetworkserviceorder) printf '(1) Demo Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n' ;;
          -get*proxy) cat "$key" 2>/dev/null || echo 'Enabled: No' ;;
          -set*proxy)
            [ "$2" = 'Demo Wi-Fi' ] || exit 1
            if [ -f retry ] && [ "$3" = old.example ]; then rm retry; exit 14; fi
            if [ -f refuse ] && [ "$1" = -setsecurewebproxy ]; then exit 14; fi
            printf 'Enabled: Yes\nServer: %s\nPort: %s\n' "$3" "$4" > "$key" ;;
          -set*proxystate)
            if [ -f retryOff ] && [ "$1" = -setwebproxystate ]; then
              [ ! -s retryOff ] || cat retryOff > webproxy
              rm retryOff
              exit 14
            fi
            echo 'Enabled: No' > "${key%state}" ;;
          -getproxybypassdomains) cat bypass 2>/dev/null || echo "There aren't any bypass domains set on Demo Wi-Fi." ;;
          -setproxybypassdomains) shift 2; printf '%s\n' "$@" > bypass ;;
        esac
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        if refusing { try Data().write(to: directory.appendingPathComponent("refuse")) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let path = directory.path + ":/usr/bin:/bin"
        let agent = UserProxyAgent(path: path)
        try await body(agent, path) {
            let text = (try? String(contentsOf: state, encoding: .utf8)) ?? ""
            return text.components(separatedBy: "Port: ").dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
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

    @Test func restoresOnlySettingsStillOwnedByTheAgent() async throws {
        try await withFake { agent, path, port in
            let directory = URL(fileURLWithPath: String(path.prefix { $0 != ":" }))
            let web = directory.appendingPathComponent("webproxy")
            let secure = directory.appendingPathComponent("securewebproxy")
            let bypass = directory.appendingPathComponent("bypass")
            let prior = "Enabled: Yes\nServer: old.example\nPort: 3128\n"
            let external = "Enabled: Yes\nServer: changed.example\nPort: 8888\n"
            try prior.write(to: web, atomically: true, encoding: .utf8)
            try "*.example\nlocal.test\n".write(to: bypass, atomically: true, encoding: .utf8)
            #expect(await agent.set(port: 10818) == .set)
            #expect(port() == "10818")
            try external.write(to: secure, atomically: true, encoding: .utf8)
            #expect(await agent.set(port: 10818) == .changed)
            try Data().write(to: directory.appendingPathComponent("retry"))
            await agent.stop()
            #expect(try String(contentsOf: web, encoding: .utf8) == prior)
            #expect(try String(contentsOf: secure, encoding: .utf8) == external)
            #expect(try String(contentsOf: bypass, encoding: .utf8) == "*.example\nlocal.test\n")
        }
    }

    @Test(arguments: ["", "Enabled: Yes\nServer: changed.example\nPort: 8888\n"])
    func retriesDisablingASavedProxyOnlyWhileUnchanged(external: String) async throws {
        try await withFake { agent, path, _ in
            let directory = URL(fileURLWithPath: String(path.prefix { $0 != ":" }))
            let web = directory.appendingPathComponent("webproxy")
            try "Enabled: No\nServer: old.example\nPort: 3128\n".write(to: web, atomically: true, encoding: .utf8)
            #expect(await agent.set(port: 10818) == .set)
            try Data(external.utf8).write(to: directory.appendingPathComponent("retryOff"))
            await agent.stop()
            let restored = try String(contentsOf: web, encoding: .utf8)
            #expect(restored == (external.isEmpty ? "Enabled: No\n" : external))
        }
    }

    @Test func preservesAuthenticatedSettings() async throws {
        try await withFake { agent, path, _ in
            let web = URL(fileURLWithPath: String(path.prefix { $0 != ":" })).appendingPathComponent("webproxy")
            let prior = "Enabled: Yes\nServer: old.example\nPort: 3128\nAuthenticated Proxy Enabled: 1\n"
            try prior.write(to: web, atomically: true, encoding: .utf8)
            #expect(await agent.set(port: 10818) == .protectedSettings)
            #expect(try String(contentsOf: web, encoding: .utf8) == prior)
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
            shell.arguments = ["-c", SystemProxy.agentScript, "test", UUID().uuidString]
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
