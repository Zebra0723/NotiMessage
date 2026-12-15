import Foundation
import SwiftUI

// MARK: - JSON value (agent settings, message meta, approval params)

enum JSONValue: Codable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .number(let n): return n.rounded() == n ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }

    /// Plain value for JSONSerialization when sending patches.
    var any: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .array(let a): return a.map(\.any)
        case .object(let o): return o.mapValues(\.any)
        case .null: return NSNull()
        }
    }

    var display: String {
        switch self {
        case .string(let s): return s
        case .array(let a): return a.map(\.display).joined(separator: ", ")
        case .object(let o): return o.map { "\($0.key): \($0.value.display)" }.sorted().joined(separator: ", ")
        case .null: return "—"
        default: return stringValue ?? ""
        }
    }
}

// MARK: - Agents

struct Escalation: Codable, Hashable {
    var upgradeOn: [String]
    var honourEscalate: Bool
}

struct Agent: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var emoji: String
    var color: String
    var sound: String
    var hasAvatar: Bool
    var avatarVersion: Double
    var job: String
    var turf: [String]
    var role: String
    var model: String
    var maxModel: String
    var effort: String
    var maxTurns: Int
    var tools: [String]
    var actions: [String]
    var context: [String]
    var vision: Bool
    var escalation: Escalation
    var enabled: Bool
    var settings: [String: JSONValue]
    var persona: String
    var status: String
    var statusReason: String?
    var warnings: [String]
    /// "cometai" when this agent (the host) answers through the user's CometAI server.
    var brain: String?

    var isUp: Bool { status == "up" }
    var usesCometAI: Bool { brain == "cometai" }
    var isHost: Bool { role == "host" }
    var tint: Color { Color(hex: color) ?? .gray }

    /// Handle to insert for an @mention (names with spaces fall back to the id).
    var mentionHandle: String {
        name.range(of: "^[A-Za-z][A-Za-z0-9_-]*$", options: .regularExpression) != nil ? name : id
    }

    static func placeholder(_ id: String) -> Agent {
        Agent(id: id, name: id == "system" ? "Crew" : id.capitalized, emoji: id == "system" ? "✳️" : "🤖", color: "#8E8E93", sound: "ping",
              hasAvatar: false, avatarVersion: 0, job: "", turf: [], role: "agent", model: "haiku", maxModel: "sonnet",
              effort: "low", maxTurns: 1, tools: [], actions: [], context: [], vision: false,
              escalation: Escalation(upgradeOn: [], honourEscalate: true), enabled: true, settings: [:], persona: "",
              status: "up", statusReason: nil, warnings: [])
    }
}

// MARK: - Chats & messages

struct AttachmentRef: Codable, Hashable, Identifiable {
    var id: String
    var filename: String
    var mime: String
    var size: Int
    var isImage: Bool { mime.hasPrefix("image/") }
}

struct Reaction: Codable, Hashable {
    var emoji: String
    var sender: String
}

struct Approval: Codable, Hashable, Identifiable {
    var id: String
    var chatId: String
    var messageId: String
    var agentId: String
    var action: String
    var params: [String: JSONValue]
    var summary: String
    var status: String
    var result: String?
    var createdAt: Double
    var decidedAt: Double?

    var isPending: Bool { status == "pending" }
}

struct Message: Codable, Identifiable, Hashable {
    var seq: Int
    var id: String
    var chatId: String
    var sender: String
    var kind: String
    var text: String
    var replyTo: String?
    var attachments: [AttachmentRef]
    var mentions: [String]
    var meta: [String: JSONValue]
    var readBy: [String]
    var createdAt: Double
    var reactions: [Reaction]
    var approval: Approval?
    /// Only on my own bubbles before the engine has them: "sending" or "failed". Never sent by the engine.
    var localState: String?

    var date: Date { Date(timeIntervalSince1970: createdAt / 1000) }
    var isMine: Bool { sender == "me" }
    var isSystem: Bool { kind == "system" || kind == "error" }
    var isApproval: Bool { kind == "approval" }

