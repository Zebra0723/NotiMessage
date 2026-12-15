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

    /// Transcript separator, as in Messages: "**Today** 9:41", "**Sunday** 16:38", "**12 Dec 2026** at 09:00"
    static func separator(_ date: Date) -> AttributedString {
        let cal = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        let day: String
        var joiner = " "
        if cal.isDateInToday(date) { day = "Today" }
        else if cal.isDateInYesterday(date) { day = "Yesterday" }
        else if let d = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: .now)).day, d < 7 {
            day = date.formatted(.dateTime.weekday(.wide))
        } else {
            day = date.formatted(date: .abbreviated, time: .omitted)
            joiner = " at "
        }
        var a = AttributedString(day)
        a.font = .system(size: 11, weight: .semibold)
        var b = AttributedString(joiner + time)
        b.font = .system(size: 11)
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
    /// Starts at the newest message. While it stays pinned to the bottom edge (you haven't scrolled up),
    /// new messages keep it there.
    @State private var position = ScrollPosition(edge: .bottom)
    /// Whether the end of the transcript is on screen. Replies and typing dots bring the transcript
    /// along only while you're reading the newest messages, never after you've scrolled up to read.
    @State private var endVisible = true
    @State private var pin = ResizePin()

    private var messages: [Message] { store.messages[chat.id] ?? [] }
    private var typingAgents: [Agent] {
        (store.typing[chat.id] ?? []).sorted().map { store.agent($0) }
    }

    /// Reading the newest messages: the end of the transcript is on screen, or you've never scrolled.
    private var following: Bool { endVisible || !position.isPositionedByUser }

    /// The transcript changed width (the details panel opened or closed, or the window was resized), so
    /// bubbles re-wrap and it gets taller or shorter. If you were reading the newest messages, keep them
    /// in view through the whole resize, instead of letting the last bubble slide under the compose field.
    private func widthChanged(to width: CGFloat, _ proxy: ScrollViewProxy) {
        defer { pin.width = width }
        guard pin.width > 0, abs(width - pin.width) >= 1 else { return }
        // The re-wrap can push the end off screen a moment before this runs, so "just now" counts.
        let wasFollowing = following || Date.now.timeIntervalSince(pin.endLeftAt) < 0.25
        guard pin.task != nil || wasFollowing else { return }
        DebugLog.write("width \(Int(pin.width)) -> \(Int(width)), keeping the end in view")
        pin.task?.cancel()
        proxy.scrollTo(ChatSpace.bottom, anchor: .bottom)
        pin.task = Task { @MainActor in
            // Once more after the last width change, when every row has its final height.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            proxy.scrollTo(ChatSpace.bottom, anchor: .bottom)
            pin.task = nil
        }
    }

    /// Brings the end of the transcript into view, after the row that just went in has its size.
    private func follow(_ proxy: ScrollViewProxy) {
        Task { @MainActor in
            withAnimation(.bubbleReceive) { position.scrollTo(edge: .bottom) }
            // If the scroll view didn't move (it can ignore an edge it thinks it's already at),
            // go by the marker under the last message instead.
            try? await Task.sleep(for: .milliseconds(450))
            if !endVisible {
                DebugLog.write("follow: edge scroll missed, scrolling to the end marker")
                withAnimation(.bubbleReceive) { proxy.scrollTo(ChatSpace.bottom, anchor: .bottom) }
            }
        }
    }

    private var title: String {
        chat.isDM ? store.agent(chat.members.first ?? "").name : chat.title
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // A plain VStack, not a lazy one: messages load 60 at a time, and exact row heights keep the
                // transcript from jumping while a bubble animates in (a lazy stack re-estimates the rows above).
                VStack(spacing: 2) {
                    if store.hasMore[chat.id] == true {
                        // Lazy on its own, so it only "appears" (and loads older messages) when scrolled to.
                        LazyVStack {
                            ProgressView()
                                .controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .onAppear { loadOlder() }
                        }
                    }
                    ForEach(items) { item in
                        switch item {
                        case .separator(_, let date):
                            Text(Stamp.separator(date))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 16)
                                .padding(.bottom, 2)
                                .id(item.id)
                                .transition(.opacity)
                        case .message(let m, let first, let last, let receipt):
                            MessageRow(message: m, chat: chat, firstInRun: first, lastInRun: last,
                                       receipt: receipt, highlight: store.highlightTerm)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(Color.myBubble.opacity(flashId == m.id ? 0.14 : 0))
                                        .padding(.horizontal, -6)
                                )
                                .id(m.id)
                                // One flying in from the compose field brings its own animation.
                                .transition(store.flight?.messageId == m.id ? .identity : .bubble(mine: m.isMine))
                        }
                    }
                    ForEach(typingAgents) { a in
                        TypingIndicator(agent: a, showAvatar: !chat.isDM)
                            .padding(.top, 8)
                            .transition(.bubble(mine: false))
                    }
                    Color.clear.frame(height: 1).id(ChatSpace.bottom)
                        .onScrollVisibilityChange(threshold: 0.01) { visible in
                            DebugLog.write("end visible \(visible)")
                            if endVisible && !visible { pin.endLeftAt = .now }
                            endVisible = visible
                        }
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .animation(.bubbleReceive, value: typingAgents.map(\.id))
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { widthChanged(to: $0, proxy) }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .background(Color.transcript)
            .overlay {
                if messages.isEmpty && store.messages[chat.id] != nil { emptyState }
            }
            .safeAreaBar(edge: .top, spacing: 0) {
                ChatHeader(chat: chat)
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                ComposerView(chat: chat, attachments: $attachments)
            }
            .onChange(of: messages.last?.id) { _, _ in
                DebugLog.write("last changed mine=\(messages.last?.isMine == true) following=\(following) edge=\(String(describing: position.edge)) byUser=\(position.isPositionedByUser)")
                if messages.last?.isMine == true {
                    // Sending always brings you to the bottom, even if you'd scrolled up.
                    withAnimation(.bubbleSend) { position.scrollTo(edge: .bottom) }
                } else if following {
                    // Replies follow too, unless you've scrolled up to read something older.
                    follow(proxy)
                }
            }
            .onChange(of: typingAgents.isEmpty) { _, idle in
                DebugLog.write("typing idle=\(idle) following=\(following)")
                if !idle && following { follow(proxy) }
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
        .overlay(alignment: .topLeading) { flightOverlay }
        .coordinateSpace(.named(ChatSpace.name))
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            PendingAttachment.load(from: providers) { attachments.append($0) }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.myBubble, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Color.myBubble.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(Label("Drop photos to add them", systemImage: "photo.on.rectangle.angled").font(.headline))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(title)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarSpacer(.flexible)
            ToolbarItem(placement: .automatic) {
                Button { store.showInspector.toggle() } label: {
                    Label("Details", systemImage: "info")
                }
                .help("Show conversation details (⌘I)")
            }
        }
        .onDisappear { store.highlightTerm = nil }
    }

    // MARK: pieces

    /// The message I just sent, flying from the compose field into its bubble.
    @ViewBuilder private var flightOverlay: some View {
        if let f = store.flight, f.chatId == chat.id {
            FlyingBubble(flight: f, to: store.flightTo) { store.flightLanded(f.messageId) }
                .id(f.messageId)
                .transition(.identity)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text(chat.isDM ? "Say hi. Everything you send here goes to \(title)." : "Agents only answer when you talk to them. @mention someone to start: your next messages go to them too, until you pick someone else.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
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
            let showReceipt = m.id == lastMine || m.localState == "failed"
            out.append(.message(m, first: first, last: last, receipt: showReceipt ? receipt(for: m) : nil))
        }
        return out
    }

    private func sameRun(_ a: Message?, _ b: Message?) -> Bool {
        guard let a, let b else { return false }
        guard !a.isSystem, !b.isSystem, !a.isApproval, !b.isApproval else { return false }
        return a.sender == b.sender && b.createdAt - a.createdAt < 5 * 60 * 1000
    }

    private func receipt(for m: Message) -> String {
        switch m.localState {
        case "sending": return "Sending…"
        case "failed": return "Not Delivered"
        default: break
        }
        let readers = m.readBy.filter { $0 != "me" }
        guard !readers.isEmpty else { return "Delivered" }
        if chat.isDM { return "Read" }
        return "Read by " + readers.map { store.agent($0).name }.joined(separator: ", ")
    }

    private func loadOlder() {
        guard !loadingOlder else { return }
        loadingOlder = true
        Task {
            // The scroll view is anchored to the bottom for size changes, so older messages
            // appear above without moving what you're looking at.
            await store.loadOlder(chat.id)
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

/// The Messages header: the avatar floating above a Liquid Glass pill with the name, a chevron and a
/// subtitle. Click it for the conversation's details.
struct ChatHeader: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat

    private var title: String {
        chat.isDM ? store.agent(chat.members.first ?? "").name : chat.title
    }

    private var subtitle: String? {
        if let typing = store.typing[chat.id], let first = typing.sorted().first {
            return "\(store.agent(first).name) is typing…"
        }
        if chat.isDM, let a = chat.members.first.map({ store.agent($0) }) {
            if !a.isUp { return "Unavailable" }
            if a.usesCometAI { return "via your CometAI" }
            return nil
        }
        return "\(chat.members.count) \(chat.members.count == 1 ? "agent" : "agents")"
    }

    var body: some View {
        Button { store.showInspector.toggle() } label: {
            VStack(spacing: -5) {
                ChatAvatar(chat: chat, size: 44)
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                    .zIndex(1)
                HStack(spacing: 4) {
                    VStack(spacing: 0) {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .contentTransition(.opacity)
                        }
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 13)
                .padding(.top, 8)
                .padding(.bottom, 5)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Details (⌘I)")
        .animation(.snappy, value: subtitle)
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }
}

/// Bookkeeping for keeping the newest messages in view while the transcript changes width. A class, so
/// updating it during a resize doesn't redraw the transcript.
@MainActor
private final class ResizePin {
    var width: CGFloat = 0
    var endLeftAt = Date.distantPast
    var task: Task<Void, Never>?
}
