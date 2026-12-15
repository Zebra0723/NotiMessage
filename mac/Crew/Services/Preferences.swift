import Foundation
import Observation
import Security

/// Tokens live in ~/Library/Application Support/Crew/.env (mode 600), the same file the built-in
/// engine reads. A file rather than the Keychain: Crew is ad-hoc signed, so the Keychain would ask
/// for your password again after every update.
enum SecretsFile {
    static var home: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Crew", isDirectory: true)
    }

    static var url: URL { home.appendingPathComponent(".env") }

    static func read() -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            guard let pair = parse(raw) else { continue }
            out[pair.key] = pair.value
        }
        return out
    }

    /// Set or remove (nil) keys, keeping every other line. Written with mode 600.
    static func set(_ updates: [String: String?]) {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var seen = Set<String>()
        var lines: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            if let pair = parse(raw), let update = updates[pair.key] {
                seen.insert(pair.key)
                if let value = update { lines.append("\(pair.key)=\(value)") }
                continue
            }
            lines.append(raw)
        }
        while lines.last == "" { lines.removeLast() }
        for (key, value) in updates.sorted(by: { $0.key < $1.key }) where !seen.contains(key) {
            if let value { lines.append("\(key)=\(value)") }
        }
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        if FileManager.default.fileExists(atPath: url.path) {
            try? data.write(to: url, options: .atomic)
        } else {
            FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func parse(_ raw: String) -> (key: String, value: String)? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { return nil }
        var key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
        if key.hasPrefix("export ") { key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard !key.isEmpty else { return nil }
        var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        if value.count >= 2, (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
            value = String(value.dropFirst().dropLast())
        }
        return (key, value)
    }

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// App preferences (UserDefaults) and tokens (SecretsFile).
@MainActor
@Observable
final class Preferences {
    private let defaults = UserDefaults.standard

    /// Run the engine bundled inside Crew.app (default), or connect to one on a server.
    var useBuiltInEngine: Bool { didSet { defaults.set(useBuiltInEngine, forKey: "useBuiltInEngine") } }
    var serverURL: String { didSet { defaults.set(serverURL, forKey: "serverURL") } }
    var remoteToken: String { didSet { SecretsFile.set(["CREW_REMOTE_TOKEN": remoteToken.isEmpty ? nil : remoteToken]) } }
    /// Your Claude subscription token (from `claude setup-token`). Empty = demo mode.
    var claudeToken: String { didSet { SecretsFile.set(["CLAUDE_CODE_OAUTH_TOKEN": claudeToken.isEmpty ? nil : claudeToken]) } }
    private(set) var localToken: String

    var soundsOn: Bool { didSet { defaults.set(soundsOn, forKey: "soundsOn") } }
    var notificationsOn: Bool { didSet { defaults.set(notificationsOn, forKey: "notificationsOn") } }
    var mutedAgents: Set<String> { didSet { defaults.set(Array(mutedAgents), forKey: "mutedAgents") } }
    var reactionSet: [String] { didSet { defaults.set(reactionSet, forKey: "reactionSet") } }
    var showMenuBarExtra: Bool { didSet { defaults.set(showMenuBarExtra, forKey: "showMenuBarExtra") } }
    /// Fetch a title and picture for links in messages (like Messages does).
    var linkPreviews: Bool { didSet { defaults.set(linkPreviews, forKey: "linkPreviews") } }

    static let defaultReactions = ["❤️", "👍", "👎", "😂", "‼️", "❓", "🔥", "🫡"]

    init() {
        let secrets = SecretsFile.read()
        useBuiltInEngine = defaults.object(forKey: "useBuiltInEngine") as? Bool ?? true
        serverURL = defaults.string(forKey: "serverURL") ?? ""
        remoteToken = secrets["CREW_REMOTE_TOKEN"] ?? ""
        claudeToken = secrets["CLAUDE_CODE_OAUTH_TOKEN"] ?? ""
        localToken = secrets["CREW_TOKEN"] ?? ""
        soundsOn = defaults.object(forKey: "soundsOn") as? Bool ?? true
        notificationsOn = defaults.object(forKey: "notificationsOn") as? Bool ?? true
        mutedAgents = Set(defaults.stringArray(forKey: "mutedAgents") ?? [])
        reactionSet = defaults.stringArray(forKey: "reactionSet") ?? Preferences.defaultReactions
        showMenuBarExtra = defaults.object(forKey: "showMenuBarExtra") as? Bool ?? true
        linkPreviews = defaults.object(forKey: "linkPreviews") as? Bool ?? true
    }

    /// The token the app sends to whichever engine it talks to.
    var token: String { useBuiltInEngine ? localToken : remoteToken }

    var baseURL: URL? {
        if useBuiltInEngine { return LocalEngine.baseURL }
        return Preferences.parseURL(serverURL)
    }

    static func parseURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed),
              let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }

    /// Re-read the file (the engine or `crew-engine token --rotate` may have changed it).
    func reloadSecrets() {
        let s = SecretsFile.read()
        localToken = s["CREW_TOKEN"] ?? ""
    }

    /// Make sure the built-in engine and the app share a token before the engine starts.
    func ensureLocalToken() {
        reloadSecrets()
        if localToken.isEmpty {
            localToken = SecretsFile.randomToken()
            SecretsFile.set(["CREW_TOKEN": localToken])
        }
    }

    static func looksLikeClaudeToken(_ s: String) -> Bool {
        s.range(of: "^sk-ant-oat[0-9]*-[A-Za-z0-9_-]{20,}$", options: .regularExpression) != nil
    }

    func isMuted(_ agentId: String) -> Bool { mutedAgents.contains(agentId) }

    func setMuted(_ agentId: String, _ muted: Bool) {
        if muted { mutedAgents.insert(agentId) } else { mutedAgents.remove(agentId) }
    }
}
