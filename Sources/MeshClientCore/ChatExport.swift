import Foundation

/// Экспорт истории чатов (фича 0.10.0): построители трёх форматов
/// (JSON / CSV / HTML) из снапшота переписки.
///
/// Слой намеренно «чистый»: только Foundation, без MeshSession/AppKit —
/// логику удобно покрыть юнит-тестами и держать паритет с Android
/// (ChatExport.kt). UI (ChatView/GroupChatView/SettingsView и их Android
/// аналоги) собирают `ChatExport.Snapshot` из опубликованного состояния
/// сессии и вызывает построители.
///
/// Осознанное решение: tapback-реакции НЕ экспортируются. Реакции — это
    /// отдельная сущность (свой packetID, своя доставка/статус), завязанная на
/// конкретное сообщение; в выгружаемых форматах они не несут смысла и
/// только усложнили бы схему. Если понадобится — добавим отдельным полем.
public enum ChatExport {

    /// Имя приложения в шапке экспорта (паритет с Android)
    public static let appName = "MeshClient"

    // MARK: - Входной снапшот

    /// Тип чата в экспорте: личный (по номеру узла) или групповой (канал)
    public enum ChatKind: String {
        case direct
        case channel
    }

    /// Один чат в выгрузке: тип, цель (номер узла / индекс канала),
    /// заголовок и сообщения в хронологическом порядке.
    public struct Chat {
        public var kind: ChatKind
        /// Номер узла (личный) или индекс канала (групповой)
        public var target: Int
        /// Человекочитаемый заголовок: имя ноды / !hex или имя канала / «Канал N»
        public var title: String
        public var messages: [ChatMessage]

        public init(kind: ChatKind, target: Int, title: String, messages: [ChatMessage]) {
            self.kind = kind
            self.target = target
            self.title = title
            self.messages = messages
        }
    }

    /// Снапшот данных для экспорта. Собирается из состояния сессии;
    /// все словари — плоские отображения «ключ → значение».
    public struct Snapshot {
        /// Личные чаты: номер узла → сообщения
        public var direct: [UInt32: [ChatMessage]]
        /// Групповые чаты: индекс канала → сообщения
        public var channels: [Int32: [ChatMessage]]
        /// Имена нод: номер → displayName (или !hex, если имени нет)
        public var nodeNames: [UInt32: String]
        /// Имена каналов: индекс → имя (или «Канал N», если имени нет)
        public var channelNames: [Int32: String]
        /// Номер своей ноды (для флага `own`)
        public var myNodeNum: UInt32

        public init(direct: [UInt32: [ChatMessage]] = [:],
                    channels: [Int32: [ChatMessage]] = [:],
                    nodeNames: [UInt32: String] = [:],
                    channelNames: [Int32: String] = [:],
                    myNodeNum: UInt32 = 0) {
            self.direct = direct
            self.channels = channels
            self.nodeNames = nodeNames
            self.channelNames = channelNames
            self.myNodeNum = myNodeNum
        }
    }

    // MARK: - Сборка снапшота из состояния сессии

    /// Собрать снапшот из «сырых» коллекций сессии, извлекая имена нод и
    /// каналов. Порядок чатов детерминирован: сначала личные (по возрастанию
    /// номера узла), затем каналы (по возрастанию индекса).
    public static func makeSnapshot(direct: [UInt32: [ChatMessage]],
                                    channels: [Int32: [ChatMessage]],
                                    nodes: [UInt32: MeshNode],
                                    channelInfos: [Int32: ChannelInfo],
                                    myNodeNum: UInt32) -> Snapshot {
        var nodeNames: [UInt32: String] = [:]
        for (num, node) in nodes {
            nodeNames[num] = node.displayName
        }
        var channelNames: [Int32: String] = [:]
        for (index, info) in channelInfos {
            // Пустое имя канала считаем «без имени» → «Канал N»
            channelNames[index] = info.name.isEmpty ? "Канал \(index)" : info.name
        }
        return Snapshot(direct: direct, channels: channels,
                        nodeNames: nodeNames, channelNames: channelNames,
                        myNodeNum: myNodeNum)
    }

    /// Развернуть снапшот в упорядоченный список чатов (личные → каналы).
    public static func orderedChats(from snapshot: Snapshot) -> [Chat] {
        var chats: [Chat] = []
        for num in snapshot.direct.keys.sorted() {
            let title = snapshot.nodeNames[num] ?? nodeIDString(num)
            chats.append(Chat(kind: .direct, target: Int(num),
                              title: title, messages: snapshot.direct[num] ?? []))
        }
        for index in snapshot.channels.keys.sorted() {
            let title = snapshot.channelNames[index] ?? "Канал \(index)"
            chats.append(Chat(kind: .channel, target: Int(index),
                              title: title, messages: snapshot.channels[index] ?? []))
        }
        return chats
    }

