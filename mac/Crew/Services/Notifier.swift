import AppKit
import UserNotifications

/// Native notifications with per-agent sounds, inline reply, and click-to-open.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Set by CrewStore: open a chat when a notification is clicked; send an inline reply.
    var onOpenChat: (String) -> Void = { _ in }
    var onReply: (_ chatId: String, _ agentId: String, _ text: String) -> Void = { _, _, _ in }
    /// Should a banner be shown for this chat right now (false if I'm looking at it)?
    var shouldPresent: (String) -> Bool = { _ in true }

    private let center = UNUserNotificationCenter.current()

    func setUp() {
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [], textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let message = UNNotificationCategory(identifier: "message", actions: [reply], intentIdentifiers: [], options: [])
        let approval = UNNotificationCategory(identifier: "approval", actions: [], intentIdentifiers: [], options: [])
        center.setNotificationCategories([message, approval])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func post(chat: Chat, message: Message, agent: Agent, withSound: Bool) {
        let content = UNMutableNotificationContent()
        content.title = agent.name
        if !chat.isDM { content.subtitle = chat.title }
        if message.isApproval {
            content.title = "\(agent.name) needs your approval"
            content.body = message.approval?.summary ?? message.text
            content.categoryIdentifier = "approval"
        } else {
            content.body = String(message.preview.prefix(240))
            content.categoryIdentifier = "message"
        }
        content.threadIdentifier = chat.id
        content.userInfo = ["chatId": chat.id, "agentId": agent.id]
        if withSound {
            content.sound = UNNotificationSound(named: UNNotificationSoundName(ChimeSynth.soundName(for: agent.id)))
        }
        center.add(UNNotificationRequest(identifier: message.id, content: content, trigger: nil))
    }

    func clear(chatId: String) {
        center.getDeliveredNotifications { [weak self] notes in
            let ids = notes.filter { ($0.request.content.userInfo["chatId"] as? String) == chatId }.map(\.request.identifier)
            guard !ids.isEmpty else { return }
            Task { @MainActor in self?.center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let chatId = notification.request.content.userInfo["chatId"] as? String ?? ""
        Task { @MainActor in
            completionHandler(Notifier.shared.shouldPresent(chatId) ? [.banner, .list, .sound] : [])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let chatId = info["chatId"] as? String ?? ""
        let agentId = info["agentId"] as? String ?? ""
        let replyText = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor in
            if let replyText, !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Notifier.shared.onReply(chatId, agentId, replyText)
            } else {
                NSApp.activate()
                Notifier.shared.onOpenChat(chatId)
            }
            completionHandler()
        }
    }
}
