import AppKit
import Foundation
import UserNotifications

/// Нативные уведомления о входящих сообщениях (UNUserNotificationCenter).
///
/// Политика: MeshSession вызывает notifyIncoming, когда разговор не открыт
/// или приложение не в фокусе; muted/ignored-ноды отсеиваются на стороне
/// сессии. Тап по уведомлению → onOpenConversation (активация приложения
/// и выбор чата в sidebar).
final class Notifier: NSObject, UNUserNotificationCenterDelegate {

    static let shared = Notifier()

    /// Колбэк «открыть разговор» (тап по уведомлению); вызывается на main
    var onOpenConversation: ((ChatSelection) -> Void)?

    private var authorizationRequested = false

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    /// Запросить разрешения на уведомления (однократно, при первом подключении)
    func requestAuthorizationIfNeeded() {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                Diagnostics.log("notifications: ошибка запроса разрешений: \(error.localizedDescription)")
            } else {
                Diagnostics.log("notifications: разрешения granted=\(granted)")
            }
        }
    }

    /// Показать уведомление о входящем сообщении.
    /// `selection` — чат, который откроется по тапу.
    func notifyIncoming(senderName: String, text: String, selection: ChatSelection,
                        totalUnread: Int) {
        let content = UNMutableNotificationContent()
        content.title = senderName
        content.body = String(text.prefix(120))
        content.sound = .default
        if totalUnread > 0 {
            content.badge = NSNumber(value: totalUnread)
        }
        content.userInfo = ["kind": "message", "selection": selectionKey(selection)]
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Diagnostics.log("notifications: ошибка доставки: \(error.localizedDescription)")
            }
        }
    }

    /// Уведомление о завершении построения маршрута (построен/не построен):
    /// traceroute с авто-повтором может идти минуты — пользователь мог
    /// переключиться из окна приложения. Тап → панель запрошенной ноды.
    func notifyTraceroute(nodeName: String, body: String, nodeNum: UInt32) {
        let content = UNMutableNotificationContent()
        content.title = nodeName
        content.body = String(body.prefix(120))
        content.sound = .default
        content.userInfo = ["kind": "traceroute", "selection": selectionKey(.node(nodeNum))]
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Diagnostics.log("notifications: ошибка доставки traceroute: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Приложение на переднем плане: показывать баннер сами (решение
    /// «уведомлять ли» принимает MeshSession до вызова notifyIncoming)
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Тап по уведомлению → активировать приложение и открыть чат
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        // Сообщение или трассировка: selection зашифрован в userInfo —
        // decodeSelection вернёт nil для уведомлений без выбора
        if let selection = Self.decodeSelection(info["selection"] as? String) {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                Notifier.shared.onOpenConversation?(selection)
            }
        }
        completionHandler()
    }

    // MARK: - Кодирование ChatSelection в userInfo

    private func selectionKey(_ selection: ChatSelection) -> String {
        switch selection {
        case .node(let num): return "node:\(num)"
        case .channel(let index): return "chan:\(index)"
        case .device, .map: return ""
        }
    }

    private static func decodeSelection(_ key: String?) -> ChatSelection? {
        guard let key else { return nil }
        if key.hasPrefix("node:"), let num = UInt32(key.dropFirst("node:".count)) {
            return .node(num)
        }
        if key.hasPrefix("chan:"), let index = Int32(key.dropFirst("chan:".count)) {
            return .channel(index)
        }
        return nil
    }
}
