import AppKit
import Foundation
import Observation
import SwiftUI

struct PendingAttachment: Identifiable, Hashable {
    let id = UUID()
    var data: Data
    var mime: String
    var filename: String
    var preview: NSImage?
}

/// All app state. Talks to the engine over REST + WebSocket.
@MainActor
@Observable
final class CrewStore {
    let prefs: Preferences

    var agents: [Agent] = []
    var chats: [Chat] = []
    var messages: [String: [Message]] = [:]
    var hasMore: [String: Bool] = [:]
    var typing: [String: Set<String>] = [:]
    var connection: ConnectionState = .disconnected
    var userName = "me"
    var demo = false
    var soundPresets: [String] = ChimeSynth.presets
    var lastError: String?

    // UI coordination
    var selectedChatId: String? { didSet { if let id = selectedChatId { openedChat(id) } } }
    var showNewChat = false
    var showQuickSwitcher = false
    var showInspector = false
    var searchRequest = 0
    var scrollTarget: String?
    /// Word to highlight in the open chat after picking a search result.
    var highlightTerm: String?
    var replyingTo: [String: Message] = [:]
    var drafts: [String: String] = [:]
    var appIsActive = true

    /// The engine bundled in Crew.app (used unless Settings points at a server).
    let engine = LocalEngine()

    private let socket = LiveSocket()
    private var loading: Set<String> = []
    private var started = false

    init(prefs: Preferences) {
        self.prefs = prefs
        socket.onEvent = { [weak self] ev in self?.handle(ev) }
        socket.onOpen = { [weak self] in Task { await self?.bootstrap() } }
        socket.onState = { [weak self] st in self?.connection = st }
        Notifier.shared.onOpenChat = { [weak self] id in self?.selectedChatId = id }
        Notifier.shared.onReply = { [weak self] chatId, agentId, text in self?.replyFromNotification(chatId: chatId, agentId: agentId, text: text) }
        Notifier.shared.shouldPresent = { [weak self] chatId in
            guard let self else { return true }
            return !(self.appIsActive && self.selectedChatId == chatId)
        }
    }

    var api: APIClient? {
        guard let base = prefs.baseURL, !prefs.token.isEmpty else { return nil }
        return APIClient(baseURL: base, token: prefs.token)
    }

    // MARK: lookups

    func agent(_ id: String) -> Agent {
        agents.first { $0.id == id } ?? Agent.placeholder(id)
    }

    func chat(_ id: String?) -> Chat? {
        guard let id else { return nil }
        return chats.first { $0.id == id }
    }

    var selectedChat: Chat? { chat(selectedChatId) }
    var host: Agent? { agents.first { $0.isHost } }
    var pinnedChats: [Chat] { sortedChats.filter(\.pinned) }
    var unpinnedChats: [Chat] { sortedChats.filter { !$0.pinned } }
    var sortedChats: [Chat] { chats.sorted { $0.updatedAt > $1.updatedAt } }
    var totalUnread: Int { chats.filter { !$0.muted }.reduce(0) { $0 + $1.unread } }

    var pendingApprovals: [Message] {
        messages.values.flatMap { $0 }.filter { $0.approval?.isPending == true }.sorted { $0.createdAt > $1.createdAt }
    }

    func dm(for agentId: String) -> Chat? { chats.first { $0.isDM && $0.members == [agentId] } }

    // MARK: connection

    /// Called once when the window first appears.
    func startUp() async {
        guard !started else { return }
        started = true
        if prefs.useBuiltInEngine {
            connection = .connecting
            await engine.start(prefs: prefs)
        }
        connect()
    }

    /// After switching engines or connecting Claude: (re)start the built-in engine if used, then reconnect.
    func restartEngine() async {
        socket.disconnect()
        if prefs.useBuiltInEngine {
            connection = .connecting
            await engine.restart(prefs: prefs)
        } else if engine.state != .stopped {
            await engine.stop()
        }
        connect()
    }

