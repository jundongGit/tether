import UserNotifications

/// 解密推送：中转服务器只发「有新的回复」这类占位文字，真实标题与内容在 e 字段里，用本机钥匙串中的会话密钥解开
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        let c = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        content = c
        if let (p, link) = PushContent.decrypt(request.content.userInfo) {
            c.title = p.title
            c.subtitle = LinkVault.all().count > 1 ? link.macName : ""
            c.body = p.body
            c.threadIdentifier = link.agentId + ":" + p.data.ref
            var info = c.userInfo
            info["ref"] = p.data.ref
            info["title"] = p.data.title
            info["a"] = link.agentId
            info.removeValue(forKey: "e")
            c.userInfo = info
        }
        contentHandler(c)
    }

    override func serviceExtensionTimeWillExpire() {
        if let handler, let content { handler(content) }
    }
}
