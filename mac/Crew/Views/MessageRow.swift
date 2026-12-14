import AppKit
import SwiftUI

extension Color {
    /// iMessage-style bubble colours.
    static let myBubble = Color(nsColor: .systemBlue)
    static let theirBubble = Color(nsColor: NSColor(name: "theirBubble") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.231, green: 0.231, blue: 0.239, alpha: 1)
            : NSColor(srgbRed: 0.914, green: 0.914, blue: 0.922, alpha: 1)
    })
}

struct MessageRow: View {
    @Environment(CrewStore.self) private var store
    let message: Message
    let chat: Chat
    var firstInRun = true
    var lastInRun = true
    var receipt: String? = nil
    var highlight: String? = nil

    @State private var hovering = false
    @State private var showPicker = false
    @State private var zoomed: AttachmentRef?

    private var agent: Agent { store.agent(message.sender) }
    private var mine: Bool { message.isMine }

    var body: some View {
        if message.isSystem {
            systemLine
        } else if message.isApproval {
            HStack(alignment: .bottom, spacing: 8) {
                AgentAvatar(agent: agent, size: 28)
                ApprovalCard(message: message, agent: agent)
                Spacer(minLength: 40)
            }
            .padding(.top, 6)
        } else {
            bubbleRow
        }
    }

