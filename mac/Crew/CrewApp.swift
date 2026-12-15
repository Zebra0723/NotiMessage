import AppKit
import SwiftUI

@main
struct CrewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = CrewStore(prefs: Preferences())

    var body: some Scene {
        Window("Crew", id: "main") {
            ContentView()
                .environment(store)
                .task { await store.startUp() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    store.appIsActive = true
                    if let id = store.selectedChatId { store.markRead(id) }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    store.appIsActive = false
                }
        }
        .defaultSize(width: 1040, height: 700)
        .commands { CrewCommands(store: store) }

        Settings {
            SettingsView()
                .environment(store)
        }

        MenuBarExtra(isInserted: Binding(get: { store.prefs.showMenuBarExtra }, set: { store.prefs.showMenuBarExtra = $0 })) {
            MenuBarContent()
                .environment(store)
        } label: {
            Label("Crew", systemImage: store.pendingApprovals.isEmpty
                  ? (store.totalUnread > 0 ? "bubble.left.and.text.bubble.right.fill" : "bubble.left.and.bubble.right")
                  : "checkmark.seal.fill")
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.shared.setUp()
        // Not in Settings: lets the build machine take dark screenshots (launch with -ForceAppearance dark).
        switch UserDefaults.standard.string(forKey: "ForceAppearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    /// Like Messages: closing the window keeps Crew running (notifications keep arriving).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

// MARK: - Menu bar commands

struct CrewCommands: Commands {
    let store: CrewStore

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") { store.showNewChat = true }
                .keyboardShortcut("n", modifiers: .command)
        }

        CommandGroup(replacing: .textEditing) {
            Menu("Find") {
                Button("Find…") { store.searchRequest += 1 }
                    .keyboardShortcut("f", modifiers: .command)
            }
        }

        CommandGroup(after: .sidebar) {
            Button(store.showInspector ? "Hide Details" : "Show Details") { store.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(store.selectedChat == nil)
        }

        CommandMenu("Conversation") {
            Button("Quick Switch…") { store.showQuickSwitcher = true }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            let chat = store.selectedChat
            Button(chat?.pinned == true ? "Unpin" : "Pin") {
                if let chat { store.updateChat(chat.id, ["pinned": !chat.pinned]) }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(chat == nil)
            Button(chat?.muted == true ? "Show Alerts" : "Hide Alerts") {
                if let chat { store.updateChat(chat.id, ["muted": !chat.muted]) }
            }
            .disabled(chat == nil)
            Button("Mark All as Read") { store.markAllRead() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(store.totalUnread == 0)
            Divider()
            Button("Next Conversation") { store.selectAdjacentChat(1) }
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Conversation") { store.selectAdjacentChat(-1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            Divider()
            Button("Reconnect to Engine") { store.connect() }
        }
    }
}

// MARK: - Menu bar extra

struct MenuBarContent: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let approvals = store.pendingApprovals
        if !approvals.isEmpty {
            Section("Waiting for approval") {
                ForEach(approvals.prefix(5)) { m in
                    Button("\(store.agent(m.sender).name): \(m.approval?.summary ?? m.preview)") { open(m.chatId) }
                }
            }
        }
        let unread = store.sortedChats.filter { $0.unread > 0 }
        if !unread.isEmpty {
            Section("Unread") {
                ForEach(unread.prefix(8)) { c in
                    Button("\(c.isDM ? store.agent(c.members.first ?? "").name : c.title) (\(c.unread))") { open(c.id) }
                }
            }
        }
        if approvals.isEmpty && unread.isEmpty {
            Text(store.connection == .connected ? "All caught up" : store.connection.label)
        }
        Divider()
        Button("Open Crew") { open(nil) }
        Button("New Message") {
            open(nil)
            store.showNewChat = true
        }
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",", modifiers: .command)
        Divider()
        Button("Quit Crew") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    private func open(_ chatId: String?) {
        openWindow(id: "main")
        NSApp.activate()
        if let chatId { store.selectedChatId = chatId }
    }
}
