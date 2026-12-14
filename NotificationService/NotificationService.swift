import Foundation
import RiptideCore
import Synchronization
import UserNotifications

final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let current = Mutex<Delivery?>(nil)

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let renderedContent: UNNotificationContent
        if let mutable = request.content.mutableCopy() as? UNMutableNotificationContent {
            let formattedBody = NotificationPreviewText.renderedNotificationBody(mutable.body)
            if !formattedBody.isEmpty {
                mutable.body = formattedBody
            }
            renderedContent = mutable
        } else {
            renderedContent = request.content
        }
        let data = request.content.userInfo
        guard let workspace = data["workspace"] as? String, let chat = data["chat"] as? String,
              let event = data["replyEventID"] as? String,
              let locator = NotificationReplyLocator(workspace: workspace, chat: chat, eventID: event),
              let store = NotificationReplyStore.shared else {
            contentHandler(renderedContent)
            return
        }
        let delivery = Delivery(renderedContent, handler: contentHandler)
        current.withLock { $0 = delivery }
        let download = Task {
            if let fullReply = try? await store.download(locator),
               let preview = NotificationPreviewText.preview(for: fullReply) {
                delivery.finish(updatingBody: preview)
            } else {
                delivery.finish()
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(6))
            download.cancel()
            delivery.finish()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        current.withLock { $0 }?.finish()
    }
}

private final class Delivery: @unchecked Sendable {
    private let fallbackContent: UNNotificationContent
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?

    init(_ content: UNNotificationContent, handler: @escaping (UNNotificationContent) -> Void) {
        self.fallbackContent = content
        self.handler = handler
    }

    func finish(updatingBody updatedBody: String? = nil) {
        let complete = lock.withLock {
            let complete = handler
            handler = nil
            return complete
        }
        guard let complete else { return }
        if let updatedBody, !updatedBody.isEmpty,
           let mutable = fallbackContent.mutableCopy() as? UNMutableNotificationContent {
            mutable.body = updatedBody
            complete(mutable)
        } else {
            complete(fallbackContent)
        }
    }
}
