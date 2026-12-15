import AppKit
import Charts
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Agents", systemImage: "person.3") { AgentsSettings() }
            Tab("Notifications", systemImage: "bell.badge") { NotificationSettings() }
            Tab("Memory", systemImage: "brain") { MemorySettings() }
            Tab("Usage", systemImage: "chart.bar.xaxis") { UsageSettings() }
        }
        .scenePadding()
        .frame(minWidth: 720, minHeight: 520)
    }
}

// MARK: - General (engine + Claude)

struct GeneralSettings: View {
    @Environment(CrewStore.self) private var store
    @State private var url = ""
    @State private var token = ""
    @State private var claudeToken = ""
    @State private var testing = false
    @State private var testResult: (ok: Bool, text: String)?
    @State private var claudeMessage: (ok: Bool, text: String)?

    var body: some View {
        @Bindable var prefs = store.prefs
        Form {
            Section {
                Picker("Engine", selection: Binding(
                    get: { prefs.useBuiltInEngine },
                    set: { on in
                        prefs.useBuiltInEngine = on
                        Task { await store.restartEngine() }
                    }
                )) {
                    Text("Built into Crew (this Mac)").tag(true)
                    Text("On my server").tag(false)
                }
                .pickerStyle(.radioGroup)

                if prefs.useBuiltInEngine {
                    LabeledContent("Status") { engineStatus }
                    HStack {
                        Button("Restart Engine") { Task { await store.restartEngine() } }
                        Button("Open Log") { NSWorkspace.shared.open(LocalEngine.logURL) }
                        Button("Show Data in Finder") { NSWorkspace.shared.activateFileViewerSelecting([SecretsFile.home]) }
                    }
                } else {
                    TextField("Server URL", text: $url, prompt: Text("http://100.x.y.z:4747"))
                    SecureField("Token", text: $token, prompt: Text("Run `crew token` on the server"))
                    HStack {
                        if let r = testResult {
                            Label(r.text, systemImage: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(r.ok ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed))
                                .lineLimit(2)
                        } else {
                            Text(store.connection.label).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Button("Test") { Task { await test() } }
                            .disabled(testing)
                        Button("Save & Connect") { saveAndConnect() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            } header: {
                Text("Engine")
            } footer: {
                Text(prefs.useBuiltInEngine
                     ? "Crew runs its engine in the background while the app is open. Agents, memory and chats are kept in ~/Library/Application Support/Crew."
                     : "Use your server's Tailscale address. The engine there only listens on Tailscale, and the token is checked on every request.")
                    .foregroundStyle(.secondary)
            }

            if prefs.useBuiltInEngine { claudeSection }

            Section("App") {
                Toggle("Show Crew in the menu bar", isOn: $prefs.showMenuBarExtra)
                Toggle("Show previews for links in messages", isOn: $prefs.linkPreviews)
                    .help("Crew fetches the page's title and picture, like Messages does.")
                LabeledContent("Version", value: Bundle.main.version)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            url = prefs.serverURL
            token = prefs.remoteToken
        }
        .task { if !store.engine.claudeSearchDone { await store.engine.findClaude() } }
    }

    @ViewBuilder private var engineStatus: some View {
        switch store.engine.state {
        case .running:
            Label(store.demo ? "Running · demo mode" : "Running · using your Claude subscription", systemImage: "circle.fill")
                .foregroundStyle(Color(nsColor: store.demo ? .systemOrange : .systemGreen))
        case .starting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Starting…")
            }
        case .stopped:
            Text("Stopped").foregroundStyle(.secondary)
        case .failed(let why):
            Text(why).foregroundStyle(Color(nsColor: .systemRed)).lineLimit(4)
        }
    }

    @ViewBuilder private var claudeSection: some View {
        let prefs = store.prefs
        Section {
            if prefs.claudeToken.isEmpty {
                Text("Agents are in demo mode: they give canned replies and use nothing. Connect your Claude subscription to make them real.")
                    .foregroundStyle(.secondary)
                if store.engine.claudeSearchDone && store.engine.claudePath == nil {
                    Label("Claude Code isn't installed on this Mac yet. Install it first, then come back.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Link("How to install Claude Code", destination: URL(string: "https://code.claude.com/docs")!)
                }
                LabeledContent("1. Get a token") {
                    Button("Open Terminal and Sign In…") { store.engine.openTokenTerminal() }
                        .disabled(store.engine.claudePath == nil && store.engine.claudeSearchDone)
                }
                LabeledContent("2. Paste it here") {
                    HStack {
                        SecureField("sk-ant-oat…", text: $claudeToken)
                            .frame(maxWidth: 260)
                        Button("Connect") { connectClaude() }
                            .disabled(claudeToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } else {
                Label("Connected to your Claude subscription", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Color(nsColor: .systemGreen))
                if let path = store.engine.claudePath {
                    LabeledContent("Claude Code", value: path)
                } else if store.engine.claudeSearchDone {
                    Label("Claude Code isn't installed, so agents will show as down.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
                Button("Disconnect (back to demo mode)", role: .destructive) {
                    store.prefs.claudeToken = ""
                    claudeMessage = (true, "Disconnected. Agents are back in demo mode.")
                    Task { await store.restartEngine() }
                }
            }
            if let m = claudeMessage {
                Label(m.text, systemImage: m.ok ? "checkmark.circle" : "xmark.octagon")
                    .foregroundStyle(m.ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: .systemRed)))
            }
        } header: {
            Text("Claude")
        } footer: {
            Text("The token is saved in ~/Library/Application Support/Crew/.env (only you can read it) and is only sent to Claude.")
                .foregroundStyle(.secondary)
        }
    }

    private func connectClaude() {
        let t = claudeToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Preferences.looksLikeClaudeToken(t) else {
            claudeMessage = (false, "That doesn't look like a Claude token. It starts with sk-ant-oat and is one long line.")
            return
        }
        store.prefs.claudeToken = t
        claudeToken = ""
        claudeMessage = (true, "Connected. Restarting the engine…")
        Task {
            await store.restartEngine()
            claudeMessage = (true, "Connected. Agents now use your Claude subscription.")
        }
    }

    private func saveAndConnect() {
        store.prefs.serverURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        store.prefs.remoteToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        testResult = nil
        Task { await store.restartEngine() }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        guard let base = Preferences.parseURL(url) else {
            testResult = (false, "That URL doesn't look right.")
            return
        }
        let api = APIClient(baseURL: base, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            try await api.health()
            let _: Bootstrap = try await api.get("/bootstrap")
            testResult = (true, "Connected. The token works.")
        } catch let e as APIError where e.status == 401 {
            testResult = (false, "The engine is up, but the token is wrong.")
        } catch {
            testResult = (false, error.localizedDescription)
        }
    }
}

// MARK: - Notifications & sounds

struct NotificationSettings: View {
    @Environment(CrewStore.self) private var store
    @State private var newReaction = ""

    var body: some View {
        @Bindable var prefs = store.prefs
        Form {
            Section {
                Toggle("Show notifications", isOn: $prefs.notificationsOn)
                Toggle("Play sounds", isOn: $prefs.soundsOn)
            } footer: {
                Text("Each agent has its own chime. Change it in Agents. macOS lets you turn Crew's banners off in System Settings › Notifications.")
                    .foregroundStyle(.secondary)
            }

            Section("Agents") {
                ForEach(store.agents) { a in
                    HStack(spacing: 10) {
                        AgentAvatar(agent: a, size: 26)
                        Text(a.name)
                        Spacer()
                        Button { ChimeSynth.shared.play(a.sound) } label: { Label(a.sound.capitalized, systemImage: "speaker.wave.2") }
                            .buttonStyle(.borderless)
                            .help("Preview \(a.name)'s chime")
                        Toggle("Mute", isOn: Binding(get: { prefs.isMuted(a.id) }, set: { prefs.setMuted(a.id, $0) }))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
            }

            Section {
                HStack(spacing: 6) {
                    ForEach(prefs.reactionSet, id: \.self) { e in
                        Text(e)
                            .font(.title2)
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.06), in: Circle())
                            .contextMenu {
                                Button("Remove", role: .destructive) { prefs.reactionSet.removeAll { $0 == e } }
                            }
                            .help("Right-click to remove")
                    }
                }
                HStack {
                    TextField("Add a reaction", text: $newReaction)
                        .onSubmit(addReaction)
                    Button { NSApp.orderFrontCharacterPalette(nil) } label: { Image(systemName: "face.smiling") }
                        .buttonStyle(.borderless)
                    Button("Add", action: addReaction)
                        .disabled(newReaction.trimmingCharacters(in: .whitespaces).isEmpty || prefs.reactionSet.count >= 12)
                    Button("Reset") { prefs.reactionSet = Preferences.defaultReactions }
                }
            } header: {
                Text("Tapbacks")
            } footer: {
                Text("Up to 12. Agents see your reactions as part of the chat.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func addReaction() {
        let e = String(newReaction.trimmingCharacters(in: .whitespaces).prefix(2))
        guard !e.isEmpty, !store.prefs.reactionSet.contains(e), store.prefs.reactionSet.count < 12 else { return }
        store.prefs.reactionSet.append(e)
        newReaction = ""
    }
}

// MARK: - Memory (shared me.md + per-agent notes)

struct MemorySettings: View {
    @Environment(CrewStore.self) private var store
    @State private var target = "me"
    @State private var text = ""
    @State private var saved = ""
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("File", selection: $target) {
                    Text("About me (shared by every agent)").tag("me")
                    Divider()
                    ForEach(store.agents) { a in Text("\(a.emoji) \(a.name)'s notes").tag(a.id) }
                }
                .frame(maxWidth: 380)
                Spacer()
                if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                Button("Revert") { text = saved }.disabled(text == saved)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(text == saved)
            }
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
            Text(target == "me"
                 ? "Every agent reads this on every request, so keep it short. Never put passwords or keys here."
                 : "This agent's own notes. It can add to them itself (you'll see a note in the chat when it does).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .task(id: target) { await load() }
    }

    private func load() async {
        status = nil
        let t = target == "me" ? await store.memory() : await store.notes(target)
        text = t
        saved = t
    }

    private func save() async {
        do {
            if target == "me" { try await store.saveMemory(text) } else { try await store.saveNotes(target, text) }
            saved = text
            status = "Saved"
        } catch {
            status = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

// MARK: - Usage

struct UsageSettings: View {
    @Environment(CrewStore.self) private var store
    @State private var days = 7
    @State private var report: UsageReport?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Period", selection: $days) {
                    Text("Today").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 300)
                Spacer()
                if let r = report {
                    Text("\(r.total.requests) requests · \(format(r.total.inputTokens + r.total.outputTokens + r.total.cacheReadTokens + r.total.cacheWriteTokens)) tokens")
                        .foregroundStyle(.secondary)
                }
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh")
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else if let r = report {
                if r.daily.isEmpty {
                    ContentUnavailableView("No usage yet", systemImage: "chart.bar", description: Text("Agents only use Claude when you @mention them."))
                } else {
                    Chart(r.daily) { d in
                        BarMark(x: .value("Day", d.day), y: .value("Tokens", d.tokens))
                            .foregroundStyle(by: .value("Agent", store.agent(d.agentId).name))
                    }
                    .chartForegroundStyleScale(domain: chartNames(r), range: chartColors(r))
                    .frame(height: 170)
                }
                Table(r.agents.sorted { $0.totalTokens > $1.totalTokens }) {
                    TableColumn("Agent") { u in
                        HStack(spacing: 6) {
                            AgentAvatar(agent: store.agent(u.agentId), size: 18)
                            Text(store.agent(u.agentId).name)
                        }
                    }
                    TableColumn("Requests") { u in Text("\(u.requests)").monospacedDigit() }
                    TableColumn("Input") { u in Text(format(u.inputTokens + u.cacheReadTokens + u.cacheWriteTokens)).monospacedDigit() }
                    TableColumn("Output") { u in Text(format(u.outputTokens)).monospacedDigit() }
                    TableColumn("Models") { u in
                        Text(u.byTier.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                    TableColumn("Escalated") { u in Text("\(u.escalations)").monospacedDigit() }
                    TableColumn("Failed") { u in Text("\(u.failures)").monospacedDigit() }
                }
                Text("Token counts come from each `claude -p` call. On a Claude subscription these count against your plan's limits, not a bill.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding()
        .task(id: days) { await load() }
    }

    private func load() async {
        do {
            report = try await store.usage(days: days)
            error = report == nil ? "Not connected to the engine." : nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func chartNames(_ r: UsageReport) -> [String] {
        Array(Set(r.daily.map(\.agentId))).sorted().map { store.agent($0).name }
    }

    private func chartColors(_ r: UsageReport) -> [Color] {
        Array(Set(r.daily.map(\.agentId))).sorted().map { store.agent($0).tint }
    }

    private func format(_ n: Int) -> String {
        n.formatted(.number.notation(.compactName))
    }
}
