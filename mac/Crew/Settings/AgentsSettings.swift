import SwiftUI
import UniformTypeIdentifiers

/// Settings › Agents: change any agent's photo, name, emoji, colour, chime, job and persona.
/// Every save rewrites that agent's file in /agents on the engine.
struct AgentsSettings: View {
    @Environment(CrewStore.self) private var store
    @State private var selection: String?
    @State private var showNew = false
    @State private var confirmDelete: Agent?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(store.agents, selection: $selection) { a in
                    HStack(spacing: 8) {
                        AgentAvatar(agent: a, size: 26, showStatus: true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(a.name)
                            if a.isHost { Text("Host").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                    .tag(a.id)
                    .padding(.vertical, 2)
                }
                .listStyle(.bordered)
                HStack(spacing: 0) {
                    Button { showNew = true } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                        .help("New agent")
                    Divider().frame(height: 16)
                    Button {
                        confirmDelete = store.agents.first { $0.id == selection }
                    } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                        .disabled(selection == nil || store.agents.first { $0.id == selection }?.isHost == true)
                        .help("Remove agent")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(4)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(alignment: .top) { Divider() }
            }
            .frame(width: 190)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))

            Group {
                if let id = selection, let agent = store.agents.first(where: { $0.id == id }) {
                    AgentEditor(original: agent).id(agent.id)
                } else {
                    ContentUnavailableView("Pick an agent", systemImage: "person.crop.circle", description: Text("Change their photo, name, colour, chime and personality."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { if selection == nil { selection = store.agents.first?.id } }
        .sheet(isPresented: $showNew) { NewAgentSheet { selection = $0 } }
        .alert("Couldn't remove agent", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
        .confirmationDialog(
            "Remove \(confirmDelete?.name ?? "")?",
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            presenting: confirmDelete
        ) { a in
            Button("Remove \(a.name)", role: .destructive) {
                Task {
                    do {
                        try await store.deleteAgent(a.id)
                        selection = store.agents.first?.id
                    } catch { self.error = error.localizedDescription }
                }
            }
        } message: { a in
            Text("\(a.name)'s file moves to agents/.trash on the engine, so you can bring it back. Chats with \(a.name) stay.")
        }
    }
}

// MARK: - Editor

struct AgentEditor: View {
    @Environment(CrewStore.self) private var store
    let original: Agent

    @State private var draft: Agent
    @State private var color: Color
    @State private var tools: String
    @State private var turf: String
    @State private var upgradeOn: String
    @State private var settingText: [String: String]
    @State private var saving = false
    @State private var message: (ok: Bool, text: String)?
    @State private var avatarBusy = false
    @State private var dropHover = false

    init(original: Agent) {
        self.original = original
        _draft = State(initialValue: original)
        _color = State(initialValue: original.tint)
        _tools = State(initialValue: original.tools.joined(separator: ", "))
        _turf = State(initialValue: original.turf.joined(separator: ", "))
        _upgradeOn = State(initialValue: original.escalation.upgradeOn.joined(separator: ", "))
        _settingText = State(initialValue: original.settings.mapValues { $0.stringValue ?? "" })
    }

    private var patch: [String: Any] {
        var p: [String: Any] = [:]
        if draft.name != original.name { p["name"] = draft.name.trimmingCharacters(in: .whitespaces) }
        if draft.emoji != original.emoji { p["emoji"] = draft.emoji }
        if color.hexString != (Color(hex: original.color) ?? .gray).hexString { p["color"] = color.hexString }
        if draft.sound != original.sound { p["sound"] = draft.sound }
        if draft.job != original.job { p["job"] = draft.job }
        if draft.persona != original.persona { p["persona"] = draft.persona }
        if draft.model != original.model { p["model"] = draft.model }
        if draft.maxModel != original.maxModel { p["maxModel"] = draft.maxModel }
        if draft.effort != original.effort { p["effort"] = draft.effort }
        if draft.maxTurns != original.maxTurns { p["maxTurns"] = draft.maxTurns }
        if draft.vision != original.vision { p["vision"] = draft.vision }
        if draft.enabled != original.enabled { p["enabled"] = draft.enabled }
        let t = list(tools)
        if t != original.tools { p["tools"] = t }
        let tf = list(turf)
        if tf != original.turf { p["turf"] = tf }
        var esc: [String: Any] = [:]
        let up = list(upgradeOn)
        if up != original.escalation.upgradeOn { esc["upgradeOn"] = up }
        if draft.escalation.honourEscalate != original.escalation.honourEscalate { esc["honourEscalate"] = draft.escalation.honourEscalate }
        if !esc.isEmpty { p["escalation"] = esc }
        var s: [String: Any] = [:]
        for (k, v) in settingText where v != (original.settings[k]?.stringValue ?? "") {
            if case .number = original.settings[k] { s[k] = Double(v) ?? 0 }
            else if case .bool = original.settings[k] { s[k] = v == "true" }
            else { s[k] = v }
        }
        if !s.isEmpty { p["settings"] = s }
        return p
    }

    private func list(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            identity
            if original.isHost { CometAISection(agentName: original.name) }
            personality
            if !original.settings.isEmpty { agentSettings }
            if !original.usesCometAI { brains }
            status
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                if let message {
                    Label(message.text, systemImage: message.ok ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(message.ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: .systemRed)))
                        .lineLimit(2)
                }
                Spacer()
                Button("Revert") { revert(to: original) }
                    .disabled(patch.isEmpty || saving)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(patch.isEmpty || saving || draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    // MARK: sections

    private var identity: some View {
        Section {
            HStack(alignment: .center, spacing: 16) {
                ZStack {
                    AgentAvatar(agent: preview, size: 76)
                    if avatarBusy { ProgressView().controlSize(.small) }
                }
                .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: dropHover ? 3 : 0))
                .onDrop(of: [.fileURL, .image], isTargeted: $dropHover) { providers in
                    PendingAttachment.load(from: providers) { att in
                        if let img = att.preview { Task { await setPhoto(img) } }
                    }
                }
                .help("Drop a photo here")
                VStack(alignment: .leading, spacing: 6) {
                    Button("Choose Photo…") { pickPhoto() }
                    if original.hasAvatar {
                        Button("Remove Photo", role: .destructive) { Task { await removePhoto() } }
                    }
                    Text("Square-cropped to 512 px. Without a photo, the emoji and colour are used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            TextField("Name", text: $draft.name)
            HStack {
                TextField("Emoji", text: $draft.emoji)
                Button { NSApp.orderFrontCharacterPalette(nil) } label: { Image(systemName: "face.smiling") }
                    .buttonStyle(.borderless)
                    .help("Emoji & Symbols")
            }
            ColorPicker("Colour", selection: $color, supportsOpacity: false)
            HStack {
                Picker("Chime", selection: $draft.sound) {
                    ForEach(store.soundPresets, id: \.self) { Text($0.capitalized).tag($0) }
                }
                Button { ChimeSynth.shared.play(draft.sound) } label: { Image(systemName: "play.circle") }
                    .buttonStyle(.borderless)
                    .help("Play")
            }
        } header: {
            Text("Look")
        } footer: {
            Text("You can @mention \(draft.name.isEmpty ? "them" : draft.name) by name or as @\(original.id).")
                .foregroundStyle(.secondary)
        }
    }

    private var personality: some View {
        Section {
            TextField("One job", text: $draft.job, axis: .vertical)
            TextField("Turf (comma-separated)", text: $turf)
            VStack(alignment: .leading, spacing: 4) {
                Text("Persona")
                TextEditor(text: $draft.persona)
                    .font(.body)
                    .frame(minHeight: 140)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
            }
        } header: {
            Text("Personality")
        } footer: {
            Text("Crew's rules (only speak when @mentioned, never pretend to be you, ask before side effects) are added by the engine and can't be switched off here.")
                .foregroundStyle(.secondary)
        }
    }

    private var agentSettings: some View {
        Section("\(draft.name)'s settings") {
            ForEach(original.settings.keys.sorted(), id: \.self) { key in
                if case .bool = original.settings[key] {
                    Toggle(label(for: key), isOn: Binding(
                        get: { settingText[key] == "true" },
                        set: { settingText[key] = $0 ? "true" : "false" }
                    ))
                } else {
                    TextField(label(for: key), text: Binding(
                        get: { settingText[key] ?? "" },
                        set: { settingText[key] = $0 }
                    ), prompt: Text(placeholder(for: key)))
                }
            }
        }
    }

    private var brains: some View {
        Section {
            Picker("Default model", selection: $draft.model) {
                Text("Haiku (cheapest)").tag("haiku")
                Text("Sonnet").tag("sonnet")
            }
            Picker("Can escalate up to", selection: $draft.maxModel) {
                Text("Haiku").tag("haiku")
                Text("Sonnet").tag("sonnet")
                Text("Opus (only when you say “deep”)").tag("opus")
            }
            Picker("Thinking effort", selection: $draft.effort) {
                Text("Low").tag("low")
                Text("Medium").tag("medium")
                Text("High").tag("high")
            }
            Stepper("Max turns: \(draft.maxTurns)", value: $draft.maxTurns, in: 1...20)
            TextField("Upgrade to Sonnet on", text: $upgradeOn, prompt: Text("image, code, long, work"))
            Toggle("Retry one tier up when it replies ESCALATE", isOn: $draft.escalation.honourEscalate)
            Toggle("Can see photos", isOn: $draft.vision)
            TextField("Allowed tools", text: $tools, prompt: Text("none"))
            Toggle("Enabled", isOn: $draft.enabled)
        } header: {
            Text("Brains & limits")
        } footer: {
            Text("Tools are an allowlist. Only read-only tools (Read, Glob, Grep, WebSearch, WebFetch) are accepted; the engine strips anything else.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var status: some View {
        if !original.isUp || !original.warnings.isEmpty {
            Section("Status") {
                if !original.isUp {
                    Label(original.statusReason ?? "Down", systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(Color(nsColor: .systemRed))
                }
                ForEach(original.warnings, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
            }
        }
    }

    // MARK: helpers

    /// The avatar as it will look after saving (live preview of emoji + colour).
    private var preview: Agent {
        var a = original
        a.emoji = draft.emoji.isEmpty ? original.emoji : draft.emoji
        a.color = color.hexString
        return a
    }

    private func label(for key: String) -> String {
        [
            "sshHost": "SSH host",
            "sshUser": "SSH user",
            "sshPort": "SSH port",
            "sshKey": "SSH key file",
            "lines": "Lines to read per session",
            "stallMinutes": "Stalled after (minutes)",
        ][key] ?? key.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).capitalized
    }

    private func placeholder(for key: String) -> String {
        [
            "sshHost": "my-server (Tailscale name), or local",
            "sshUser": "you",
            "sshKey": "~/.ssh/id_ed25519 (optional)",
        ][key] ?? ""
    }

    private func revert(to agent: Agent) {
        draft = agent
        color = agent.tint
        tools = agent.tools.joined(separator: ", ")
        turf = agent.turf.joined(separator: ", ")
        upgradeOn = agent.escalation.upgradeOn.joined(separator: ", ")
        settingText = agent.settings.mapValues { $0.stringValue ?? "" }
        message = nil
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await store.updateAgent(original.id, patch)
            // Show what the engine actually saved (it may have tidied or refused some values).
            if let fresh = store.agents.first(where: { $0.id == original.id }) { revert(to: fresh) }
            message = (true, "Saved to agents/\(original.id).md")
        } catch {
            message = (false, error.localizedDescription)
        }
    }

    private func pickPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a photo for \(original.name)"
        guard panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) else { return }
        Task { await setPhoto(img) }
    }

    private func setPhoto(_ img: NSImage) async {
        avatarBusy = true
        defer { avatarBusy = false }
        do {
            try await store.setAvatar(original.id, image: img)
            message = (true, "Photo updated")
        } catch {
            message = (false, error.localizedDescription)
        }
    }

    private func removePhoto() async {
        avatarBusy = true
        defer { avatarBusy = false }
        do {
            try await store.clearAvatar(original.id)
            message = (true, "Photo removed (kept in agents/.trash)")
        } catch {
            message = (false, error.localizedDescription)
        }
    }
}

// MARK: - New agent

struct NewAgentSheet: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var onCreate: (String) -> Void
    @State private var name = ""
    @State private var emoji = "🤖"
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Agent").font(.headline)
            Text("Creates agents/<name>.md on the engine. Give it one job that no other agent has.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("Name", text: $name)
            HStack {
                TextField("Emoji", text: $emoji)
                Button { NSApp.orderFrontCharacterPalette(nil) } label: { Image(systemName: "face.smiling") }
                    .buttonStyle(.borderless)
            }
            if let error { Text(error).font(.caption).foregroundStyle(Color(nsColor: .systemRed)) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { Task { await create() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 360)
    }

    private func create() async {
        do {
            let created = try await store.createAgent(name: name.trimmingCharacters(in: .whitespaces), emoji: emoji)
            if let created {
                onCreate(created.id)
                dismiss()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}


// MARK: - The real Comet

/// Settings › Agents › Comet › Brain: answer as Comet through the user's own CometAI server
/// (github.com/Zebra0723/CometAI) instead of Claude here. Uses CometAI's /ask endpoint with its
/// RELAY_SHARED_SECRET; CometAI itself needs no changes. The secret goes into Crew's private
/// .env on the engine (mode 600) and is never shown again or put in a chat.
struct CometAISection: View {
    @Environment(CrewStore.self) private var store
    let agentName: String

    @State private var url = ""
    @State private var handle = ""
    @State private var secret = ""
    @State private var busy = false
    @State private var result: (ok: Bool, text: String)?
    @State private var loaded = false

    private var status: CometAIStatus? { store.cometai }

    var body: some View {
        Section {
            if let status, status.connected {
                LabeledContent("Brain") {
                    Label("Your CometAI", systemImage: "antenna.radiowaves.left.and.right")
                }
                LabeledContent("Server", value: status.url)
                LabeledContent("As", value: status.handle)
                HStack {
                    Button("Test Connection") { Task { await test() } }
                    Button("Disconnect", role: .destructive) { Task { await disconnect() } }
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                }
            } else {
                LabeledContent("Brain", value: "Claude, here in Crew")
                Button("Fill In From CometAI's .env File…") { importEnv() }
                TextField("CometAI server", text: $url, prompt: Text("your-server.tailnet.ts.net:8787"))
                TextField("Your handle", text: $handle, prompt: Text("+15551234567 (from ALLOWLIST)"))
                SecureField("Shared secret", text: $secret, prompt: Text(status?.secretSet == true ? "saved" : "RELAY_SHARED_SECRET"))
                HStack {
                    Button("Test") { Task { await test() } }
                        .disabled(busy || url.isEmpty)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Connect") { Task { await connect() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || url.isEmpty || handle.isEmpty || (secret.isEmpty && status?.secretSet != true))
                }
            }
            if let result {
                Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.ok ? Color(nsColor: .systemGreen) : Color(nsColor: .systemOrange))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Brain")
        } footer: {
            Text("Connect \(agentName) to your own CometAI and it answers here with the same brain, tools and memory as when you text it. What it does on your server follows CometAI's rules. Crew still decides who speaks and caps handoffs. Your Mac needs to be on the same tailnet.")
                .foregroundStyle(.secondary)
        }
        .task {
            guard !loaded else { return }
            loaded = true
            await store.refreshCometAI()
            if let s = store.cometai {
                url = s.url
                handle = s.handle
            }
        }
    }

    /// Read SERVER_URL, RELAY_SHARED_SECRET and the first ALLOWLIST entry from CometAI's .env.
    /// Only those three values are kept; nothing else in the file is read into Crew.
    private func importEnv() {
        let panel = NSOpenPanel()
        panel.title = "Choose CometAI's .env file"
        panel.message = "Pick the .env in your CometAI folder (press ⌘⇧. to show hidden files)."
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        var env: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            var key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if key.hasPrefix("export ") { key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard ["SERVER_URL", "RELAY_SHARED_SECRET", "ALLOWLIST", "BIND_HOST", "PORT"].contains(key) else { continue }
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let f = value.first, f == "\"" || f == "'", value.last == f { value = String(value.dropFirst().dropLast()) }
            env[key] = value
        }
        if let server = env["SERVER_URL"], !server.isEmpty {
            url = server
        } else if let host = env["BIND_HOST"], !host.isEmpty, host != "0.0.0.0" {
            url = "\(host):\(env["PORT"] ?? "8787")"
        }
        if let first = env["ALLOWLIST"]?.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
            handle = first
        }
        if let s = env["RELAY_SHARED_SECRET"], !s.isEmpty { secret = s }
        let found = [env["SERVER_URL"] != nil || env["BIND_HOST"] != nil ? "server" : nil,
                     env["ALLOWLIST"] != nil ? "handle" : nil,
                     env["RELAY_SHARED_SECRET"] != nil ? "secret" : nil].compactMap { $0 }
        result = found.isEmpty
            ? (ok: false, text: "That file has none of SERVER_URL, ALLOWLIST or RELAY_SHARED_SECRET.")
            : (ok: true, text: "Filled in the \(found.joined(separator: ", ")) from \(file.lastPathComponent). Click Test, then Connect.")
    }

    private func test() async {
        busy = true
        defer { busy = false }
        let r = await store.testCometAI(url: status?.connected == true ? status!.url : url, secret: secret.isEmpty ? nil : secret)
        guard let r else { result = (ok: false, text: "The engine didn't answer."); return }
        if r.ok {
            let n = r.relays ?? 0
            let relays = n == 1 ? "1 relay" : "\(n) relays"
            result = (ok: true, text: "CometAI is up (\(relays) connected) and the secret is right.")
        } else {
            result = (ok: false, text: r.error ?? "Couldn't reach CometAI.")
        }
    }

    private func connect() async {
        busy = true
        defer { busy = false }
        do {
            try await store.saveCometAI(url: url, handle: handle, secret: secret.isEmpty ? nil : secret)
            secret = ""
            let r = await store.testCometAI(url: store.cometai?.url ?? url, secret: nil)
            result = r?.ok == true
                ? (ok: true, text: "Connected. \(agentName) now answers through your CometAI.")
                : (ok: false, text: "Saved, but the test failed: \(r?.error ?? "no answer"). \(agentName) will say so if it's still down.")
        } catch {
            result = (ok: false, text: error.localizedDescription)
        }
    }

    private func disconnect() async {
        busy = true
        defer { busy = false }
        do {
            try await store.disconnectCometAI()
            result = (ok: true, text: "Disconnected. \(agentName) is back on Claude here.")
        } catch {
            result = (ok: false, text: error.localizedDescription)
        }
    }
}