    /// Plain one-line preview for the sidebar and notifications.
    var preview: String {
        if isApproval { return "Needs approval: \(approval?.summary ?? text)" }
        var t = text
            .replacingOccurrences(of: "```[a-z]*", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[*_`#>]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if t.isEmpty, let a = attachments.first { t = a.isImage ? "📷 Photo" : "📎 \(a.filename)" }
        return t
    }
}

struct Chat: Codable, Identifiable, Hashable {
    var id: String
    var kind: String
    var title: String
    var members: [String]
    var pinned: Bool
    var muted: Bool
    var archived: Bool
    var lastReadSeq: Int
    /// A group's own photo (a file name that changes with every new photo), or nil.
    var photo: String?
    /// Who I'm talking to in a group: my messages without an @name go to them (nobody if empty).
    var focus: [String]?
    var createdAt: Double
    var updatedAt: Double
    var unread: Int
    var lastMessage: Message?

    var isDM: Bool { kind == "dm" }
    /// Where the group's photo is served. The file name doubles as the cache key.
    var photoPath: String? { photo.map { Chat.photoPath(id, $0) } }
    static func photoPath(_ id: String, _ photo: String) -> String { "/chats/\(id)/photo?v=\(APIClient.pathEscape(photo))" }
    var updatedDate: Date { Date(timeIntervalSince1970: updatedAt / 1000) }
}

// MARK: - API payloads

struct Bootstrap: Decodable {
    var version: String
    var userName: String
    var demo: Bool
    var agents: [Agent]
    var chats: [Chat]
    var pendingApprovals: [Approval]
    var soundPresets: [String]
    var cometai: CometAIStatus?
}

/// The bridge to the user's own CometAI server. The secret is never sent back by the engine.
struct CometAIStatus: Decodable, Hashable {
    var connected: Bool
    var url: String
    var handle: String
    var secretSet: Bool
}

struct CometAITestResult: Decodable, Hashable {
    var ok: Bool
    var reachable: Bool
    var authOk: Bool
    var relays: Int?
    var error: String?
}

struct AgentUsage: Decodable, Identifiable, Hashable {
    var agentId: String
    var requests: Int
    var failures: Int
    var escalations: Int
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var costUsd: Double
    var byTier: [String: Int]
    var id: String { agentId }
    var totalTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
}

struct UsageTotal: Decodable, Hashable {
    var requests: Int
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    var costUsd: Double
}

struct DailyUsage: Decodable, Identifiable, Hashable {
    var day: String
    var agentId: String
    var tokens: Int
    var requests: Int
    var id: String { day + agentId }
}

struct UsageReport: Decodable {
    var days: Int
    var agents: [AgentUsage]
    var total: UsageTotal
    var daily: [DailyUsage]
}

struct TextPayload: Decodable { var text: String }

// MARK: - Live events

enum ServerEvent: Decodable {
    case hello
    case pong
    case message(Message)
    case messageUpdated(Message)
    case typing(chatId: String, agentId: String, typing: Bool)
    case chat(Chat)
    case chatRemoved(String)
    case agents([Agent])
    case unknown

    private enum Keys: String, CodingKey { case type, message, chatId, agentId, typing, chat, agents }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "hello": self = .hello
        case "pong": self = .pong
        case "message": self = .message(try c.decode(Message.self, forKey: .message))
        case "message_updated": self = .messageUpdated(try c.decode(Message.self, forKey: .message))
        case "typing":
            self = .typing(chatId: try c.decode(String.self, forKey: .chatId),
                           agentId: try c.decode(String.self, forKey: .agentId),
                           typing: try c.decode(Bool.self, forKey: .typing))
        case "chat": self = .chat(try c.decode(Chat.self, forKey: .chat))
        case "chat_removed": self = .chatRemoved(try c.decode(String.self, forKey: .chatId))
        case "agents": self = .agents(try c.decode([Agent].self, forKey: .agents))
        default: self = .unknown
        }
    }
}

// MARK: - Helpers

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255,
                  opacity: 1)
    }

    /// #RRGGBB for saving a ColorPicker choice back to the agent file.
    var hexString: String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.gray
        let r = Int((ns.redComponent * 255).rounded())
        let g = Int((ns.greenComponent * 255).rounded())
        let b = Int((ns.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
