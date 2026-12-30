import Foundation
import V2MacCore

/// Spec 9.9. Sets the system proxy without root: macOS lets an administrator's own processes change
/// it through `networksetup`. A small shell runs beside the app and takes one line per request, a
/// port or `off`, on standard input. The pipe closes when the app quits or crashes, and the shell
/// then restores the proxies, so the Mac is never left pointing at a closed port.
@MainActor
final class UserProxyAgent {
    enum Reply: Sendable, Equatable {
        case set
        /// macOS refused: a standard account, or a Mac that asks for a password for such settings.
        case denied
        case protectedSettings, changed
        case failed
    }

    private let path: String
    private let timeout: Duration
    private var process: Process?
    private var input: FileHandle?
    /// A replacement shell can recover the snapshot if its predecessor was killed.
    private let sessionID = UUID().uuidString
    private var lastPort: Int?
    private var sent = 0
    private var answered = 0
    private var buffer = ""
    private var waiters: [Int: CheckedContinuation<Reply, Never>] = [:]

    /// `path` is the shell's PATH; tests put a made-up `networksetup` first in it.
    init(path: String = "/usr/bin:/bin:/usr/sbin:/sbin", timeout: Duration = .seconds(20)) {
        self.path = path
        self.timeout = timeout
    }

    func set(port: Int) async -> Reply {
        guard (1024...65535).contains(port), send("\(port)") else { return .failed }
        let request = sent
        let limit = Task { [timeout] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { finish(request, .failed) }
        }
        let reply = await withCheckedContinuation { waiters[request] = $0 }
        limit.cancel()
        if reply == .set { lastPort = port }
        return reply
    }

    /// Written at once, so requests reach the shell in the order they were made.
    func clear() {
        guard process != nil || lastPort != nil else { return }
        _ = send("off")
        lastPort = nil
    }

    /// Restores the proxies and waits for it; used on quit.
    func stop() async {
        if process == nil, lastPort != nil { clear() }
        guard let process else { return }
        try? input?.close()
        input = nil
        lastPort = nil
        let deadline = ContinuousClock.now + .seconds(8)
        while process.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private func send(_ line: String) -> Bool {
        if process?.isRunning != true || input == nil { guard start() else { return false } }
        do { try input?.write(contentsOf: Data((line + "\n").utf8)) } catch { return false }
        sent += 1
        return true
    }

    private func start() -> Bool {
        ended(process)
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", SystemProxy.agentScript, "v2mac-proxy", sessionID]
        process.environment = ["PATH": path, "LC_ALL": "C"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // A write to a shell that was killed must fail, not end the app; and no other child may
        // hold the pipe open after a crash.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        stdout.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let process, process === self.process else { return }
                    if data.isEmpty { self.ended(process) } else { self.receive(data) }
                }
            }
        }
        do { try process.run() } catch { return false }
        self.process = process
        input = stdin.fileHandleForWriting
        return true
    }

    private func receive(_ data: Data) {
        buffer += String(decoding: data, as: UTF8.self)
        while let end = buffer.firstIndex(of: "\n") {
            let line = buffer[..<end]
            answered += 1
            switch line {
            case "set": finish(answered, .set)
            case "changed": finish(answered, .changed)
            case "protected": finish(answered, .protectedSettings)
            case "denied": finish(answered, .denied)
            default: finish(answered, .failed)
            }
            buffer.removeSubrange(...end)
        }
    }

    private func finish(_ request: Int, _ reply: Reply) {
        waiters.removeValue(forKey: request)?.resume(returning: reply)
    }

    private func ended(_ old: Process?) {
        guard old === process else { return }
        process = nil
        input = nil
        buffer = ""
        answered = sent
        for request in waiters.keys { finish(request, .failed) }
    }
}
