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
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var looksSecret: Bool {
        text.range(of: ComposerView.secretPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private var nobodyMentioned: Bool {
        !chat.isDM && !text.trimmingCharacters(in: .whitespaces).isEmpty && !text.contains("@")
    }

    private var hasAccessory: Bool {
        !suggestions.isEmpty || store.replyingTo[chat.id] != nil || !attachments.isEmpty || looksSecret || nobodyMentioned
    }

    /// The typed text's frame, in the conversation's coordinate space.
    @State private var textFrame: CGRect = .zero

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasAccessory {
                VStack(alignment: .leading, spacing: 8) {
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
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.leading, 44)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            GlassEffectContainer(spacing: 10) {
                HStack(alignment: .bottom, spacing: 10) {
                    plusButton
                    field
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .animation(.snappy(duration: 0.2), value: hasAccessory)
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

    private var plusButton: some View {
        Button { showImporter = true } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help("Add photos (or drag them into the chat)")
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 6) {
            TextField("Message", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .lineLimit(1...10)
                // Where the typed text sits, so a sent message can fly from here into its bubble.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChatSpace.name)) } action: { textFrame = $0 }
                .focused($focused)
                .padding(.vertical, 8)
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
            if canSend {
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.myBubble)
                        .frame(height: 34)
                }
                .buttonStyle(.plain)
                .help("Send (Return)")
                .transition(.scale(scale: 0.5).combined(with: .opacity))
            } else {
                Button(action: dictate) {
                    Image(systemName: "mic")
                        .font(.system(size: 14))
                        .frame(width: 22, height: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dictate")
                .transition(.opacity)
                Button { NSApp.orderFrontCharacterPalette(nil) } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 15))
                        .frame(width: 22, height: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Emoji & Symbols")
                .transition(.opacity)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: 34)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
        .animation(.snappy(duration: 0.18), value: canSend)
    }

    private func dictate() {
        focused = true
        DispatchQueue.main.async {
            NSApp.sendAction(Selector(("startDictation:")), to: nil, from: nil)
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

    /// The bubble appears at once and rises out of this field; the engine catches up behind it.
    /// If the send fails the bubble stays, marked Not Delivered, with Try Again.
    private func submit() {
        if let pick = suggestions[safe: suggestionIndex] {
            accept(pick)
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        let atts = attachments
        // Hand over the text and where it was before clearing the field, so the flying copy
        // appears in the same frame the field empties.
        store.send(chatId: chat.id, text: trimmed, attachments: atts, flyFrom: atts.isEmpty ? textFrame : nil)
        text = ""
        attachments = []
        focused = true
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
                    .background(i == suggestionIndex ? Color.myBubble.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func replyBar(_ m: Message) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.myBubble).frame(width: 3).clipShape(Capsule())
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
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