    /// Короткий ID ноды вида !a1b2c3d4 (зеркало MeshNode.nodeIDString)
    public static func nodeIDString(_ num: UInt32) -> String {
        String(format: "!%08x", num)
    }

    // MARK: - Форматтеры даты

    /// ISO8601 (UTC, с секундами): «2026-12-22T04:31:02Z» — для JSON/CSV
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Читаемая дата для HTML-шапки
    private static let htmlDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    // MARK: - Единая точка вызова

    /// Формат выгрузки (паритет с Android ChatExport.Format)
    public enum Format: String, CaseIterable {
        case json
        case csv
        case html

        /// Расширение файла (без точки)
        public var fileExtension: String { rawValue }
    }

    /// Собрать данные экспорта в выбранном формате (UTF-8). Единая точка
    /// вызова для UI: формат → соответствующий построитель.
    public static func data(_ snapshot: Snapshot, format: Format,
                            version: String, exportedAt: Date) -> Data {
        switch format {
        case .json: return json(snapshot: snapshot, version: version, exportedAt: exportedAt)
        case .csv: return csv(snapshot: snapshot, version: version, exportedAt: exportedAt)
        case .html: return html(snapshot: snapshot, version: version, exportedAt: exportedAt)
        }
    }

    // MARK: - JSON

    /// Собрать JSON-экспорт (pretty-printed, отсортированные ключи —
    /// детерминированный вывод для тестов).
    public static func json(snapshot: Snapshot, version: String, exportedAt: Date) -> Data {
        var chatsArray: [[String: Any]] = []
        for chat in orderedChats(from: snapshot) {
            var messages: [[String: Any]] = []
            for m in chat.messages {
                messages.append(jsonObject(for: m, snapshot: snapshot))
            }
            chatsArray.append([
                "kind": chat.kind.rawValue,
                "target": chat.target,
                "title": chat.title,
                "messages": messages,
            ])
        }
        let root: [String: Any] = [
            "exportedAt": isoFormatter.string(from: exportedAt),
            "app": appName,
            "version": version,
            "chats": chatsArray,
        ]
        // .sortedKeys — детерминированный порядок ключей (стабильный вывод)
        return (try? JSONSerialization.data(withJSONObject: root,
                                            options: [.prettyPrinted, .sortedKeys]))
            ?? Data("{}".utf8)
    }

    /// Словарь одного сообщения для JSON (опциональные поля добавляются
    /// только когда они есть).
    private static func jsonObject(for m: ChatMessage, snapshot: Snapshot) -> [String: Any] {
        var obj: [String: Any] = [
            "date": isoFormatter.string(from: m.date),
            "from": Int(m.fromNode),
            "fromName": snapshot.nodeNames[m.fromNode] ?? nodeIDString(m.fromNode),
            "own": (m.fromNode == snapshot.myNodeNum),
            "text": m.text,
            "status": m.status.rawValue,
            "channel": Int(m.channelIndex),
        ]
        if let replyID = m.replyID {
            obj["replyTo"] = Int(replyID)
        }
        if let latitude = m.latitude {
            obj["lat"] = latitude
        }
        if let longitude = m.longitude {
            obj["lon"] = longitude
        }
        if let altitude = m.altitude {
            obj["alt"] = Int(altitude)
        }
        return obj
    }

    // MARK: - CSV

    /// Собрать CSV-экспорт (RFC 4180): заголовок
    /// `chat,kind,target,date,from,from_name,own,text`, по строке на
    /// сообщение. Разделитель строк — CRLF (RFC 4180), кавычки/запятые/
    /// переводы строк экранируются.
    public static func csv(snapshot: Snapshot, version: String, exportedAt: Date) -> Data {
        var lines: [String] = ["chat,kind,target,date,from,from_name,own,text"]
        for chat in orderedChats(from: snapshot) {
            for m in chat.messages {
                let row = [
                    chat.title,
                    chat.kind.rawValue,
                    String(chat.target),
                    isoFormatter.string(from: m.date),
                    String(m.fromNode),
                    snapshot.nodeNames[m.fromNode] ?? nodeIDString(m.fromNode),
                    (m.fromNode == snapshot.myNodeNum) ? "true" : "false",
                    m.text,
                ].map(csvEscape).joined(separator: ",")
                lines.append(row)
            }
        }
        // CRLF — стандарт RFC 4180 для разделителя строк
        let body = lines.joined(separator: "\r\n")
        return Data((body + "\r\n").utf8)
    }

