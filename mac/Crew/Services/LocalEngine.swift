import AppKit
import Foundation
import Observation

/// Runs the engine that ships inside Crew.app (Contents/Resources/crew-engine) while the app is open.
/// Its agents, memory, chats and .env live in ~/Library/Application Support/Crew.
@MainActor
@Observable
final class LocalEngine {
    enum State: Equatable {
        case stopped
        case starting
        case running
        case failed(String)
    }

    static let port = 4747
    static let baseURL = URL(string: "http://127.0.0.1:\(port)")!
    static var binary: URL? { Bundle.main.url(forResource: "crew-engine", withExtension: nil) }
    static var logURL: URL { SecretsFile.home.appendingPathComponent("data/engine.log") }
    static var pidURL: URL { SecretsFile.home.appendingPathComponent("data/engine.pid") }

    var state: State = .stopped
    /// Where the Claude Code CLI is, if it's installed.
    var claudePath: String?
    var claudeSearchDone = false

    private var process: Process?
    private var stopping = false

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.process?.terminate() }
        }
    }

    var isRunning: Bool { state == .running }

    func start(prefs: Preferences) async {
        guard process == nil, state != .starting else { return }
        guard let binary = Self.binary else {
            state = .failed("This copy of Crew has no built-in engine. Install Crew with the one-line installer, or use a server in Settings › General.")
            return
        }
        state = .starting
        prefs.ensureLocalToken()
        let api = APIClient(baseURL: Self.baseURL, token: prefs.localToken)

        // Something already on the port? Use it if it's ours (e.g. left over after a crash).
        if (try? await api.health()) != nil {
            do {
                let _: Bootstrap = try await api.get("/bootstrap")
                state = .running
            } catch {
                state = .failed("Another program is using port \(Self.port). If you started a Crew engine in Terminal, stop it (Ctrl-C), then click Restart Engine.")
            }
            return
        }

        if !claudeSearchDone { await findClaude() }

        let p = Process()
        p.executableURL = binary
        p.arguments = ["start"]
        p.currentDirectoryURL = SecretsFile.home
        var env = ProcessInfo.processInfo.environment
        env["CREW_HOME"] = SecretsFile.home.path
        env["CREW_HOST"] = "127.0.0.1"
        env["CREW_PORT"] = String(Self.port)
        env["CREW_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        env["CREW_DEMO"] = prefs.claudeToken.isEmpty ? "1" : "0"
        env["PATH"] = searchPath
        if let claudePath { env["CREW_CLAUDE_BIN"] = claudePath }
        if let first = NSFullUserName().split(separator: " ").first { env["CREW_USER_NAME"] = String(first) }
        p.environment = env

        let fm = FileManager.default
        try? fm.createDirectory(at: Self.logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: Self.logURL.path) { fm.createFile(atPath: Self.logURL.path, contents: nil) }
        if let log = try? FileHandle(forWritingTo: Self.logURL) {
            log.seekToEndOfFile()
            log.write(Data("\n--- \(Date()) Crew \(Bundle.main.version) starting the engine ---\n".utf8))
            p.standardOutput = log
            p.standardError = log
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in self?.exited(proc, code: code) }
        }
        do {
            try p.run()
        } catch {
            state = .failed("Couldn't start the engine: \(error.localizedDescription)")
            return
        }
        process = p

        for _ in 0..<60 {
            if (try? await api.health()) != nil {
                state = .running
                return
            }
            if process == nil { return } // it exited; exited() set the reason
            try? await Task.sleep(for: .milliseconds(250))
        }
        state = .failed("The engine didn't start within 15 seconds. Open the log for details.")
    }

    func stop() async {
        if let p = process {
            stopping = true
            p.terminate()
            for _ in 0..<40 where p.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            process = nil
            stopping = false
        } else if let text = try? String(contentsOf: Self.pidURL, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 {
            // An engine we didn't start (left over from before): ask it to stop.
            kill(pid, SIGTERM)
            for _ in 0..<40 {
                if kill(pid, 0) != 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        state = .stopped
    }

    func restart(prefs: Preferences) async {
        await stop()
        await start(prefs: prefs)
    }

    private func exited(_ p: Process, code: Int32) {
        guard p === process else { return }
        process = nil
        if stopping { return }
        let detail = Self.lastLogLines(3)
        state = .failed("The engine stopped (exit code \(code)).\(detail.isEmpty ? "" : " \(detail)")")
    }

    // MARK: Claude Code CLI

    /// PATH for the engine: GUI apps start with a bare PATH, so add the usual install places.
    var searchPath: String {
        let home = NSHomeDirectory()
        var dirs = ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        if let claudePath { dirs.insert((claudePath as NSString).deletingLastPathComponent, at: 0) }
        return dirs.joined(separator: ":")
    }

    func findClaude() async {
        let home = NSHomeDirectory()
        let candidates = ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            claudePath = hit
        } else {
            claudePath = await Task.detached { LocalEngine.askLoginShell() }.value
        }
        claudeSearchDone = true
    }

    /// `command -v claude` in a login shell finds installs under nvm or a custom npm prefix.
    nonisolated private static func askLoginShell() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v claude"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning {
            p.terminate()
            return nil
        }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let path = out.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return path.hasPrefix("/") ? path : nil
    }

    /// Opens Terminal running `claude setup-token`, which signs in and prints a long-lived token.
    func openTokenTerminal() {
        let claude = claudePath ?? "claude"
        let script = """
        #!/bin/bash
        export PATH="\(searchPath):$PATH"
        clear
        echo "Crew: getting a token for your Claude subscription."
        echo "Sign in in the browser that opens. When a token starting with sk-ant-oat appears below,"
        echo "copy it and paste it into Crew › Settings › General › Claude."
        echo
        '\(claude.replacingOccurrences(of: "'", with: "'\\''"))' setup-token
        echo
        echo "You can close this window now."
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Crew Claude sign-in.command")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            state = .failed("Couldn't open Terminal: \(error.localizedDescription)")
        }
    }

    // MARK: log

    static func lastLogLines(_ n: Int) -> String {
        guard let data = try? Data(contentsOf: logURL) else { return "" }
        let tail = String(decoding: data.suffix(4000), as: UTF8.self)
        return tail.split(separator: "\n").suffix(n).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}

extension Bundle {
    var version: String { infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }
}
