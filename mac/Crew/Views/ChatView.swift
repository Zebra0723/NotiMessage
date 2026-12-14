import SwiftUI
import UniformTypeIdentifiers

/// One row in the transcript: a time separator or a message with its run position.
private enum TranscriptItem: Identifiable {
    case separator(id: String, date: Date)
    case message(Message, first: Bool, last: Bool, receipt: String?)

    var id: String {
        switch self {
        case .separator(let id, _): return id
        case .message(let m, _, _, _): return m.id
        }
    }
}

enum Stamp {
    /// Sidebar-style: 9:41 · Yesterday · Monday · 12/11/26
    static func short(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: .now)).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// Transcript separator: "Today 9:41", "Yesterday 18:02", "Monday 08:15", "12 Dec 2026 at 09:00"
    static func separator(_ date: Date) -> AttributedString {
        let cal = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        let day: String
        if cal.isDateInToday(date) { day = "Today" }
        else if cal.isDateInYesterday(date) { day = "Yesterday" }
        else if let d = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: .now)).day, d < 7 {
            day = date.formatted(.dateTime.weekday(.wide))
        } else {
            day = date.formatted(date: .abbreviated, time: .omitted)
        }
        var a = AttributedString(day)
        a.font = .caption.weight(.semibold)
        var b = AttributedString(" " + time)
        b.font = .caption
        return a + b
    }
}

struct ChatView: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat

    @State private var attachments: [PendingAttachment] = []
    @State private var dropTargeted = false
    @State private var flashId: String?
    @State private var loadingOlder = false

    private var messages: [Message] { store.messages[chat.id] ?? [] }
    private var typingAgents: [Agent] {
        (store.typing[chat.id] ?? []).sorted().map { store.agent($0) }
    }

    private var title: String {
        chat.isDM ? store.agent(chat.members.first ?? "").name : chat.title
    }

    private var subtitle: String {
        if chat.isDM, let a = chat.members.first.map({ store.agent($0) }) {
            if !a.isUp { return "Down · \(a.statusReason ?? "unavailable")" }
            return a.job
        }
        let names = chat.members.map { store.agent($0).name }
        return names.isEmpty ? "No one yet" : names.joined(separator: ", ")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if store.hasMore[chat.id] == true {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .onAppear { loadOlder(proxy) }
                    } else if !messages.isEmpty {
                        header.padding(.bottom, 12)
                    }
                    ForEach(items) { item in
                        switch item {
                        case .separator(_, let date):
                            Text(Stamp.separator(date))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 14)
                                .padding(.bottom, 4)
                                .id(item.id)
                        case .message(let m, let first, let last, let receipt):
                            MessageRow(message: m, chat: chat, firstInRun: first, lastInRun: last,
                                       receipt: receipt, highlight: store.highlightTerm)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(Color.accentColor.opacity(flashId == m.id ? 0.16 : 0))
                                        .padding(.horizontal, -6)
                                )
                                .id(m.id)
                        }
                    }
                    ForEach(typingAgents) { a in
                        TypingIndicator(agent: a)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .animation(.snappy(duration: 0.2), value: typingAgents.map(\.id))
            }
            .defaultScrollAnchor(.bottom)
            .overlay {
                if messages.isEmpty && store.messages[chat.id] != nil { emptyState }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ComposerView(chat: chat, attachments: $attachments)
                    .background(.bar)
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: messages.last?.id) { _, _ in
                withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: typingAgents.count) { _, n in
                if n > 0 { withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            .onChange(of: store.scrollTarget) { _, target in
                guard let target, messages.contains(where: { $0.id == target }) else { return }
                withAnimation { proxy.scrollTo(target, anchor: .center) }
                flash(target)
                store.scrollTarget = nil
            }
            .task(id: chat.id) {
                // A result picked from search may arrive before this view exists.
                if let target = store.scrollTarget, messages.contains(where: { $0.id == target }) {
                    try? await Task.sleep(for: .milliseconds(150))
                    proxy.scrollTo(target, anchor: .center)
                    flash(target)
                    store.scrollTarget = nil
                }
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            PendingAttachment.load(from: providers) { attachments.append($0) }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(Label("Drop photos to add them", systemImage: "photo.on.rectangle.angled").font(.headline))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { store.showInspector.toggle() } label: {
                    Label("Details", systemImage: "info.circle")
                }
                .help("Show conversation details (⌘I)")
            }
        }
        .onDisappear { store.highlightTerm = nil }
    }

    // MARK: pieces

    private var header: some View {
        VStack(spacing: 6) {
            ChatAvatar(chat: chat, size: 56)
            Text(title).font(.headline)
            Text(chat.isDM ? "Direct messages with \(title)" : "Group · \(chat.members.count) agents")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(title, systemImage: chat.isDM ? "bubble.left.and.bubble.right" : "person.3")
        } description: {
            if chat.isDM {
                Text("Say hi. Everything you send here goes to \(title).")
            } else {
                Text("Agents only reply when you @mention them. Type @ to pick someone.")
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: logic

    private var items: [TranscriptItem] {
        var out: [TranscriptItem] = []
        let list = messages
        let lastMine = list.last(where: \.isMine)?.id
        for (i, m) in list.enumerated() {
            let prev = i > 0 ? list[i - 1] : nil
            let next = i + 1 < list.count ? list[i + 1] : nil
            let newBlock = prev.map { m.createdAt - $0.createdAt > 30 * 60 * 1000 } ?? true
            if newBlock { out.append(.separator(id: "sep-\(m.id)", date: m.date)) }
            let first = newBlock || !sameRun(prev, m)
            let nextNewBlock = next.map { $0.createdAt - m.createdAt > 30 * 60 * 1000 } ?? true
            let last = nextNewBlock || !sameRun(m, next)
            out.append(.message(m, first: first, last: last, receipt: m.id == lastMine ? receipt(for: m) : nil))
        }
        return out
    }

    private func sameRun(_ a: Message?, _ b: Message?) -> Bool {
        guard let a, let b else { return false }
        guard !a.isSystem, !b.isSystem, !a.isApproval, !b.isApproval else { return false }
        return a.sender == b.sender && b.createdAt - a.createdAt < 5 * 60 * 1000
    }

    private func receipt(for m: Message) -> String {
        let readers = m.readBy.filter { $0 != "me" }
        guard !readers.isEmpty else { return "Delivered" }
        if chat.isDM { return "Read" }
        return "Read by " + readers.map { store.agent($0).name }.joined(separator: ", ")
    }

    private func loadOlder(_ proxy: ScrollViewProxy) {
        guard !loadingOlder, let anchor = messages.first?.id else { return }
        loadingOlder = true
        Task {
            await store.loadOlder(chat.id)
            proxy.scrollTo(anchor, anchor: .top)
            loadingOlder = false
        }
    }

    private func flash(_ id: String) {
        withAnimation(.easeIn(duration: 0.15)) { flashId = id }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeOut(duration: 0.5)) { if flashId == id { flashId = nil } }
        }
    }
}
