import CryptoKit
import Foundation
import Testing
@testable import V2MacCore

/// Runs the real scripts in a temporary folder with made-up `launchctl` and `codesign`; nothing is
/// installed on this Mac.
@Suite struct HelperInstallerTests {
    private let label = "com.example.demo.privileged"

    private struct Outcome { let status: Int32; let errors: String }

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v2mac-helper-\(UUID())")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // `print` fails: no such service is loaded. A `refuse-…` file makes that step fail.
        let tools = [
            "launchctl": "case \"$1\" in print) exit 113 ;; bootstrap) [ ! -e '\(root.path)/refuse-bootstrap' ] || { echo 'Bootstrap failed: 5' >&2; exit 5; } ;; esac",
            "codesign": "[ ! -e '\(root.path)/refuse-signature' ]",
        ]
        for (name, text) in tools {
            let file = bin.appendingPathComponent(name)
            try "#!/bin/sh\n\(text)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try body(root)
    }

    private func run(_ script: String, _ arguments: [String], in root: URL) throws -> Outcome {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "test"] + arguments
        process.environment = ["PATH": root.path + "/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, errors: String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func install(_ root: URL, content: String = "helper", sha: String? = nil) throws -> Outcome {
        let source = root.appendingPathComponent("source it's")
        try content.write(to: source, atomically: true, encoding: .utf8)
        let plist = try HelperInstaller.plist(label: label, appIdentifier: "com.example.demo")
        return try run(HelperInstaller.installScript, [source.path, sha ?? digest(content), label, "anchor apple", plist,
                                                       root.path + "/tools", root.path + "/daemons"], in: root)
    }

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func files(_ root: URL, _ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path + "/" + folder)) ?? []).sorted()
    }

    private func installed(_ root: URL) throws -> String {
        try String(contentsOfFile: root.path + "/tools/" + label, encoding: .utf8)
    }

    @Test func installsUpdatesAndRemoves() throws {
        try withFolder { root in
            #expect(try install(root).status == 0)
            #expect(files(root, "tools") == [label])
            #expect(files(root, "daemons") == [label + ".plist"])
            #expect(HelperInstaller.installedVersion(label: label, in: root.path + "/daemons") == HelperInstaller.version)
            let mode = try FileManager.default.attributesOfItem(atPath: root.path + "/tools/" + label)[.posixPermissions] as? Int
            #expect(mode == 0o755)
            #expect(try install(root, content: "newer").status == 0)
            #expect(try installed(root) == "newer")
            #expect(try run(HelperInstaller.removeScript, [label, root.path + "/tools", root.path + "/daemons"], in: root).status == 0)
            #expect(files(root, "tools").isEmpty)
            #expect(files(root, "daemons").isEmpty)
        }
    }

    @Test func aSwappedOrUnsignedHelperIsRefusedAndTheOldOneStays() throws {
        try withFolder { root in
            #expect(try install(root).status == 0)
            let swapped = try install(root, content: "other", sha: digest("helper"))
            #expect(swapped.status == 1)
            #expect(swapped.errors.contains("changed"))
            FileManager.default.createFile(atPath: root.path + "/refuse-signature", contents: nil)
            let unsigned = try install(root, content: "other")
            #expect(unsigned.status == 1)
            #expect(unsigned.errors.contains("signature"))
            #expect(try installed(root) == "helper")
            #expect(files(root, "tools") == [label])
        }
    }

    @Test func aHelperMacOSDoesNotAcceptLeavesNothingBehind() throws {
        try withFolder { root in
            FileManager.default.createFile(atPath: root.path + "/refuse-bootstrap", contents: nil)
            let result = try install(root)
            #expect(result.status == 1)
            #expect(result.errors.contains("Bootstrap failed"))
            #expect(files(root, "tools").isEmpty)
            #expect(files(root, "daemons").isEmpty)
        }
    }

    @Test func aFolderThatIsALinkIsRefused() throws {
        try withFolder { root in
            try FileManager.default.createSymbolicLink(atPath: root.path + "/tools", withDestinationPath: root.path + "/bin")
            #expect(try install(root).status == 1)
            #expect(files(root, "bin") == ["codesign", "launchctl"])
        }
    }

    /// Fails when what the installed helper runs changed: raise `HelperInstaller.version`, then put
    /// the new digest here. Without the new version, users keep running the old script.
    @Test func theVersionFollowsWhatTheHelperRuns() {
        #expect(HelperInstaller.version == 3)
        let actual = digest(TunHelper.script + KillSwitch.rules(tunInterface: "utun100"))
        #expect(actual == "088705570489c0b716ddf934b6b58fcd51b985d9a99a894cbe11e52305616c42")
    }
}
