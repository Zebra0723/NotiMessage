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

/// One row of @mention autocomplete: an agent in this chat, or @all.
private enum MentionSuggestion: Identifiable {
    case everyone
    case agent(Agent)

    var id: String {
        switch self {
        case .everyone: return "@all"
        case .agent(let a): return a.id
        }
    }
    var handle: String {
        switch self {
        case .everyone: return "all"
        case .agent(let a): return a.mentionHandle
        }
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

    /// Only people in this chat can be asked here, so only they are suggested, plus @all in a group.
    private var suggestions: [MentionSuggestion] {
        guard let q = mentionQuery?.lowercased() else { return [] }
        let agents = store.agents
            .filter { chat.members.contains($0.id) }
            .filter { q.isEmpty || $0.name.lowercased().hasPrefix(q) || $0.id.hasPrefix(q) }
            .sorted { $0.name < $1.name }
            .prefix(5)
            .map(MentionSuggestion.agent)
        let everyone = !chat.isDM && chat.members.count > 1 && (q.isEmpty || "all".hasPrefix(q) || "everyone".hasPrefix(q))
        // Typing "@a…" puts @all first; otherwise it comes after the names.
        if everyone && !q.isEmpty { return [.everyone] + agents }
        return agents + (everyone ? [MentionSuggestion.everyone] : [])
    }

    /// What the draft's @names say, read the way the engine reads them. A handle still being typed
    /// (the autocomplete is open) doesn't count yet.
    private var addressed: Addressed {
        var draft = text
        if mentionQuery != nil, let r = draft.range(of: "@[A-Za-z0-9_-]*$", options: .regularExpression) { draft = String(draft[..<r.lowerBound]) }
        let pattern = #/(?:^|[^\w@./])@([A-Za-z][A-Za-z0-9_-]{0,31})/#
        let key: (String) -> String = { $0.lowercased().replacingOccurrences(of: "[\\s_-]+", with: "", options: .regularExpression) }
        var out = Addressed()
        for m in draft.matches(of: pattern) {
            let handle = key(String(m.output.1).replacingOccurrences(of: "[-_]+$", with: "", options: .regularExpression))
            if handle == "all" || handle == "everyone" { out.all = true; continue }
            guard let a = store.agents.first(where: { key($0.id) == handle || key($0.name) == handle }) else { out.unknown = true; continue }
            if chat.members.contains(a.id) {
                if !out.members.contains(where: { $0.id == a.id }) { out.members.append(a) }
            } else if !out.outsiders.contains(where: { $0.id == a.id }) {
                out.outsiders.append(a)
            }
        }
        return out
    }

    /// Agents @mentioned in the draft who aren't in this chat (they won't see it).
    private var outsiders: [Agent] { addressed.outsiders }

    /// Who will answer if I send this now. The same rule as the engine's (route in crew.ts):
    /// @names, else the agent whose bubble I'm replying to, else whoever I'm talking to in this group.
    private var recipients: [Agent] {
        if chat.isDM { return chat.members.map { store.agent($0) } }
        let a = addressed
        if a.all { return chat.members.map { store.agent($0) }.filter(\.enabled) }
        if !a.members.isEmpty { return a.members }
        if a.any { return [] }
        if let r = store.replyingTo[chat.id], !r.isMine, chat.members.contains(r.sender) { return [store.agent(r.sender)] }
        return (chat.focus ?? []).filter { chat.members.contains($0) }.map { store.agent($0) }
    }

    private var placeholder: String {
        if chat.isDM { return "Message" }
        let r = recipients
        if r.isEmpty { return "Message · @mention someone to start" }
        if r.count > 1 && r.count == chat.members.count { return "Message everyone" }
        return "Message " + ComposerView.names(r.map(\.name))
    }

    static func names(_ names: [String]) -> String {
        names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + names.last! : (names.first ?? "")
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var looksSecret: Bool {
        text.range(of: ComposerView.secretPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A group message that nobody would answer: no @name and nobody picked to talk to.
    private var nobodyMentioned: Bool {
        !chat.isDM && !text.trimmingCharacters(in: .whitespaces).isEmpty && !addressed.any && recipients.isEmpty
    }

    private var hasAccessory: Bool {
        !suggestions.isEmpty || store.replyingTo[chat.id] != nil || !attachments.isEmpty || looksSecret || nobodyMentioned || !outsiders.isEmpty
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
                    } else if !outsiders.isEmpty {
                        outsidersNote
                    } else if nobodyMentioned {
                        Text("Nobody will answer this. Type @ to pick someone (they'll get your next messages too), or @all for everyone.")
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

    @State private var showTalkingTo = false

    /// Groups: a small picture of who's answering, at the start of the field. Click to change.
    private var talkingToButton: some View {
        let r = recipients
        return Button { showTalkingTo.toggle() } label: {
            Group {
                if r.isEmpty {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                } else if r.count == 1 {
                    AgentAvatar(agent: r[0], size: 22)
                } else {
                    ZStack {
                        AgentAvatar(agent: r[1], size: 17).offset(x: 4, y: -3)
                        AgentAvatar(agent: r[0], size: 17)
                            .overlay(Circle().stroke(Color(nsColor: .textBackgroundColor), lineWidth: 1.2))
                            .offset(x: -3, y: 3)
                    }
                }
            }
            .frame(width: 24, height: 34)
            .contentShape(Rectangle())
            .animation(.snappy(duration: 0.2), value: r.map(\.id))
        }
        .buttonStyle(.plain)
        .help(r.isEmpty ? "Choose who you're talking to" : "Talking to \(ComposerView.names(r.map(\.name))). Click to change.")
        .popover(isPresented: $showTalkingTo, arrowEdge: .top) { TalkingToPicker(chatId: chat.id) }
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if !chat.isDM { talkingToButton }
            TextField(placeholder, text: $text, axis: .vertical)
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
        .padding(.leading, chat.isDM ? 14 : 7)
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

    private func accept(_ pick: MentionSuggestion) {
        if let r = text.range(of: "@[A-Za-z0-9_-]*$", options: .regularExpression) {
            text.replaceSubrange(r, with: "@\(pick.handle) ")
        }
        suggestionIndex = 0
    }

    /// "Comet isn't in this group": they won't see the message unless I add them first.
    private var outsidersNote: some View {
        let names = outsiders.map(\.name)
        let list = ComposerView.names(names)
        let isAre = names.count > 1 ? "aren't" : "isn't"
        return HStack(spacing: 8) {
            Label("\(list) \(isAre) in this \(chat.isDM ? "conversation" : "group"), so this won't reach \(names.count > 1 ? "them" : list).",
                  systemImage: "person.crop.circle.badge.questionmark")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !chat.isDM {
                Button(names.count > 1 ? "Add Them" : "Add \(list)") {
                    store.updateChat(chat.id, ["members": chat.members + outsiders.map(\.id)])
                }
                .controlSize(.small)
                .help("Add to this group, so they can see your messages here")
            }
        }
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
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { i, pick in
                Button { accept(pick) } label: {
                    HStack(spacing: 8) {
                        switch pick {
                        case .agent(let agent):
                            AgentAvatar(agent: agent, size: 22, showStatus: true)
                            Text(agent.name).fontWeight(.medium)
                            Text("@\(agent.id)").foregroundStyle(.secondary)
                            Spacer()
                            Text(agent.job).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        case .everyone:
                            ChatAvatar(chat: chat, size: 22)
                            Text("Everyone").fontWeight(.medium)
                            Text("@all").foregroundStyle(.secondary)
                            Spacer()
                            Text("All \(chat.members.count) in this group").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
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

/// The @names in a draft, sorted the way the engine sorts them.
private struct Addressed {
    var members: [Agent] = []
    var outsiders: [Agent] = []
    var unknown = false
    var all = false
    /// Any @name at all, so the message won't fall back to whoever I'm talking to.
    var any: Bool { !members.isEmpty || !outsiders.isEmpty || unknown || all }
}

/// Who my messages without an @name go to in this group. Typing @someone changes it too.
private struct TalkingToPicker: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatId: String

    var body: some View {
        if let chat = store.chat(chatId) {
            let focus = (chat.focus ?? []).filter { chat.members.contains($0) }
            let everyone = chat.members.count > 1 && focus.count == chat.members.count
            VStack(alignment: .leading, spacing: 1) {
                Text("Messages without an @name go to")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    .padding(.bottom, 3)
                ForEach(chat.members, id: \.self) { id in
                    let a = store.agent(id)
                    PickerRow(title: a.name,
                              subtitle: a.isHost ? "Answers, or passes it to whoever's job it is" : a.job,
                              selected: !everyone && focus.contains(id)) {
                        AgentAvatar(agent: a, size: 24, showStatus: true)
                    } action: { choose(chat, [id]) }
                }
                Divider().padding(.vertical, 3)
                if chat.members.count > 1 {
                    PickerRow(title: "Everyone in this group", subtitle: "Same as starting with @all", selected: everyone) {
                        ChatAvatar(chat: chat, size: 24)
                    } action: { choose(chat, chat.members) }
                }
                PickerRow(title: "Nobody", subtitle: "Only people I @mention answer", selected: focus.isEmpty) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                } action: { choose(chat, []) }
            }
            .padding(6)
            .frame(width: 300)
        }
    }

    private func choose(_ chat: Chat, _ ids: [String]) {
        store.setFocus(chat.id, ids)
        dismiss()
    }
}

private struct PickerRow<Leading: View>: View {
    let title: String
    var subtitle: String?
    let selected: Bool
    @ViewBuilder let leading: () -> Leading
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                leading().frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.medium)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.myBubble)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
