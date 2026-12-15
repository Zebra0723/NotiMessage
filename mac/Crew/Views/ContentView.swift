import AppKit
import SwiftUI

struct ContentView: View {
    @Environment(CrewStore.self) private var store
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 420)
        } detail: {
            Group {
                if let chat = store.selectedChat {
                    ChatView(chat: chat)
                        .id(chat.id)
                } else {
                    placeholder
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { banner }
            .inspector(isPresented: $store.showInspector) {
                Group {
                    if let chat = store.selectedChat {
                        ChatInfoView(chat: chat).id(chat.id)
                    } else {
                        ContentUnavailableView("No Conversation", systemImage: "info.circle")
                    }
                }
                .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
            }
        }
        .frame(minWidth: 720, minHeight: 460)
        .sheet(isPresented: $store.showNewChat) { NewChatSheet() }
        .sheet(isPresented: $store.showQuickSwitcher) { QuickSwitcher() }
        .sheet(isPresented: Binding(get: { store.editingGroupId != nil }, set: { if !$0 { store.editingGroupId = nil } })) {
            if let chat = store.chat(store.editingGroupId) { GroupIdentitySheet(chat: chat) }
        }
    }

    private var placeholder: some View {
        ContentUnavailableView {
            Label("No Conversation Selected", systemImage: "bubble.left.and.bubble.right")
        } description: {
            Text("Pick a chat on the left, or start a new one.")
        } actions: {
            Button("New Message") { store.showNewChat = true }
                .keyboardShortcut("n", modifiers: .command)
        }
    }

    @ViewBuilder private var banner: some View {
        if store.prefs.useBuiltInEngine, case .failed(let why) = store.engine.state {
            bannerRow(icon: "exclamationmark.octagon", text: why, tint: .red) {
                Button("Open Log") { NSWorkspace.shared.open(LocalEngine.logURL) }
                Button("Restart Engine") { Task { await store.restartEngine() } }
            }
        } else if store.prefs.useBuiltInEngine && store.engine.state == .starting {
            bannerRow(icon: nil, text: "Starting the engine…", tint: .secondary) { EmptyView() }
        } else if store.connection != .connected {
            bannerRow(
                icon: store.connection == .connecting ? nil : "bolt.horizontal.circle",
                text: store.connection.label,
                tint: .orange
            ) {
                Button("Settings…") { openSettings() }
                Button("Retry") { Task { await store.restartEngine() } }
            }
        } else if let err = store.lastError {
            bannerRow(icon: "exclamationmark.triangle", text: err, tint: .red) {
                Button("Dismiss") { store.lastError = nil }
            }
        }
    }

    private func bannerRow<Actions: View>(icon: String?, text: String, tint: Color, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 8) {
            if let icon {
                Image(systemName: icon).foregroundStyle(tint)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(text).lineLimit(2).textSelection(.enabled)
            Spacer()
            actions().controlSize(.small)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }
}