    /// Экранирование поля CSV по RFC 4180: поле берётся в кавычки, если
    /// содержит кавычку, запятую или перевод строки; кавычки удваиваются.
    public static func csvEscape(_ field: String) -> String {
        if field.contains("\"") || field.contains(",") || field.contains("\n") || field.contains("\r") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }

    // MARK: - HTML

    /// Собрать самодостаточную HTML-страницу (inline CSS, без JS): шапка с
    /// датой экспорта, секция на каждый чат, сообщения «пузырями». Все
    /// пользовательские данные экранируются.
    public static func html(snapshot: Snapshot, version: String, exportedAt: Date) -> Data {
        let chats = orderedChats(from: snapshot)
        var body = ""
        body += "<header>\n"
        body += "<h1>\(escape(appName)) — экспорт истории чатов</h1>\n"
        body += "<p class=\"meta\">Экспортировано: \(escape(htmlDateFormatter.string(from: exportedAt)))"
        body += " · версия \(escape(version))</p>\n"
        body += "</header>\n"

        if chats.isEmpty {
            body += "<p class=\"empty\">История пуста — экспортировать нечего.</p>\n"
        }

        for chat in chats {
            let kindLabel = chat.kind == .direct ? "личный чат" : "групповой чат"
            body += "<section class=\"chat\">\n"
            body += "<h2>\(escape(chat.title)) <span class=\"kind\">\(escape(kindLabel))</span></h2>\n"
            if chat.messages.isEmpty {
                body += "<p class=\"empty\">Сообщений нет.</p>\n"
            }
            for m in chat.messages {
                let own = (m.fromNode == snapshot.myNodeNum)
                let bubbleClass = own ? "msg own" : "msg incoming"
                let fromName = snapshot.nodeNames[m.fromNode] ?? nodeIDString(m.fromNode)
                let dateText = isoFormatter.string(from: m.date)
                body += "<div class=\"\(bubbleClass)\">\n"
                body += "<div class=\"author\">\(escape(own ? "Вы" : fromName))"
                body += " <span class=\"date\">\(escape(dateText))</span></div>\n"
                body += "<div class=\"text\">\(escape(m.text))</div>\n"
                body += "</div>\n"
            }
            body += "</section>\n"
        }

        let html = """
        <!DOCTYPE html>
        <html lang="ru">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(appName)) — экспорт истории чатов</title>
        <style>
        :root { color-scheme: light dark; }
        body { font-family: -apple-system, system-ui, sans-serif; margin: 0; padding: 24px;
               background: #f2f5f7; color: #1c2b3a; }
        header h1 { font-size: 22px; margin: 0 0 4px; }
        .meta { color: #6b7c8a; font-size: 13px; margin: 0 0 20px; }
        .chat { background: #ffffff; border-radius: 12px; padding: 16px 18px; margin-bottom: 18px;
                box-shadow: 0 1px 3px rgba(0,0,0,0.08); }
        .chat h2 { font-size: 17px; margin: 0 0 12px; }
        .kind { font-size: 12px; font-weight: normal; color: #6b7c8a; margin-left: 8px; }
        .msg { border-radius: 10px; padding: 8px 12px; margin: 6px 0; max-width: 78%; }
        .msg.incoming { background: #eef2f5; }
        .msg.own { background: #d9fdd3; margin-left: auto; }
        .author { font-size: 12px; font-weight: 600; margin-bottom: 2px; }
        .date { font-weight: normal; color: #6b7c8a; margin-left: 6px; }
        .text { font-size: 14px; white-space: pre-wrap; word-break: break-word; }
        .empty { color: #6b7c8a; font-size: 14px; }
        @media (prefers-color-scheme: dark) {
          body { background: #0f1923; color: #e6edf3; }
          .chat { background: #16202b; }
          .msg.incoming { background: #22303d; }
          .msg.own { background: #0b4a2f; }
        }
        </style>
        </head>
        <body>
        \(body)</body>
        </html>
        """
        return Data(html.utf8)
    }

    /// Экранирование HTML-спецсимволов (защита от XSS/поломки разметки)
    public static func escape(_ s: String) -> String {
        var out = s
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        out = out.replacingOccurrences(of: "'", with: "&#39;")
        return out
    }
}