    private var systemLine: some View {
        let prefix = (message.sender != "system" && message.sender != "me") ? "\(agent.name) · " : ""
        return Text(prefix + message.text)
            .font(.caption)
            .foregroundStyle(message.kind == "error" ? Color(nsColor: .systemRed) : .secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .textSelection(.enabled)
    }

    private var bubbleRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if mine {
                Spacer(minLength: 80)
                hoverActions
            } else {
                Group {
                    if lastInRun { AgentAvatar(agent: agent, size: 28) } else { Color.clear }
                }
                .frame(width: 28, height: 28)
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if firstInRun && !mine && !chat.isDM {
                    Text(agent.name)
                        .font(.caption)
                        .foregroundStyle(agent.tint)
                        .padding(.leading, 12)
                }
                if let replyId = message.replyTo { replyQuote(replyId) }
                ForEach(message.attachments) { att in attachmentView(att) }
                if !message.text.isEmpty { bubble }
                if let receipt {
                    Text(receipt)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                        .transition(.opacity)
                }
            }
            if !mine {
                hoverActions
                Spacer(minLength: 80)
            }
        }
        .padding(.top, firstInRun ? 6 : 0)
        .padding(.top, message.reactions.isEmpty ? 0 : 12)
        .onHover { hovering = $0 }
        .sheet(item: $zoomed) { att in
            VStack(spacing: 0) {
                RemoteImage(path: "/attachments/\(att.id)")
                    .frame(minWidth: 400, maxWidth: 1000, minHeight: 300, maxHeight: 800)
                HStack {
                    Text(att.filename).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { zoomed = nil }.keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
        }
    }

    private var bubbleShape: UnevenRoundedRectangle {
        let r: CGFloat = 17
        let tail: CGFloat = lastInRun ? 5 : r
        return mine
            ? UnevenRoundedRectangle(topLeadingRadius: r, bottomLeadingRadius: r, bottomTrailingRadius: tail, topTrailingRadius: r, style: .continuous)
            : UnevenRoundedRectangle(topLeadingRadius: r, bottomLeadingRadius: tail, bottomTrailingRadius: r, topTrailingRadius: r, style: .continuous)
    }

    private var bubble: some View {
        MarkdownText(text: message.text, isMine: mine, highlight: highlight)
            .foregroundStyle(mine ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(mine ? Color.myBubble : Color.theirBubble, in: bubbleShape)
            .overlay(alignment: mine ? .topLeading : .topTrailing) { reactionsBadge }
            .help(message.date.formatted(date: .complete, time: .shortened))
            .contextMenu { menu }
            .popover(isPresented: $showPicker, arrowEdge: .top) { picker }
            .frame(maxWidth: 560, alignment: mine ? .trailing : .leading)
    }

    @ViewBuilder private var reactionsBadge: some View {
        if !message.reactions.isEmpty {
            let groups = Dictionary(grouping: message.reactions, by: \.emoji)
            let ordered = groups.keys.sorted { (groups[$0]?.count ?? 0, $0) > (groups[$1]?.count ?? 0, $1) }
            HStack(spacing: 2) {
                ForEach(ordered, id: \.self) { emoji in
                    Button {
                        store.toggleReaction(message, emoji)
                    } label: {
                        Text(groups[emoji]!.count > 1 ? "\(emoji)\(groups[emoji]!.count)" : emoji)
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(mine ? Color.theirBubble : Color.myBubble.opacity(0.9), in: Capsule())
            .overlay(Capsule().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
            .offset(x: mine ? -10 : 10, y: -14)
        }
    }

    private var hoverActions: some View {
        HStack(spacing: 2) {
            Button { showPicker = true } label: { Image(systemName: "face.smiling") }
                .help("Tapback")
            Button { store.replyingTo[chat.id] = message } label: { Image(systemName: "arrowshape.turn.up.left") }
                .help("Reply")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .opacity(hovering && !message.text.isEmpty ? 1 : 0)
        .padding(.bottom, 6)
    }

    private var picker: some View {
        HStack(spacing: 4) {
            ForEach(store.prefs.reactionSet, id: \.self) { emoji in
                let on = message.reactions.contains { $0.emoji == emoji && $0.sender == "me" }
                Button {
                    store.toggleReaction(message, emoji)
                    showPicker = false
                } label: {
                    Text(emoji)
                        .font(.system(size: 20))
                        .frame(width: 32, height: 32)
                        .background(on ? Color.accentColor.opacity(0.25) : .clear, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
    }

    @ViewBuilder private var menu: some View {
        Button("Reply", systemImage: "arrowshape.turn.up.left") { store.replyingTo[chat.id] = message }
        Menu("Tapback") {
            ForEach(store.prefs.reactionSet, id: \.self) { emoji in
                Button(emoji) { store.toggleReaction(message, emoji) }
            }
        }
        Divider()
        Button("Copy", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message.text, forType: .string)
        }
    }

    @ViewBuilder private func replyQuote(_ id: String) -> some View {
        let original = store.messages[chat.id]?.first { $0.id == id }
        let who = original.map { $0.isMine ? "You" : store.agent($0.sender).name } ?? "Message"
        Button {
            store.scrollTarget = id
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrowshape.turn.up.left.fill").font(.caption2)
                Text("\(who): \(original?.preview ?? "…")").lineLimit(2)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.theirBubble.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420, alignment: mine ? .trailing : .leading)
    }

    @ViewBuilder private func attachmentView(_ att: AttachmentRef) -> some View {
        if att.isImage {
            RemoteImage(path: "/attachments/\(att.id)")
                .frame(maxWidth: 280, maxHeight: 280)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .onTapGesture { zoomed = att }
                .help(att.filename)
        } else {
            Label(att.filename, systemImage: "doc.fill")
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.theirBubble, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

struct ApprovalCard: View {
    @Environment(CrewStore.self) private var store
    let message: Message
    let agent: Agent
    @State private var busy = false

    var body: some View {
        let a = message.approval
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(agent.tint)
                Text("\(agent.name) wants to").font(.subheadline).foregroundStyle(.secondary)
            }
            Text(a?.summary ?? message.text)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if let a, !a.params.isEmpty {
                Text(a.action + " · " + a.params.map { "\($0.key): \($0.value.display)" }.sorted().joined(separator: " · "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            if let a {
                if a.isPending {
                    HStack {
                        Button("Deny", role: .cancel) { decide(a, approve: false) }
                            .controlSize(.large)
                        Spacer()
                        Button { decide(a, approve: true) } label: {
                            Text("Approve").frame(minWidth: 90)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                    .disabled(busy)
                    Text("Nothing happens until you tap Approve.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    status(a)
                }
            }
        }
        .padding(14)
        .frame(width: 330, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(agent.tint.opacity(0.4), lineWidth: 1))
        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
    }

    private func decide(_ a: Approval, approve: Bool) {
        busy = true
        Task {
            await store.decide(a, approve: approve)
            busy = false
        }
    }

    @ViewBuilder private func status(_ a: Approval) -> some View {
        switch a.status {
        case "approved":
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Approved, running…") }
                .font(.callout).foregroundStyle(.secondary)
        case "executed":
            Label(a.result ?? "Done", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(Color(nsColor: .systemGreen))
        case "denied":
            Label("Denied", systemImage: "xmark.circle.fill")
                .font(.callout).foregroundStyle(.secondary)
        case "failed":
            Label("Failed: \(a.result ?? "unknown error")", systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(Color(nsColor: .systemOrange))
        default:
            Label("Expired, ask again", systemImage: "clock.badge.xmark")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct TypingIndicator: View {
    let agent: Agent

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            AgentAvatar(agent: agent, size: 28)
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { i in
                        Circle()
                            .fill(Color.secondary)
                            .frame(width: 7, height: 7)
                            .opacity(0.35 + 0.65 * max(0, sin(t * 2 * .pi / 1.2 - Double(i) * 0.7)))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color.theirBubble, in: Capsule())
            }
            Spacer()
        }
        .accessibilityLabel("\(agent.name) is typing")
        .help("\(agent.name) is typing…")
    }
}
