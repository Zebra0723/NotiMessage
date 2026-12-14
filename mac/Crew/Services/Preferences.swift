import Foundation
import Observation
import Security

/// Stores the engine token in the login Keychain (never in UserDefaults).
enum Keychain {
    private static let service = "Crew"
    private static let account = "engine-token"

    static func readToken() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8) else { return "" }
        return token
    }

    static func saveToken(_ token: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !token.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrLabel as String] = "Crew engine token"
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// App preferences (UserDefaults) + the Keychain token.
@MainActor
@Observable
final class Preferences {
    private let defaults = UserDefaults.standard

    var serverURL: String { didSet { defaults.set(serverURL, forKey: "serverURL") } }
    var token: String { didSet { Keychain.saveToken(token) } }
    var soundsOn: Bool { didSet { defaults.set(soundsOn, forKey: "soundsOn") } }
    var notificationsOn: Bool { didSet { defaults.set(notificationsOn, forKey: "notificationsOn") } }
    var mutedAgents: Set<String> { didSet { defaults.set(Array(mutedAgents), forKey: "mutedAgents") } }
    var reactionSet: [String] { didSet { defaults.set(reactionSet, forKey: "reactionSet") } }
    var showMenuBarExtra: Bool { didSet { defaults.set(showMenuBarExtra, forKey: "showMenuBarExtra") } }

    static let defaultReactions = ["❤️", "👍", "👎", "😂", "‼️", "❓", "🔥", "🫡"]

    init() {
        serverURL = defaults.string(forKey: "serverURL") ?? "http://127.0.0.1:4747"
        token = Keychain.readToken()
        soundsOn = defaults.object(forKey: "soundsOn") as? Bool ?? true
        notificationsOn = defaults.object(forKey: "notificationsOn") as? Bool ?? true
        mutedAgents = Set(defaults.stringArray(forKey: "mutedAgents") ?? [])
        reactionSet = defaults.stringArray(forKey: "reactionSet") ?? Preferences.defaultReactions
        showMenuBarExtra = defaults.object(forKey: "showMenuBarExtra") as? Bool ?? true
    }

    var baseURL: URL? {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed),
              let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }

    func isMuted(_ agentId: String) -> Bool { mutedAgents.contains(agentId) }

    func setMuted(_ agentId: String, _ muted: Bool) {
        if muted { mutedAgents.insert(agentId) } else { mutedAgents.remove(agentId) }
    }
}
