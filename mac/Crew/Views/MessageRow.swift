import AppKit
import SwiftUI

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
    @State private var zoomed: ZoomedImage?

    private var agent: Agent { store.agent(message.sender) }
    private var mine: Bool { message.isMine }
    private var failed: Bool { message.localState == "failed" }
    /// My message that's still flying in from the compose field: hidden until the flying copy lands on it.
    private var flying: Bool { store.flight?.messageId == message.id }
    /// Messages shows avatars and names in group conversations only.
    private var showsAvatars: Bool { !chat.isDM }
    private var tailGutter: CGFloat { BubbleMetrics.tail }

    var body: some View {
        if message.isSystem {
            systemLine
        } else if message.isApproval {
            HStack(alignment: .bottom, spacing: 6) {
                if showsAvatars { AgentAvatar(agent: agent, size: BubbleMetrics.avatar) }
                ApprovalCard(message: message, agent: agent)
                    .padding(.leading, tailGutter)
                Spacer(minLength: 40)
            }
            .padding(.top, 10)
        } else {
            bubbleRow
        }
    }

    private var systemLine: some View {
        let prefix = (message.sender != "system" && message.sender != "me") ? "\(agent.name) · " : ""
        return Text(prefix + message.text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(message.kind == "error" ? Color(nsColor: .systemRed) : .secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .textSelection(.enabled)
    }

    private var bubbleRow: some View {
        VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
            if firstInRun && !mine && showsAvatars {
                Text(agent.name)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.leading, BubbleMetrics.avatar + 6 + tailGutter + 12)
                    .padding(.bottom, 1)
            }
            HStack(alignment: .bottom, spacing: 6) {
                if mine {
                    Spacer(minLength: 80)
                    hoverActions
                    if failed { failedButton }
                } else if showsAvatars {
                    Group {
                        if lastInRun { AgentAvatar(agent: agent, size: BubbleMetrics.avatar) } else { Color.clear }
                    }
                    .frame(width: BubbleMetrics.avatar, height: BubbleMetrics.avatar)
                }
                content
                    .opacity(flying ? 0 : 1)
                if !mine {
                    hoverActions
                    Spacer(minLength: 80)
                }
            }
            if let receipt {
                Text(receipt)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(failed ? Color(nsColor: .systemRed) : .secondary)
                    .padding(.trailing, tailGutter + 4)
                    .padding(.top, 1)
                    .opacity(flying ? 0 : 1)
                    .animation(.easeIn(duration: 0.25), value: flying)
                    .transition(.opacity)
                    .contentTransition(.opacity)
            }
        }
        .padding(.top, firstInRun ? 8 : 0)
        .padding(.top, message.reactions.isEmpty ? 0 : 14)
        .onHover { hovering = $0 }
        .sheet(item: $zoomed) { z in ImageZoomSheet(image: z) { zoomed = nil } }
    }

    // MARK: content

    private var content: some View {
        VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
            if let replyId = message.replyTo { replyQuote(replyId) }
            ForEach(localImages.indices, id: \.self) { i in
                photo(Image(nsImage: localImages[i]))
            }
            ForEach(message.attachments) { att in attachmentView(att) }
            if !message.text.isEmpty { bubble }
            if store.prefs.linkPreviews, let url = message.text.firstWebLink {
                LinkPreviewCard(url: url, mine: mine)
                    .padding(mine ? .trailing : .leading, tailGutter)
            }
        }
    }

    private var localImages: [NSImage] {
        message.localState == nil ? [] : (store.pendingImages[message.id] ?? [])
    }

    @ViewBuilder private var bubble: some View {
        if message.text.isJumboEmoji && message.replyTo == nil {
            Text(message.text)
                .font(.system(size: 44))
                .padding(mine ? .trailing : .leading, tailGutter)
                .overlay(alignment: mine ? .topLeading : .topTrailing) { reactionsBadge }
                .contextMenu { menu }
                .popover(isPresented: $showPicker, arrowEdge: .top) { picker }
        } else {
            MarkdownText(text: message.text, isMine: mine, highlight: highlight)
                .font(.system(size: 13.5))
                .foregroundStyle(mine ? Color.white : Color.primary)
                .padding(.vertical, 7)
                .padding(.leading, mine ? 12 : 12 + tailGutter)
                .padding(.trailing, mine ? 12 + tailGutter : 12)
                .background(MessageBubbleShape(mine: mine, tail: lastInRun).fill(mine ? Color.myBubble : Color.theirBubble))
                .contentShape(MessageBubbleShape(mine: mine, tail: lastInRun))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChatSpace.name)) } action: { rect in
                    // Tells a message flying in from the compose field where to land.
                    if mine { store.flightTarget(message.id, rect) }
                }
                .overlay(alignment: mine ? .topLeading : .topTrailing) { reactionsBadge }
                .help(message.date.formatted(date: .complete, time: .shortened))
                .contextMenu { menu }
                .popover(isPresented: $showPicker, arrowEdge: .top) { picker }
                .frame(maxWidth: 520, alignment: mine ? .trailing : .leading)
        }
    }

    /// Tapbacks sit on the bubble's top corner, like Messages.
    @ViewBuilder private var reactionsBadge: some View {
        if !message.reactions.isEmpty {
            let groups = Dictionary(grouping: message.reactions, by: \.emoji)
            let ordered = groups.keys.sorted { (groups[$0]?.count ?? 0, $0) > (groups[$1]?.count ?? 0, $1) }
            HStack(spacing: 2) {
                ForEach(ordered, id: \.self) { emoji in
                    Button { store.toggleReaction(message, emoji) } label: {
                        Text(groups[emoji]!.count > 1 ? "\(emoji)\(groups[emoji]!.count)" : emoji)
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(mine ? Color.theirBubble : Color.myBubble, in: Capsule())
            .overlay(Capsule().stroke(Color.transcript, lineWidth: 2))
            .offset(x: mine ? -8 : 8, y: -16)
            .transition(.scale(scale: 0.4).combined(with: .opacity))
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
        .opacity(hovering && message.localState == nil ? 1 : 0)
        .padding(.bottom, 7)
    }

    private var failedButton: some View {
        Menu {
            Button("Try Again", systemImage: "arrow.clockwise") { store.retrySend(message) }
            Button("Delete", systemImage: "trash", role: .destructive) { store.discardFailed(message) }
        } label: {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 17))
                .foregroundStyle(Color(nsColor: .systemRed))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.bottom, 7)
        .help("Not Delivered")
    }

    private var picker: some View {
        HStack(spacing: 4) {
            ForEach(store.prefs.reactionSet, id: \.self) { emoji in
                let on = message.reactions.contains { $0.emoji == emoji && $0.sender == "me" }
                Button {
                    withAnimation(.bubbleReceive) { store.toggleReaction(message, emoji) }
                    showPicker = false
                } label: {
                    Text(emoji)
                        .font(.system(size: 20))
                        .frame(width: 32, height: 32)
                        .background(on ? Color.myBubble.opacity(0.3) : .clear, in: Circle())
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
        Button { store.scrollTarget = id } label: {
            Text(original?.preview ?? "…")
                .font(.system(size: 12))
                .lineLimit(2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).strokeBorder(Color.theirBubble, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420, alignment: mine ? .trailing : .leading)
        .padding(mine ? .trailing : .leading, tailGutter)
        .help("Show the original message")
    }

    private func photo(_ image: Image) -> some View {
        image
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 300, maxHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
            .padding(mine ? .trailing : .leading, tailGutter)
    }

    @ViewBuilder private func attachmentView(_ att: AttachmentRef) -> some View {
        if att.isImage {
            RemoteImage(path: "/attachments/\(att.id)")
                .frame(maxWidth: 300, maxHeight: 360)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
                .padding(mine ? .trailing : .leading, tailGutter)
                .onTapGesture { zoomed = ZoomedImage(id: att.id, filename: att.filename) }
                .help(att.filename)
        } else {
            Label(att.filename, systemImage: "doc.fill")
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.theirBubble, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .padding(mine ? .trailing : .leading, tailGutter)
        }
    }
}

struct ZoomedImage: Identifiable {
    var id: String
    var filename: String
}

private struct ImageZoomSheet: View {
    let image: ZoomedImage
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            RemoteImage(path: "/attachments/\(image.id)")
                .frame(minWidth: 400, maxWidth: 1000, minHeight: 300, maxHeight: 800)
            HStack {
                Text(image.filename).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
            .padding(12)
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
                            .buttonStyle(.glass)
                            .controlSize(.large)
                        Spacer()
                        Button { decide(a, approve: true) } label: {
                            Text("Approve").frame(minWidth: 90)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                    }
                    .disabled(busy)
                    Text("Nothing happens until you click Approve.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    status(a)
                }
            }
        }
        .padding(14)
        .frame(width: 330, alignment: .leading)
        .background(Color.theirBubble.opacity(0.55), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(agent.tint.opacity(0.35), lineWidth: 1))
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

/// The iMessage typing bubble: three pulsing dots in a grey bubble with two little "thought" circles.
struct TypingIndicator: View {
    let agent: Agent
    var showAvatar = true

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if showAvatar {
                AgentAvatar(agent: agent, size: BubbleMetrics.avatar)
            }
            ZStack(alignment: .bottomLeading) {
                Circle().fill(Color.theirBubble).frame(width: 5, height: 5).offset(x: -2, y: 4)
                Circle().fill(Color.theirBubble).frame(width: 11, height: 11).offset(x: 3, y: -1)
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate
                    HStack(spacing: 5) {
                        ForEach(0..<3, id: \.self) { i in
                            let wave = max(0, sin(t * 2 * .pi / 1.3 - Double(i) * 0.75))
                            Circle()
                                .fill(Color.secondary)
                                .frame(width: 8, height: 8)
                                .opacity(0.3 + 0.55 * wave)
                                .scaleEffect(0.9 + 0.12 * wave)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Color.theirBubble, in: Capsule())
                }
                .padding(.leading, BubbleMetrics.tail)
            }
            Spacer()
        }
        .accessibilityLabel("\(agent.name) is typing")
        .help("\(agent.name) is typing…")
    }
}
