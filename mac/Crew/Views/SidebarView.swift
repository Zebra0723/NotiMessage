import SwiftUI

struct SidebarView: View {
    @Environment(CrewStore.self) private var store
    @State private var query = ""
    @State private var results: [Message] = []
    @State private var searching = false
    @State private var confirmDelete: Chat?
    @FocusState private var searchFocused: Bool

    private var matchingChats: [Chat] {
        let q = query.lowercased()
        return store.sortedChats.filter { chat in
            chat.title.lowercased().contains(q) || chat.members.contains { store.agent($0).name.lowercased().contains(q) }
        }
    }

    var body: some View {
        @Bindable var store = store
        List(selection: $store.selectedChatId) {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                if !store.pinnedChats.isEmpty {
                    Section {
                        pinnedGrid
                            .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 8, trailing: 4))
                            .selectionDisabled()
                    }
                }
                Section {
                    ForEach(store.unpinnedChats) { chat in
                        ChatRow(chat: chat)
                            .tag(chat.id)
                            .contextMenu { chatMenu(chat) }
                            .swipeActions(edge: .leading) {
                                Button { store.updateChat(chat.id, ["pinned": true]) } label: { Label("Pin", systemImage: "pin.fill") }
                                    .tint(.yellow)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { confirmDelete = chat } label: { Label("Delete", systemImage: "trash") }
                                Button { store.updateChat(chat.id, ["muted": !chat.muted]) } label: {
                                    Label(chat.muted ? "Show Alerts" : "Hide Alerts", systemImage: chat.muted ? "bell.fill" : "bell.slash.fill")
                                }
                                .tint(.indigo)
                            }
                    }
                }
            } else {
                searchResults
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $query, placement: .sidebar, prompt: "Search")
        .searchFocused($searchFocused)
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard q.count >= 2 else { results = []; return }
            searching = true
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            results = await store.search(q, chatId: nil)
            searching = false
        }
        .onChange(of: store.searchRequest) { _, _ in searchFocused = true }
        .toolbar {
            ToolbarItem {
                Button { store.showNewChat = true } label: {
                    Label("New Message", systemImage: "square.and.pencil")
                }
                .help("New Message (⌘N)")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { statusFooter }
        .confirmationDialog(
            "Delete “\(confirmDelete.map { title(of: $0) } ?? "")”?",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            presenting: confirmDelete
        ) { chat in
            Button("Delete", role: .destructive) { store.archiveChat(chat.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The conversation is removed from the sidebar. Its messages stay in the engine's database.")
        }
    }

    private func title(of chat: Chat) -> String {
        chat.isDM ? store.agent(chat.members.first ?? "").name : chat.title
    }

    // MARK: pinned

    private var pinnedGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 10) {
            ForEach(store.pinnedChats) { chat in
                let selected = store.selectedChatId == chat.id
                Button { store.selectedChatId = chat.id } label: {
                    VStack(spacing: 5) {
                        ChatAvatar(chat: chat, size: 54)
                            .overlay(alignment: .topLeading) {
                                if chat.unread > 0 {
                                    Circle().fill(Color.accentColor).frame(width: 11, height: 11)
                                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                                }
                            }
                        Text(title(of: chat))
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(selected ? Color.accentColor : .clear, in: Capsule())
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { chatMenu(chat) }
                .accessibilityLabel("\(title(of: chat)), pinned\(chat.unread > 0 ? ", \(chat.unread) unread" : "")")
            }
        }
    }

    // MARK: search

    @ViewBuilder private var searchResults: some View {
        if !matchingChats.isEmpty {
            Section("Conversations") {
                ForEach(matchingChats) { chat in ChatRow(chat: chat).tag(chat.id) }
            }
        }
        Section {
            if results.isEmpty {
                Text(searching ? "Searching…" : "No messages found")
                    .foregroundStyle(.secondary)
                    .selectionDisabled()
            }
            ForEach(results) { m in
                Button {
                    store.highlightTerm = query.trimmingCharacters(in: .whitespaces)
                    Task { await store.reveal(m) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        if m.isMine {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                        } else {
                            AgentAvatar(agent: store.agent(m.sender), size: 28)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(m.isMine ? "You" : store.agent(m.sender).name).font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(Stamp.short(m.date)).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(store.chat(m.chatId).map(title(of:)) ?? "").font(.caption).foregroundStyle(.secondary)
                            Text(MarkdownBlock.attributed(m.preview, highlight: query))
                                .font(.callout)
                                .lineLimit(3)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .selectionDisabled()
            }
        } header: {
            Text("Messages")
        }
    }

    // MARK: menus & footer

    @ViewBuilder private func chatMenu(_ chat: Chat) -> some View {
        Button(chat.pinned ? "Unpin" : "Pin", systemImage: chat.pinned ? "pin.slash" : "pin") {
            store.updateChat(chat.id, ["pinned": !chat.pinned])
        }
        Button(chat.muted ? "Show Alerts" : "Hide Alerts", systemImage: chat.muted ? "bell" : "bell.slash") {
            store.updateChat(chat.id, ["muted": !chat.muted])
        }
        if chat.unread > 0 {
            Button("Mark as Read", systemImage: "message") { store.markRead(chat.id) }
        }
        Divider()
        Button("Delete Conversation…", systemImage: "trash", role: .destructive) { confirmDelete = chat }
    }

    @ViewBuilder private var statusFooter: some View {
        if store.connection != .connected || store.demo {
            HStack(spacing: 6) {
                Circle()
                    .fill(store.connection == .connected ? Color(nsColor: .systemGreen) : Color(nsColor: .systemOrange))
                    .frame(width: 7, height: 7)
                Text(store.connection == .connected ? "Demo mode · connect Claude in Settings" : store.connection.label)
                    .lineLimit(2)
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}

struct ChatRow: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat

    private var title: String { chat.isDM ? store.agent(chat.members.first ?? "").name : chat.title }

    private var preview: String {
        if let typing = store.typing[chat.id], let first = typing.first {
            return "\(store.agent(first).name) is typing…"
        }
        guard let m = chat.lastMessage else { return chat.isDM ? store.agent(chat.members.first ?? "").job : "No messages yet" }
        if m.isMine { return "You: \(m.preview)" }
        if !chat.isDM && m.sender != "system" && !m.isSystem { return "\(store.agent(m.sender).name): \(m.preview)" }
        return m.preview
    }

    var body: some View {
        HStack(spacing: 10) {
            ChatAvatar(chat: chat, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.body.weight(chat.unread > 0 ? .semibold : .medium))
                        .lineLimit(1)
                    if chat.muted {
                        Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(Stamp.short(chat.lastMessage?.date ?? chat.updatedDate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .top) {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .italic(store.typing[chat.id]?.isEmpty == false)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    if chat.unread > 0 {
                        Text(chat.unread > 99 ? "99+" : String(chat.unread))
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(chat.muted ? Color.secondary : Color.accentColor, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
