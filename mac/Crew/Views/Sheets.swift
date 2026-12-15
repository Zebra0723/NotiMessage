import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
            Text(isGroup ? "A group chat. @mention someone to start talking to them, or @all for everyone."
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

// MARK: - Change Name and Photo

/// A group's name and photo, like Messages. Nothing is saved until Done.
struct GroupIdentitySheet: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chat: Chat

    @State private var name = ""
    @State private var newPhoto: NSImage?
    @State private var removePhoto = false
    @State private var dropHover = false
    @State private var saving = false
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    private var live: Chat { store.chat(chat.id) ?? chat }
    /// The name as I set it: empty when the group just shows who's in it.
    private var currentName: String { live.title == store.autoTitle(live) ? "" : live.title }
    private var showsPhoto: Bool { newPhoto != nil || (live.photo != nil && !removePhoto) }

    var body: some View {
        VStack(spacing: 14) {
            Text("Change Name and Photo").font(.headline)

            preview
                .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: dropHover ? 3 : 0))
                .onDrop(of: [.fileURL, .image], isTargeted: $dropHover) { providers in
                    PendingAttachment.load(from: providers) { att in
                        guard let img = att.preview else { return }
                        newPhoto = img
                        removePhoto = false
                    }
                }
                .help("Drop a photo here")
                .padding(.top, 4)

            HStack(spacing: 8) {
                Button("Choose Photo…", action: pickPhoto)
                if showsPhoto {
                    Button("Remove Photo", role: .destructive) {
                        newPhoto = nil
                        removePhoto = true
                    }
                }
            }
            .controlSize(.small)

            VStack(spacing: 4) {
                TextField(store.autoTitle(live), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.center)
                    .focused($nameFocused)
                    .onSubmit(save)
                Text("Leave it empty to show who's in the group.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(Color(nsColor: .systemRed)).multilineTextAlignment(.center)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Done", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear {
            name = currentName
            nameFocused = true
        }
    }

    /// The photo as it will look after Done.
    @ViewBuilder private var preview: some View {
        if let newPhoto {
            Image(nsImage: newPhoto)
                .resizable()
                .scaledToFill()
                .frame(width: 96, height: 96)
                .clipShape(Circle())
        } else {
            ChatAvatar(chat: removePhoto ? withoutPhoto : live, size: 96)
        }
    }

    private var withoutPhoto: Chat {
        var c = live
        c.photo = nil
        return c
    }

    private func pickPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a photo for “\(live.title)”"
        guard panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) else { return }
        newPhoto = img
        removePhoto = false
    }

    private func save() {
        guard !saving else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != currentName { try await store.saveChat(live.id, ["title": trimmed]) }
                if let newPhoto {
                    try await store.setGroupPhoto(live.id, image: newPhoto)
                } else if removePhoto, live.photo != nil {
                    try await store.clearGroupPhoto(live.id)
                }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Inspector (⌘I)

struct ChatInfoView: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat
    @State private var confirmDelete = false
    @State private var confirmRemove: Agent?
    @State private var dropHover = false

    private var live: Chat { store.chat(chat.id) ?? chat }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    if live.isDM {
                        ChatAvatar(chat: live, size: 64)
                        Text(store.agent(live.members.first ?? "").name).font(.title3.weight(.semibold))
                    } else {
                        // Drop a photo straight onto the group's picture, or use the button.
                        ChatAvatar(chat: live, size: 64)
                            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: dropHover ? 3 : 0))
                            .onDrop(of: [.fileURL, .image], isTargeted: $dropHover) { providers in
                                PendingAttachment.load(from: providers) { att in
                                    guard let img = att.preview else { return }
                                    Task {
                                        do { try await store.setGroupPhoto(live.id, image: img) } catch { store.lastError = error.localizedDescription }
                                    }
                                }
                            }
                            .help("Drop a photo here to make it the group's photo")
                        Text(live.title)
                            .font(.title3.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                        Button("Change Name and Photo…") { store.editingGroupId = live.id }
                            .buttonStyle(.link)
                            .font(.callout)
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
