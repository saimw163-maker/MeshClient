import AppKit
import Foundation
import UserNotifications

/// Нативные уведомления о входящих сообщениях (UNUserNotificationCenter).
///
/// Политика: MeshSession вызывает notifyIncoming, когда разговор не открыт
/// или приложение не в фокусе; muted/ignored-ноды отсеиваются на стороне
/// сессии. Тап по уведомлению → onOpenConversation (активация приложения
/// и выбор чата в sidebar). Инлайн-поле «Ответить» (категория MESSAGE) →
/// onQuickReply: отправить текст в чат уведомления, не открывая приложение
/// (порт Android RemoteInput).
final class Notifier: NSObject, UNUserNotificationCenterDelegate {

    static let shared = Notifier()

    /// Идентификатор инлайн-действия «Ответить» (категория MESSAGE)
    static let replyActionID = "QUICK_REPLY"
    /// Идентификатор категории уведомлений о сообщениях
    static let messageCategoryID = "MESSAGE"

    /// Колбэк «открыть разговор» (тап по уведомлению); вызывается на main
    var onOpenConversation: ((ChatSelection) -> Void)?
    /// Колбэк «быстрый ответ из уведомления» (инлайн-поле); вызывается на main
    var onQuickReply: ((ChatSelection, String) -> Void)?

    private var authorizationRequested = false

    /// UNUserNotificationCenter недоступен в процессе без бандла
    /// (CLI-тесты, dev-сборка swift run): вызовы current()/
    /// setNotificationCategories/requestAuthorization/add могут упасть —
    /// уведомительные пути становятся no-op. Внутри app-бандла
    /// bundleIdentifier всегда присутствует.
    private var notificationsUnavailable: Bool {
        Bundle.main.bundleIdentifier == nil
    }

    private override init() {
        super.init()
        guard !notificationsUnavailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Категория с инлайн-полем «Ответить»: UNTextInputNotificationAction
        // доступен только уведомлениям с categoryIdentifier (регистрируется
        // до первого уведомления)
        let replyAction = UNTextInputNotificationAction(
            identifier: Self.replyActionID,
            title: "Ответить",
            options: [],
            textInputButtonTitle: "Отправить",
            textInputPlaceholder: "Сообщение…")
        let category = UNNotificationCategory(identifier: Self.messageCategoryID,
                                              actions: [replyAction],
                                              intentIdentifiers: [],
                                              options: [])
        center.setNotificationCategories([category])
    }

    /// Запросить разрешения на уведомления (однократно, при первом подключении)
    func requestAuthorizationIfNeeded() {
        guard !notificationsUnavailable else { return }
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
        guard !notificationsUnavailable else { return }
        let content = UNMutableNotificationContent()
        content.title = senderName
        content.body = String(text.prefix(120))
        content.sound = .default
        if totalUnread > 0 {
            content.badge = NSNumber(value: totalUnread)
        }
        content.userInfo = ["kind": "message", "selection": selectionKey(selection)]
        // Категория с инлайн-полем «Ответить» (быстрый ответ из уведомления)
        content.categoryIdentifier = Self.messageCategoryID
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
        guard !notificationsUnavailable else { return }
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

    /// Алерт ноды (батарея ниже порога / нода не слышна N часов): тап →
    /// панель ноды (selection в userInfo — как у сообщений, обработчик
    /// didReceive уже открывает чат/панель по selection)
    func notifyAlert(nodeName: String, body: String, nodeNum: UInt32) {
        guard !notificationsUnavailable else { return }
        let content = UNMutableNotificationContent()
        content.title = nodeName
        content.body = String(body.prefix(120))
        content.sound = .default
        content.userInfo = ["kind": "alert", "selection": selectionKey(.node(nodeNum))]
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Diagnostics.log("notifications: ошибка доставки алерта: \(error.localizedDescription)")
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
        // Инлайн-ответ: отправить текст в чат уведомления (приложение не
        // активируем — пользователь отвечает, не открывая окно)
        if response.actionIdentifier == Self.replyActionID,
           let selection = Self.decodeSelection(info["selection"] as? String),
           let text = (response as? UNTextInputNotificationResponse)?.userText
                .trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            DispatchQueue.main.async {
                Notifier.shared.onQuickReply?(selection, text)
            }
            completionHandler()
            return
        }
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
