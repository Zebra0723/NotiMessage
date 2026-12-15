import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension PendingAttachment {
    static func fromImage(_ img: NSImage, name: String) -> PendingAttachment? {
        guard let data = img.chatJPEG() else { return nil }
        let base = (name as NSString).deletingPathExtension
        return PendingAttachment(data: data, mime: "image/jpeg", filename: (base.isEmpty ? "photo" : base) + ".jpg", preview: img)
    }

    static func fromFile(_ url: URL) -> PendingAttachment? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let img = NSImage(contentsOf: url) else { return nil }
        return fromImage(img, name: url.lastPathComponent)
    }

    /// Handle images dropped from Finder, Photos, Safari…
    static func load(from providers: [NSItemProvider], into add: @escaping @MainActor (PendingAttachment) -> Void) -> Bool {
        var handled = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        if let a = PendingAttachment.fromFile(url) { add(a) }
                    }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                handled = true
                let name = p.suggestedName ?? "photo"
                _ = p.loadObject(ofClass: NSImage.self) { obj, _ in
                    guard let img = obj as? NSImage else { return }
                    Task { @MainActor in
                        if let a = PendingAttachment.fromImage(img, name: name) { add(a) }
                    }
                }
            }
        }
        return handled
    }
}

struct ComposerView: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat
    @Binding var attachments: [PendingAttachment]

    @State private var text = ""
    @State private var sending = false
    @State private var suggestionIndex = 0
    @State private var showImporter = false
    @FocusState private var focused: Bool

    private static let secretPattern = "(sk-ant-|sk-proj-|ghp_|github_pat_|xox[abp]-|AKIA[0-9A-Z]{12}|-----BEGIN [A-Z ]*PRIVATE KEY|tskey-|(password|passwd|api[_-]?key|secret)\\s*[=:])"

    private var mentionQuery: String? {
        guard let r = text.range(of: "(^|\\s)@[A-Za-z0-9_-]*$", options: .regularExpression) else { return nil }
        let token = text[r].trimmingCharacters(in: .whitespacesAndNewlines)
        return String(token.dropFirst())
    }

    private var suggestions: [Agent] {
        guard let q = mentionQuery?.lowercased() else { return [] }
        let pool = chat.isDM ? store.agents.filter { chat.members.contains($0.id) } : store.agents
        let rank: (Agent) -> Int = { chat.members.contains($0.id) ? 0 : 1 }
        return Array(pool
            .filter { q.isEmpty || $0.name.lowercased().hasPrefix(q) || $0.id.hasPrefix(q) }
            .sorted { (rank($0), $0.name) < (rank($1), $1.name) }
            .prefix(6))
    }

    private var canSend: Bool {
        !sending && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    private var placeholder: String {
        chat.isDM ? "Message \(store.agent(chat.members.first ?? "").name)" : "Message \(chat.title)"
    }

    private var looksSecret: Bool {
        text.range(of: ComposerView.secretPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private var nobodyMentioned: Bool {
        !chat.isDM && !text.trimmingCharacters(in: .whitespaces).isEmpty && !text.contains("@")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !suggestions.isEmpty { suggestionList }
            if let reply = store.replyingTo[chat.id] { replyBar(reply) }
            if !attachments.isEmpty { attachmentStrip }
            if looksSecret {
                Label("This looks like a secret. Crew will redact it, but it's safer not to paste secrets into chats.", systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemOrange))
            } else if nobodyMentioned {
                Text("Nobody is @mentioned, so nobody will reply. Type @ to pick someone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { showImporter = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Add photos (or drag them into the chat)")

                HStack(alignment: .bottom, spacing: 6) {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...10)
                        .focused($focused)
                        .padding(.vertical, 5)
                        .onSubmit(submit)
                        .onKeyPress(.upArrow) { move(-1) }
                        .onKeyPress(.downArrow) { move(1) }
                        .onKeyPress(.tab) {
                            guard let first = suggestions[safe: suggestionIndex] else { return .ignored }
                            accept(first)
                            return .handled
                        }
                        .onKeyPress(.escape) {
                            if mentionQuery != nil { text += " "; return .handled }
                            if store.replyingTo[chat.id] != nil { store.replyingTo[chat.id] = nil; return .handled }
                            return .ignored
                        }
                    Button { NSApp.orderFrontCharacterPalette(nil) } label: {
                        Image(systemName: "face.smiling").font(.system(size: 15))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
                    .help("Emoji & Symbols")
                    if canSend {
                        Button(action: submit) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(Color.myBubble)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 2)
                        .help("Send (Return)")
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.primary.opacity(0.14)))
                .animation(.snappy(duration: 0.15), value: canSend)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onAppear {
            text = store.drafts[chat.id] ?? ""
            focused = true
        }
        .onChange(of: text) { _, new in
            store.drafts[chat.id] = new
            suggestionIndex = 0
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for url in urls { if let a = PendingAttachment.fromFile(url) { attachments.append(a) } }
            }
        }
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard !suggestions.isEmpty else { return .ignored }
        suggestionIndex = max(0, min(suggestions.count - 1, suggestionIndex + delta))
        return .handled
    }

    private func accept(_ agent: Agent) {
        if let r = text.range(of: "@[A-Za-z0-9_-]*$", options: .regularExpression) {
            text.replaceSubrange(r, with: "@\(agent.mentionHandle) ")
        }
        suggestionIndex = 0
    }

    private func submit() {
        if let pick = suggestions[safe: suggestionIndex] {
            accept(pick)
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        sending = true
        let draft = text
        let atts = attachments
        text = ""
        attachments = []
        Task {
            let ok = await store.send(chatId: chat.id, text: trimmed, attachments: atts)
            if !ok {
                text = draft
                attachments = atts
            }
            sending = false
            focused = true
        }
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { i, agent in
                Button { accept(agent) } label: {
                    HStack(spacing: 8) {
                        AgentAvatar(agent: agent, size: 22, showStatus: true)
                        Text(agent.name).fontWeight(.medium)
                        Text("@\(agent.id)").foregroundStyle(.secondary)
                        if !chat.members.contains(agent.id) {
                            Text("not in chat").font(.caption).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Text(agent.job).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(i == suggestionIndex ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .frame(maxWidth: 480)
    }

    private func replyBar(_ m: Message) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.accentColor).frame(width: 3).clipShape(Capsule())
            VStack(alignment: .leading, spacing: 1) {
                Text("Replying to \(m.isMine ? "yourself" : store.agent(m.sender).name)").font(.caption.weight(.semibold))
                Text(m.preview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { store.replyingTo[chat.id] = nil } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Cancel reply (Esc)")
        }
        .frame(height: 32)
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { a in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let img = a.preview {
                                Image(nsImage: img).resizable().scaledToFill()
                            } else {
                                Image(systemName: "photo").font(.title)
                            }
                        }
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Button { attachments.removeAll { $0.id == a.id } } label: {
                            Image(systemName: "xmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .buttonStyle(.plain)
                        .padding(3)
                    }
                }
            }
        }
        .frame(height: 66)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
