import SwiftUI

// MARK: - ⌘K Quick Switcher

struct QuickSwitcher: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool

    private enum Target: Identifiable {
        case chat(Chat)
        case agent(Agent)
        var id: String {
            switch self {
            case .chat(let c): return "c-" + c.id
            case .agent(let a): return "a-" + a.id
            }
        }
    }

    private var targets: [Target] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        let chats = store.sortedChats.filter { c in
            q.isEmpty || title(c).lowercased().contains(q) || c.members.contains { store.agent($0).name.lowercased().contains(q) }
        }
        // Agents without a DM yet: picking one starts it.
        let agents = store.agents.filter { a in
            store.dm(for: a.id) == nil && (q.isEmpty || a.name.lowercased().contains(q) || a.id.contains(q))
        }
        return Array((chats.map(Target.chat) + agents.map(Target.agent)).prefix(12))
    }

    private func title(_ c: Chat) -> String { c.isDM ? store.agent(c.members.first ?? "").name : c.title }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.title3).foregroundStyle(.secondary)
                TextField("Jump to a conversation or agent", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit(openSelected)
                    .onKeyPress(.upArrow) { index = max(0, index - 1); return .handled }
                    .onKeyPress(.downArrow) { index = min(max(0, targets.count - 1), index + 1); return .handled }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(targets.enumerated()), id: \.element.id) { i, t in
                            row(t, selected: i == index)
                                .id(t.id)
                                .onTapGesture { index = i; openSelected() }
                        }
                        if targets.isEmpty {
                            Text("Nothing matches “\(query)”")
                                .foregroundStyle(.secondary)
                                .padding(20)
                        }
                    }
                    .padding(6)
                }
                .onChange(of: index) { _, i in
                    if let t = targets[safe: i] { proxy.scrollTo(t.id) }
                }
            }
            .frame(height: 320)
        }
        .frame(width: 520)
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in index = 0 }
        .onExitCommand { dismiss() }
    }

    @ViewBuilder private func row(_ t: Target, selected: Bool) -> some View {
        HStack(spacing: 10) {
            switch t {
            case .chat(let c):
                ChatAvatar(chat: c, size: 28)
                Text(title(c))
                if c.unread > 0 { Text("\(c.unread) unread").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(c.isDM ? "Direct message" : "Group").font(.caption).foregroundStyle(.secondary)
            case .agent(let a):
                AgentAvatar(agent: a, size: 28, showStatus: true)
                Text(a.name)
                Spacer()
                Text("Start a direct message").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
    }

    private func openSelected() {
        guard let t = targets[safe: index] else { return }
        switch t {
        case .chat(let c): store.selectedChatId = c.id
        case .agent(let a): Task { await store.openDM(a.id) }
        }
        dismiss()
    }
}

// MARK: - ⌘N New Message

struct NewChatSheet: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var name = ""
    @State private var creating = false

    private var isGroup: Bool { selected.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Message").font(.headline)
            Text(isGroup ? "A group chat. Agents only reply when you @mention them."
                         : "Pick one agent for a direct message, or several for a group.")
                .font(.callout)
                .foregroundStyle(.secondary)

            List(store.agents) { agent in
                Toggle(isOn: Binding(
                    get: { selected.contains(agent.id) },
                    set: { on in if on { selected.insert(agent.id) } else { selected.remove(agent.id) } }
                )) {
                    HStack(spacing: 10) {
                        AgentAvatar(agent: agent, size: 30, showStatus: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(agent.name).fontWeight(.medium)
                            Text(agent.job).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .padding(.vertical, 2)
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds()
            .frame(height: 240)

            if isGroup {
                TextField("Group name (optional)", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isGroup ? "Create Group" : "Message") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || creating)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func create() {
        creating = true
        let members = store.agents.map(\.id).filter(selected.contains)
        Task {
            if members.count == 1 {
                await store.openDM(members[0])
            } else {
                await store.createChat(kind: "group", title: name, members: members)
            }
            creating = false
            dismiss()
        }
    }
}

// MARK: - Inspector (⌘I)

struct ChatInfoView: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat
    @State private var title = ""
    @State private var confirmDelete = false
    @State private var confirmRemove: Agent?

    private var live: Chat { store.chat(chat.id) ?? chat }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    ChatAvatar(chat: live, size: 64)
                    if live.isDM {
                        Text(store.agent(live.members.first ?? "").name).font(.title3.weight(.semibold))
                    } else {
                        TextField("Name", text: $title)
                            .multilineTextAlignment(.center)
                            .font(.title3.weight(.semibold))
                            .textFieldStyle(.plain)
                            .onSubmit { store.updateChat(live.id, ["title": title]) }
                    }
                }
                .frame(maxWidth: .infinity)
            }

            Section(live.isDM ? "Agent" : "Members") {
                ForEach(live.members, id: \.self) { id in
                    let a = store.agent(id)
                    HStack(spacing: 10) {
                        AgentAvatar(agent: a, size: 30, showStatus: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.name)
                            Text(a.isUp ? a.job : (a.statusReason ?? "Down"))
                                .font(.caption)
                                .foregroundStyle(a.isUp ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: .systemRed)))
                                .lineLimit(2)
                        }
                        Spacer()
                        if !live.isDM && live.members.count > 1 {
                            Button { confirmRemove = a } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .help("Remove \(a.name) from this group")
                        }
                    }
                    .contextMenu {
                        if !live.isDM { Button("Message \(a.name)") { Task { await store.openDM(a.id) } } }
                    }
                }
                if !live.isDM {
                    let others = store.agents.filter { !live.members.contains($0.id) }
                    if !others.isEmpty {
                        Menu("Add Agent…") {
                            ForEach(others) { a in
                                Button("\(a.emoji) \(a.name)") { store.updateChat(live.id, ["members": live.members + [a.id]]) }
                            }
                        }
                    }
                }
            }

            Section {
                Toggle("Pin", isOn: Binding(get: { live.pinned }, set: { store.updateChat(live.id, ["pinned": $0]) }))
                Toggle("Hide Alerts", isOn: Binding(get: { live.muted }, set: { store.updateChat(live.id, ["muted": $0]) }))
            }

            Section {
                Button("Delete Conversation…", role: .destructive) { confirmDelete = true }
            }
        }
        .formStyle(.grouped)
        .onAppear { title = live.title }
        .confirmationDialog("Delete this conversation?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { store.archiveChat(live.id) }
        } message: {
            Text("It's removed from the sidebar. Messages stay in the engine's database.")
        }
        .confirmationDialog(
            "Remove \(confirmRemove?.name ?? "") from this group?",
            isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } }),
            presenting: confirmRemove
        ) { a in
            Button("Remove", role: .destructive) {
                store.updateChat(live.id, ["members": live.members.filter { $0 != a.id }])
            }
        }
    }
}