    func connect() {
        socket.disconnect()
        messages = [:]
        if prefs.useBuiltInEngine, case .failed(let why) = engine.state {
            connection = .failed(why)
            return
        }
        guard let base = prefs.baseURL else {
            connection = .failed("Set your server's address in Settings › General.")
            return
        }
        guard !prefs.token.isEmpty else {
            connection = .failed("Paste your server's token in Settings › General (run `crew token` on the server).")
            return
        }
        socket.connect(baseURL: base, token: prefs.token)
    }

    func bootstrap() async {
        guard let api else { return }
        do {
            let b: Bootstrap = try await api.get("/bootstrap")
            userName = b.userName
            demo = b.demo
            soundPresets = b.soundPresets
            setAgents(b.agents)
            chats = b.chats
            lastError = nil
            if selectedChatId == nil || chat(selectedChatId) == nil { selectedChatId = sortedChats.first?.id }
            for id in messages.keys { await loadMessages(id, reset: true) }
            if let id = selectedChatId, messages[id] == nil { await loadMessages(id, reset: true) }
            updateBadge()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func setAgents(_ list: [Agent]) {
        agents = list
        ChimeSynth.shared.renderFiles(for: list)
    }

    // MARK: events

    private func handle(_ ev: ServerEvent) {
        switch ev {
        case .message(let m):
            let isNew = !(messages[m.chatId]?.contains { $0.id == m.id } ?? false)
            upsert(m)
            if isNew { notifyIfNeeded(m) }
            if m.chatId == selectedChatId && appIsActive && !m.isMine { markRead(m.chatId) }
        case .messageUpdated(let m):
            upsert(m)
        case .typing(let chatId, let agentId, let on):
            var set = typing[chatId] ?? []
            if on { set.insert(agentId) } else { set.remove(agentId) }
            typing[chatId] = set
        case .chat(let c):
            if let i = chats.firstIndex(where: { $0.id == c.id }) { chats[i] = c } else { chats.append(c) }
            updateBadge()
        case .chatRemoved(let id):
            chats.removeAll { $0.id == id }
            messages[id] = nil
            if selectedChatId == id { selectedChatId = sortedChats.first?.id }
            updateBadge()
        case .agents(let list):
            setAgents(list)
        case .hello, .pong, .unknown:
            break
        }
    }

    private func upsert(_ m: Message) {
        guard messages[m.chatId] != nil else { return } // not loaded yet: it will come with the next load
        var list = messages[m.chatId]!
        if let i = list.firstIndex(where: { $0.id == m.id }) {
            list[i] = m
        } else {
            list.append(m)
            list.sort { $0.seq < $1.seq }
        }
        messages[m.chatId] = list
    }

    private func notifyIfNeeded(_ m: Message) {
        guard !m.isMine, prefs.notificationsOn, let chat = chat(m.chatId), !chat.muted else { return }
        guard m.sender != "system" || m.kind == "error" else { return }
        if m.kind == "system" { return } // joins, parts list updates, etc.
        let agent = agent(m.sender)
        if prefs.isMuted(agent.id) { return }
        if appIsActive && selectedChatId == m.chatId { return }
        Notifier.shared.post(chat: chat, message: m, agent: agent, withSound: prefs.soundsOn)
    }

    func updateBadge() {
        let n = totalUnread
        NSApp.dockTile.badgeLabel = n > 0 ? String(n) : nil
    }

    // MARK: messages

    func loadMessages(_ chatId: String, reset: Bool = false) async {
        guard let api, !loading.contains(chatId) else { return }
        loading.insert(chatId)
        defer { loading.remove(chatId) }
        do {
            let list: [Message] = try await api.get("/chats/\(chatId)/messages?limit=60")
            messages[chatId] = list
            hasMore[chatId] = list.count >= 60
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadOlder(_ chatId: String) async {
        guard let api, hasMore[chatId] == true, let first = messages[chatId]?.first, !loading.contains(chatId) else { return }
        loading.insert(chatId)
        defer { loading.remove(chatId) }
        do {
            let older: [Message] = try await api.get("/chats/\(chatId)/messages?limit=60&before=\(first.seq)")
            messages[chatId] = older + (messages[chatId] ?? [])
            hasMore[chatId] = older.count >= 60
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func openedChat(_ id: String) {
        if messages[id] == nil { Task { await loadMessages(id) } }
        markRead(id)
    }

    func markRead(_ chatId: String) {
        guard let api, let c = chat(chatId), c.unread > 0 else {
            Notifier.shared.clear(chatId: chatId)
            return
        }
        if let i = chats.firstIndex(where: { $0.id == chatId }) { chats[i].unread = 0 }
        updateBadge()
        Notifier.shared.clear(chatId: chatId)
        Task { try? await api.call("POST", "/chats/\(chatId)/read", json: [:]) }
    }

    func markAllRead() {
        for c in chats where c.unread > 0 { markRead(c.id) }
    }

    func send(chatId: String, text: String, attachments: [PendingAttachment]) async -> Bool {
        guard let api else { return false }
        do {
            var ids: [String] = []
            for a in attachments {
                let ref: AttachmentRef = try await api.upload("POST", "/attachments", data: a.data, mime: a.mime, filename: a.filename)
                ids.append(ref.id)
            }
            var body: [String: Any] = ["text": text, "attachments": ids]
            if let reply = replyingTo[chatId] { body["replyTo"] = reply.id }
            let m: Message = try await api.send("POST", "/chats/\(chatId)/messages", json: body)
            if messages[chatId] == nil { messages[chatId] = [] }
            upsert(m)
            replyingTo[chatId] = nil
            drafts[chatId] = nil
            return true
        } catch {
            lastError = "Couldn't send: \(error.localizedDescription)"
            return false
        }
    }

    private func replyFromNotification(chatId: String, agentId: String, text: String) {
        guard let c = chat(chatId) else { return }
        // Replying to an agent's notification in a group addresses that agent.
        var body = text
        if !c.isDM, agentId != "system", !text.contains("@") { body = "@\(agent(agentId).mentionHandle) \(text)" }
        Task { _ = await send(chatId: chatId, text: body, attachments: []) }
    }

    func toggleReaction(_ m: Message, _ emoji: String) {
        guard let api else { return }
        let on = !m.reactions.contains { $0.emoji == emoji && $0.sender == "me" }
        Task {
            do {
                let updated: Message = try await api.send(on ? "PUT" : "DELETE", "/messages/\(m.id)/reactions/\(APIClient.pathEscape(emoji))")
                upsert(updated)
            } catch { lastError = error.localizedDescription }
        }
    }

    func decide(_ approval: Approval, approve: Bool) async {
        guard let api else { return }
        do {
            let m: Message = try await api.send("POST", "/approvals/\(approval.id)/\(approve ? "approve" : "deny")")
            upsert(m)
        } catch {
            lastError = error.localizedDescription
            await loadMessages(approval.chatId, reset: true)
        }
    }

    func search(_ q: String, chatId: String?) async -> [Message] {
        guard let api, q.count >= 2 else { return [] }
        var path = "/search?q=\(APIClient.pathEscape(q))"
        if let chatId { path += "&chatId=\(chatId)" }
        return (try? await api.get(path)) ?? []
    }

    /// Jump to a message, loading older pages if needed.
    func reveal(_ m: Message) async {
        selectedChatId = m.chatId
        if messages[m.chatId] == nil { await loadMessages(m.chatId) }
        var guardCount = 0
        while !(messages[m.chatId]?.contains { $0.id == m.id } ?? true), hasMore[m.chatId] == true, guardCount < 20 {
            await loadOlder(m.chatId)
            guardCount += 1
        }
        scrollTarget = m.id
    }

    // MARK: chats

    @discardableResult
    func createChat(kind: String, title: String, members: [String]) async -> Chat? {
        guard let api else { return nil }
        do {
            let c: Chat = try await api.send("POST", "/chats", json: ["kind": kind, "title": title, "members": members])
            if !chats.contains(where: { $0.id == c.id }) { chats.append(c) }
            selectedChatId = c.id
            return c
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func openDM(_ agentId: String) async {
        if let c = dm(for: agentId) { selectedChatId = c.id } else { await createChat(kind: "dm", title: "", members: [agentId]) }
    }

    func updateChat(_ id: String, _ patch: [String: Any]) {
        guard let api else { return }
        Task {
            do {
                let c: Chat = try await api.send("PATCH", "/chats/\(id)", json: patch)
                if let i = chats.firstIndex(where: { $0.id == c.id }) { chats[i] = c }
            } catch { lastError = error.localizedDescription }
        }
    }

    func archiveChat(_ id: String) {
        guard let api else { return }
        Task {
            do {
                try await api.call("DELETE", "/chats/\(id)")
                chats.removeAll { $0.id == id }
                if selectedChatId == id { selectedChatId = sortedChats.first?.id }
            } catch { lastError = error.localizedDescription }
        }
    }

    func selectAdjacentChat(_ offset: Int) {
        let order = pinnedChats + unpinnedChats
        guard !order.isEmpty else { return }
        let i = order.firstIndex { $0.id == selectedChatId } ?? 0
        selectedChatId = order[(i + offset + order.count) % order.count].id
    }

    // MARK: agents

    func updateAgent(_ id: String, _ patch: [String: Any]) async throws {
        guard let api else { return }
        let a: Agent = try await api.send("PATCH", "/agents/\(id)", json: patch)
        if let i = agents.firstIndex(where: { $0.id == id }) { agents[i] = a }
        ChimeSynth.shared.renderFiles(for: agents)
    }

    func setAvatar(_ id: String, image: NSImage) async throws {
        guard let api, let png = image.squarePNG(side: 512) else { return }
        let a: Agent = try await api.upload("PUT", "/agents/\(id)/avatar", data: png, mime: "image/png")
        if let i = agents.firstIndex(where: { $0.id == id }) { agents[i] = a }
    }

    func clearAvatar(_ id: String) async throws {
        guard let api else { return }
        let a: Agent = try await api.send("DELETE", "/agents/\(id)/avatar")
        if let i = agents.firstIndex(where: { $0.id == id }) { agents[i] = a }
    }

    func createAgent(name: String, emoji: String) async throws -> Agent? {
        guard let api else { return nil }
        let a: Agent = try await api.send("POST", "/agents", json: [
            "name": name, "emoji": emoji, "job": "Describe \(name)'s one job.", "persona": "You are \(name).",
        ])
        agents.append(a)
        return a
    }

    func deleteAgent(_ id: String) async throws {
        guard let api else { return }
        try await api.call("DELETE", "/agents/\(id)")
        agents.removeAll { $0.id == id }
    }

    func notes(_ agentId: String) async -> String {
        guard let api else { return "" }
        return (try? await api.get("/agents/\(agentId)/notes", as: TextPayload.self).text) ?? ""
    }

    func saveNotes(_ agentId: String, _ text: String) async throws {
        try await api?.call("PUT", "/agents/\(agentId)/notes", json: ["text": text])
    }

    func memory() async -> String {
        guard let api else { return "" }
        return (try? await api.get("/memory", as: TextPayload.self).text) ?? ""
    }

    func saveMemory(_ text: String) async throws {
        try await api?.call("PUT", "/memory", json: ["text": text])
    }

    func usage(days: Int) async throws -> UsageReport? {
        guard let api else { return nil }
        return try await api.get("/usage?days=\(days)")
    }
}

extension NSImage {
    /// Center-cropped square PNG, for avatars.
    func squarePNG(side: CGFloat) -> Data? {
        guard let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let s = min(w, h)
        guard let cropped = cg.cropping(to: CGRect(x: (w - s) / 2, y: (h - s) / 2, width: s, height: s)) else { return nil }
        let out = Int(min(side, s))
        guard let ctx = CGContext(data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: out, height: out))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:])
    }

    /// Downscaled JPEG for chat photos (smaller uploads = fewer vision tokens).
    func chatJPEG(maxSide: CGFloat = 1600) -> Data? {
        guard let cg = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let scale = min(1, maxSide / max(w, h))
        let ow = Int(w * scale), oh = Int(h * scale)
        guard let ctx = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: ow, height: oh))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
