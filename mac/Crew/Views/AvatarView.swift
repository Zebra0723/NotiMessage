import SwiftUI

/// An agent's avatar: their photo if set, otherwise their emoji on a gradient of their colour.
struct AgentAvatar: View {
    @Environment(CrewStore.self) private var store
    let agent: Agent
    var size: CGFloat = 32
    var showStatus = false

    @State private var image: NSImage?

    private var path: String { "/agents/\(agent.id)/avatar?v=\(Int(agent.avatarVersion))" }

    var body: some View {
        ZStack {
            if agent.hasAvatar, let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(colors: [agent.tint.opacity(0.75), agent.tint], startPoint: .top, endPoint: .bottom)
                Text(agent.emoji)
                    .font(.system(size: size * 0.52))
                    .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            if showStatus && !agent.isUp {
                Circle()
                    .fill(Color(nsColor: .systemRed))
                    .frame(width: max(8, size * 0.26), height: max(8, size * 0.26))
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    .help(agent.statusReason ?? "Down")
            }
        }
        .accessibilityLabel(agent.name)
        .task(id: path) {
            guard agent.hasAvatar else { image = nil; return }
            if let hit = ImageCache.shared.cached(path) { image = hit; return }
            image = await ImageCache.shared.image(path: path, api: store.api)
        }
    }
}

/// Group chat avatar: the group's own photo if it has one, otherwise up to three member avatars
/// clustered, like Messages.
struct ChatAvatar: View {
    @Environment(CrewStore.self) private var store
    let chat: Chat
    var size: CGFloat = 40

    var body: some View {
        let members = chat.members.prefix(3).map { store.agent($0) }
        Group {
            if !chat.isDM, let path = chat.photoPath {
                GroupPhoto(path: path, size: size)
            } else if chat.isDM || members.count <= 1 {
                AgentAvatar(agent: members.first ?? Agent.placeholder("system"), size: size, showStatus: chat.isDM)
            } else if members.count == 2 {
                ZStack {
                    AgentAvatar(agent: members[0], size: size * 0.66).offset(x: -size * 0.16, y: -size * 0.16)
                    AgentAvatar(agent: members[1], size: size * 0.66)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: size * 0.16, y: size * 0.16)
                }
            } else {
                ZStack {
                    AgentAvatar(agent: members[0], size: size * 0.56).offset(x: 0, y: -size * 0.2)
                    AgentAvatar(agent: members[1], size: size * 0.56)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: -size * 0.2, y: size * 0.16)
                    AgentAvatar(agent: members[2], size: size * 0.56)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: size * 0.2, y: size * 0.16)
                }
            }
        }
        .frame(width: size, height: size)
    }
}

/// A group's own photo, round, loaded with the engine token like agent avatars.
struct GroupPhoto: View {
    @Environment(CrewStore.self) private var store
    let path: String
    var size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Circle().fill(Color.secondary.opacity(0.18))
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: path) {
            if let hit = ImageCache.shared.cached(path) { image = hit; return }
            image = await ImageCache.shared.image(path: path, api: store.api)
        }
    }
}

/// Authenticated remote image (chat photos).
struct RemoteImage: View {
    @Environment(CrewStore.self) private var store
    let path: String
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .frame(width: 160, height: 120)
            } else {
                ProgressView().controlSize(.small).frame(width: 160, height: 120)
            }
        }
        .task(id: path) {
            if let hit = ImageCache.shared.cached(path) { image = hit; return }
            image = await ImageCache.shared.image(path: path, api: store.api)
            failed = image == nil
        }
    }
}
