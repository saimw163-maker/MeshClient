import Foundation
import SQLite3

/// Архив чатов: личные чаты (по номеру узла) и групповые (по индексу канала).
/// Ключи хранятся строками — так JSON надёжнее.
///
/// Формат JSON сохранён для миграции (chats.json → SQLite, ROADMAP 1.0.0 п.2):
/// старый файл декодруется и переносится в SQLite один раз.
struct ChatArchive: Codable {
    var direct: [String: [ChatMessage]] = [:]
    var channels: [String: [ChatMessage]] = [:]
    var reactions: [String: [Reaction]] = [:]
    /// Счётчики непрочитанных ("node:N"/"chan:N" → count).
    /// Опционально: в старых файлах формата поле отсутствует.
    var unread: [String: Int]? = nil
    /// Настройки нод (номера узлов строками): избранное / игнорируемые / заглушённые.
    /// Опционально: в старых файлах формата поля отсутствуют.
    var nodeFavorites: [String]? = nil
    var nodeIgnored: [String]? = nil
    var nodeMuted: [String]? = nil
    /// Заглушённые каналы (индексы): без уведомлений, сообщения остаются
    /// в истории. Опционально: в старых файлах формата поле отсутствует.
    var channelMuted: [Int]? = nil
    /// Настройки алертов нод (Настройки → Алерты): батарея ниже порога /
    /// нода не слышна N часов. Опционально: в старых файлах формата поля
    /// отсутствуют (дефолты: включено, только избранные, 20%, 24 ч).
    var alertsEnabled: Bool? = nil
    var alertsFavoritesOnly: Bool? = nil
    var batteryAlertThreshold: Int? = nil
    var notHeardAlertHours: Int? = nil
    /// Переключатель уведомления «новая нода в сети» (дефолт: вкл).
    var notifyAboutNewNodes: Bool? = nil
    /// Переключатель уведомления «нода пропала (не слышна N часов)».
    var notHeardAlertEnabled: Bool? = nil
    /// Номера нод, замеченные за все сессии (дедупликация алерта
    /// «нода появилась»).
    var knownNodes: [UInt32]? = nil
    /// Локальные заметки нод (номер узла строкой → текст).
    var nodeNotes: [String: String]? = nil
    /// Ручная (фиксированная) позиция своей ноды.
    var manualPosition: ManualPosition? = nil
    /// Показ позиционных рассылок каналов как сообщений в чатах каналов.
    var showChannelPositions: Bool? = nil
}

/// Пользовательские настройки нод (локальные + зеркалируются на рацию
/// admin-операциями favorite/ignored/muted)
public struct NodePrefs {
    public var favorites: Set<UInt32> = []
    public var ignored: Set<UInt32> = []
    public var muted: Set<UInt32> = []
    /// Локальные заметки нод (номер → текст): метки «чья это нода»
    public var notes: [UInt32: String] = [:]

    public init(favorites: Set<UInt32> = [], ignored: Set<UInt32> = [],
                muted: Set<UInt32> = [], notes: [UInt32: String] = [:]) {
        self.favorites = favorites
        self.ignored = ignored
        self.muted = muted
        self.notes = notes
    }
}

/// Результат загрузки архива (типизированный, без громоздких кортежей)
public struct LoadedArchive {
    public var direct: [UInt32: [ChatMessage]] = [:]
    public var channels: [Int32: [ChatMessage]] = [:]
    public var reactions: [String: [Reaction]] = [:]
    public var unread: [String: Int] = [:]
    public var nodePrefs = NodePrefs()
    /// Заглушённые каналы (индексы)
    public var mutedChannels: Set<Int32> = []
    /// Настройки алертов нод (Настройки → Алерты)
    public var alertsEnabled = true
    public var alertsFavoritesOnly = true
    public var batteryAlertThreshold = 20
    public var notHeardAlertHours = 24
    public var notifyAboutNewNodes = true
    public var notHeardAlertEnabled = true
    /// Номера нод, замеченные за все сессии (алерт «нода появилась»)
    public var knownNodes: Set<UInt32> = []
    /// Восстановленная ручная позиция (nil — не задавалась/сброшена)
    public var manualPosition: ManualPosition? = nil
    /// Восстановленная настройка показа позиционных рассылок каналов
    public var showChannelPositions: Bool = false
}

/// Хранилище истории чатов в SQLite (Application Support/MeshClient/chats.db).
///
/// ROADMAP 1.0.0 п.2 (этап A3): замена chats.json — crash-safe транзакционные
/// записи (вместо перезаписи файла целиком + .bak), индексированная выборка
/// (schema под пагинацию истории), одноразовая миграция chats.json → SQLite.
///
/// API-совместимость с JSON-версией сохранена: init(fileURL:) / load() /
/// save(...) / flushNow() + debounce записи. Ключи чатов — «node:N»/«chan:N»
/// (единый формат conv_key для messages/reactions/unread).
public final class ChatStore {
    /// chats.json — источник миграции (путь из init; после миграции файл
    /// переименовывается в chats.json.migrated и остаётся как резерв)
    private let fileURL: URL
    /// SQLite-база (chats.db рядом с chats.json)
    private let dbURL: URL
    private let queue = DispatchQueue(label: "meshclient.store", qos: .utility)
    /// Интервал debounce записи: save() в пределах интервала объединяются
    /// в одну запись (побеждает последнее состояние)
    private static let saveDebounceInterval: TimeInterval = 0.6
    private var pendingArchive: ChatArchive?
    private var pendingWrite: DispatchWorkItem?
    private var db: OpaquePointer?

    /// SQLITE_TRANSIENT (копировать строку) — bitcast -1 в destructor
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// fileURL — переопределение пути (юнит-тесты: временный файл вместо
    /// Application Support); nil — стандартный путь приложения. База SQLite
    /// — chats.db рядом с chats.json.
    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
            self.dbURL = fileURL.deletingPathExtension().appendingPathExtension("db")
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            return
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("MeshClient", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("chats.json")
        self.dbURL = dir.appendingPathComponent("chats.db")
    }

    // MARK: - SQLite helpers (все вызовы — на serial queue)

    private func dateToStr(_ d: Date) -> String { Self.isoFormatter.string(from: d) }

    private func strToDate(_ s: String?) -> Date {
        guard let s, let d = Self.isoFormatter.date(from: s) else { return Date() }
        return d
    }

    private func colText(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL,
              let p = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: p)
    }

    private func colInt(_ stmt: OpaquePointer?, _ i: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL else { return nil }
    return sqlite3_column_int64(stmt, i)
    }

    private func colDouble(_ stmt: OpaquePointer?, _ i: Int32) -> Double? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, i)
    }

    private func bindText(_ stmt: OpaquePointer?, _ i: Int32, _ s: String?) {
        if let s { sqlite3_bind_text(stmt, i, s, -1, Self.sqliteTransient) }
        else { sqlite3_bind_null(stmt, i) }
    }

    private func bindInt(_ stmt: OpaquePointer?, _ i: Int32, _ v: Int64?) {
        if let v { sqlite3_bind_int64(stmt, i, v) } else { sqlite3_bind_null(stmt, i) }
    }

    private func bindDouble(_ stmt: OpaquePointer?, _ i: Int32, _ v: Double?) {
        if let v { sqlite3_bind_double(stmt, i, v) } else { sqlite3_bind_null(stmt, i) }
    }

    @discardableResult
    private func dbExec(_ sql: String) -> Bool {
        guard let db else { return false }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            if let errMsg {
                Diagnostics.log("ChatStore: SQLite: \(String(cString: errMsg)) — \(sql)")
                sqlite3_free(errMsg)
            }
            return false
        }
        return true
    }

    @discardableResult
    private func dbRun(_ sql: String, _ bind: (OpaquePointer) -> Void) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            Diagnostics.log("ChatStore: prepare failed: \(sql)")
            return false
        }
        bind(stmt)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        if rc != SQLITE_DONE {
            Diagnostics.log("ChatStore: step failed (\(rc)): \(sql)")
            return false
        }
        return true
    }

    private func dbQuery(_ sql: String,
                         _ bind: (OpaquePointer) -> Void = { _ in },
                         _ row: (OpaquePointer) -> Void) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        bind(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
        sqlite3_finalize(stmt)
    }

    private func dbScalar(_ sql: String) -> String? {
        var result: String?
        dbQuery(sql) { stmt in result = colText(stmt, 0) }
        return result
    }

    /// Открыть базу + создать схему (идемпотентно)
    private func ensureDB() -> Bool {
        if db != nil { return true }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, let handle else {
            Diagnostics.log("ChatStore: не удалось открыть БД \(dbURL.path)")
            sqlite3_close(handle)
            return false
        }
        db = handle
        let schema = [
            """
            CREATE TABLE IF NOT EXISTS messages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                conv_key TEXT NOT NULL,
                packet_id INTEGER NOT NULL,
                from_node INTEGER NOT NULL,
                text TEXT NOT NULL,
                date TEXT NOT NULL,
                is_incoming INTEGER NOT NULL,
                status TEXT NOT NULL,
                channel_index INTEGER NOT NULL DEFAULT 0,
                reply_id INTEGER, lat REAL, lon REAL, alt INTEGER)
            """,
            "CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conv_key, id)",
            """
            CREATE TABLE IF NOT EXISTS reactions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                conv_key TEXT NOT NULL, emoji TEXT NOT NULL,
                from_node INTEGER NOT NULL, packet_id INTEGER NOT NULL,
                date TEXT NOT NULL, status TEXT NOT NULL)
            """,
            "CREATE INDEX IF NOT EXISTS idx_reactions_conv ON reactions(conv_key, id)",
            "CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
            "CREATE TABLE IF NOT EXISTS node_sets (set_name TEXT NOT NULL, node_num INTEGER NOT NULL, PRIMARY KEY (set_name, node_num))",
            "CREATE TABLE IF NOT EXISTS node_notes (node_num INTEGER PRIMARY KEY, note TEXT NOT NULL)",
        ]
        for sql in schema where !dbExec(sql) { return false }
        return true
    }

    // MARK: - Вставка строк

    @discardableResult
    private func insertMessage(_ convKey: String, _ m: ChatMessage) -> Bool {
        dbRun("INSERT INTO messages (conv_key, packet_id, from_node, text, date, is_incoming, status, channel_index, reply_id, lat, lon, alt) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)") { stmt in
            bindText(stmt, 1, convKey)
            bindInt(stmt, 2, Int64(m.packetID))
            bindInt(stmt, 3, Int64(m.fromNode))
            bindText(stmt, 4, m.text)
            bindText(stmt, 5, dateToStr(m.date))
            bindInt(stmt, 6, m.isIncoming ? 1 : 0)
            bindText(stmt, 7, m.status.rawValue)
            bindInt(stmt, 8, Int64(m.channelIndex))
            bindInt(stmt, 9, m.replyID.map(Int64.init))
            bindDouble(stmt, 10, m.latitude)
            bindDouble(stmt, 11, m.longitude)
            bindInt(stmt, 12, m.altitude.map(Int64.init))
        }
    }

    @discardableResult
    private func insertReaction(_ convKey: String, _ r: Reaction) -> Bool {
        dbRun("INSERT INTO reactions (conv_key, emoji, from_node, packet_id, date, status) VALUES (?,?,?,?,?,?)") { stmt in
            bindText(stmt, 1, convKey)
            bindText(stmt, 2, r.emoji)
            bindInt(stmt, 3, Int64(r.fromNode))
            bindInt(stmt, 4, Int64(r.packetID))
            bindText(stmt, 5, dateToStr(r.date))
            bindText(stmt, 6, r.status.rawValue)
        }
    }

    @discardableResult
    private func insertSetting(_ key: String, _ value: String) -> Bool {
        dbRun("INSERT OR REPLACE INTO settings (key, value) VALUES (?,?)") { stmt in
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
        }
    }

    @discardableResult
    private func insertNodeSet(_ name: String, _ num: Int64) -> Bool {
        dbRun("INSERT OR REPLACE INTO node_sets (set_name, node_num) VALUES (?,?)") { stmt in
            bindText(stmt, 1, name)
            bindInt(stmt, 2, num)
        }
    }

    @discardableResult
    private func insertNodeNote(_ num: Int64, _ note: String) -> Bool {
        dbRun("INSERT OR REPLACE INTO node_notes (node_num, note) VALUES (?,?)") { stmt in
            bindInt(stmt, 1, num)
            bindText(stmt, 2, note)
        }
    }

    // MARK: - Миграция chats.json → SQLite (одноразовая, транзакционная)

    private var backupURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("json.bak")
    }

    private var migratedURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("json.migrated")
    }

    /// Данные chats.json или откат на .bak (как в JSON-версии) — для миграции
    private func loadableData() -> Data? {
        if let d = try? Data(contentsOf: fileURL) {
            if (try? JSONDecoder.isoDate.decode(ChatArchive.self, from: d)) != nil
                || (try? JSONDecoder.isoDate.decode([String: [ChatMessage]].self, from: d)) != nil {
                return d
            }
        }
        return try? Data(contentsOf: backupURL)
    }

    private func dbIsEmpty() -> Bool {
        if let c = dbScalar("SELECT COUNT(*) FROM messages"), c != "0" { return false }
        if let c = dbScalar("SELECT COUNT(*) FROM settings"), c != "0" { return false }
        return true
    }

    /// Перенести chats.json в SQLite, если база пуста и есть JSON. Успех →
    /// флаг __migrated_json + переименование JSON в .migrated (резерв, не
    /// удаляем). Сбой транзакции → ROLLBACK, JSON нетронут (повтор в
    /// следующий запуск).
    private func migrateFromJSONIfNeeded() {
        if dbScalar("SELECT value FROM settings WHERE key='__migrated_json'") == "1" { return }
        if !dbIsEmpty() { return }
        guard let data = loadableData() else { return }   // нет JSON — чистая установка

        var archive: ChatArchive?
        if let a = try? JSONDecoder.isoDate.decode(ChatArchive.self, from: data) {
            archive = a
        } else if let legacy = try? JSONDecoder.isoDate.decode([String: [ChatMessage]].self, from: data) {
            // Старый формат: [String(nodeNum): [ChatMessage]] → direct
            var a = ChatArchive()
            var direct: [String: [ChatMessage]] = [:]
            for (key, value) in legacy where UInt32(key) != nil { direct[key] = value }
            a.direct = direct
            archive = a
        }
        guard let arch = archive else {
            Diagnostics.log("ChatStore: миграция — JSON не декодируется, оставляю как есть")
            return
        }

        dbExec("BEGIN TRANSACTION")
        let ok = writeAllLocked(arch)
        if ok, dbExec("INSERT OR REPLACE INTO settings (key, value) VALUES ('__migrated_json', '1')"),
           dbExec("COMMIT") {
            try? FileManager.default.removeItem(at: migratedURL)
            try? FileManager.default.moveItem(at: fileURL, to: migratedURL)
            Diagnostics.log("ChatStore: chats.json мигрирован в \(dbURL.lastPathComponent)")
        } else {
            dbExec("ROLLBACK")
            Diagnostics.log("ChatStore: транзакция миграции не удалась — JSON нетронут")
        }
    }

    // MARK: - Публичный API

    /// Загружает архив из SQLite (выполняет отложенную запись и миграцию)
    public func load() -> LoadedArchive {
        queue.sync {
            flushPendingLocked()
            guard ensureDB() else { return LoadedArchive() }
            migrateFromJSONIfNeeded()
            return readArchive()
        }
    }

    public func save(direct: [UInt32: [ChatMessage]], channels: [Int32: [ChatMessage]],
                     reactions: [String: [Reaction]], unread: [String: Int],
                     prefs: NodePrefs, manualPosition: ManualPosition? = nil,
                     showChannelPositions: Bool = false,
                     channelMuted: Set<Int32> = [],
                     alertsEnabled: Bool = true,
                     alertsFavoritesOnly: Bool = true,
                     batteryAlertThreshold: Int = 20,
                     notHeardAlertHours: Int = 24,
                     knownNodes: Set<UInt32> = [],
                     notifyAboutNewNodes: Bool = true,
                     notHeardAlertEnabled: Bool = true) {
        var archive = ChatArchive()
        archive.direct = Dictionary(uniqueKeysWithValues: direct.map { (String($0.key), $0.value) })
        archive.channels = Dictionary(uniqueKeysWithValues: channels.map { (String($0.key), $0.value) })
        archive.reactions = reactions
        archive.unread = unread.isEmpty ? nil : unread
        archive.nodeFavorites = prefs.favorites.isEmpty ? nil : prefs.favorites.map(String.init).sorted()
        archive.nodeIgnored = prefs.ignored.isEmpty ? nil : prefs.ignored.map(String.init).sorted()
        archive.nodeMuted = prefs.muted.isEmpty ? nil : prefs.muted.map(String.init).sorted()
        archive.channelMuted = channelMuted.isEmpty ? nil : channelMuted.map(Int.init).sorted()
        archive.alertsEnabled = alertsEnabled
        archive.alertsFavoritesOnly = alertsFavoritesOnly
        archive.batteryAlertThreshold = batteryAlertThreshold
        archive.notHeardAlertHours = notHeardAlertHours
        archive.notifyAboutNewNodes = notifyAboutNewNodes
        archive.notHeardAlertEnabled = notHeardAlertEnabled
        archive.knownNodes = knownNodes.isEmpty ? nil : knownNodes.map { $0 }.sorted()
        archive.nodeNotes = prefs.notes.isEmpty ? nil
            : Dictionary(uniqueKeysWithValues: prefs.notes.map { (String($0.key), $0.value) })
        archive.manualPosition = manualPosition
        archive.showChannelPositions = showChannelPositions ? true : nil
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingWrite?.cancel()
            self.pendingArchive = archive
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingWrite = nil
                self.pendingArchive = nil
                self.writeToDisk(archive)
            }
            self.pendingWrite = work
            self.queue.asyncAfter(deadline: .now() + Self.saveDebounceInterval, execute: work)
        }
    }

    /// Принудительно записать отложенное сохранение (важные моменты сессии —
    /// например, обрыв соединения; load() вызывает сброс автоматически)
    public func flushNow() {
        queue.sync { flushPendingLocked() }
    }

    private func flushPendingLocked() {
        pendingWrite?.cancel()
        pendingWrite = nil
        if let archive = pendingArchive {
            pendingArchive = nil
            writeToDisk(archive)
        }
    }

    /// Записать архив в SQLite (транзакционная полная замена)
    private func writeToDisk(_ archive: ChatArchive) {
        guard ensureDB() else { return }
        dbExec("BEGIN TRANSACTION")
        let ok = writeAllLocked(archive)
        if ok {
            dbExec("COMMIT")
        } else {
            dbExec("ROLLBACK")
        }
    }

    /// Полная замена содержимого (вызывается под открытой транзакцией):
    /// messages/reactions — DELETE + INSERT; settings — INSERT OR REPLACE
    /// (флаг __migrated_json сохраняется); node_sets/node_notes — перезапись.
    private func writeAllLocked(_ archive: ChatArchive) -> Bool {
        var ok = true
        ok = dbExec("DELETE FROM messages") && ok
        ok = dbExec("DELETE FROM reactions") && ok
        for (key, msgs) in archive.direct {
            for m in msgs { ok = insertMessage("node:\(key)", m) && ok }
        }
        for (key, msgs) in archive.channels {
            for m in msgs { ok = insertMessage("chan:\(key)", m) && ok }
        }
        for (key, rs) in archive.reactions {
            for r in rs { ok = insertReaction(key, r) && ok }
        }
        ok = insertSetting("alertsEnabled", (archive.alertsEnabled ?? true) ? "1" : "0") && ok
        ok = insertSetting("alertsFavoritesOnly", (archive.alertsFavoritesOnly ?? true) ? "1" : "0") && ok
        ok = insertSetting("batteryAlertThreshold", String(archive.batteryAlertThreshold ?? 20)) && ok
        ok = insertSetting("notHeardAlertHours", String(archive.notHeardAlertHours ?? 24)) && ok
        ok = insertSetting("notifyAboutNewNodes", (archive.notifyAboutNewNodes ?? true) ? "1" : "0") && ok
        ok = insertSetting("notHeardAlertEnabled", (archive.notHeardAlertEnabled ?? true) ? "1" : "0") && ok
        ok = insertSetting("showChannelPositions", (archive.showChannelPositions ?? false) ? "1" : "0") && ok
        if let mp = archive.manualPosition {
            var s = "\(mp.latitude),\(mp.longitude)"
            if let alt = mp.altitude { s += ",\(alt)" }
            ok = insertSetting("manual_position", s) && ok
        } else {
            // Сброс позиции: удалить ключ — иначе старое значение переживёт
            // save(manualPosition: nil) (INSERT OR REPLACE не стирает отсутствие)
            ok = dbExec("DELETE FROM settings WHERE key='manual_position'") && ok
        }
        dbExec("DELETE FROM settings WHERE key LIKE 'unread:%'")
        for (key, count) in archive.unread ?? [:] where count > 0 {
            ok = insertSetting("unread:\(key)", String(count)) && ok
        }
        dbExec("DELETE FROM node_sets")
        for n in archive.nodeFavorites ?? [] { ok = insertNodeSet("favorites", Int64(n) ?? 0) && ok }
        for n in archive.nodeIgnored ?? [] { ok = insertNodeSet("ignored", Int64(n) ?? 0) && ok }
        for n in archive.nodeMuted ?? [] { ok = insertNodeSet("muted", Int64(n) ?? 0) && ok }
        for n in archive.knownNodes ?? [] { ok = insertNodeSet("known", Int64(n)) && ok }
        for c in archive.channelMuted ?? [] { ok = insertNodeSet("chan_muted", Int64(c)) && ok }
        dbExec("DELETE FROM node_notes")
        for (key, note) in archive.nodeNotes ?? [:] {
            if let n = UInt32(key) { ok = insertNodeNote(Int64(n), note) && ok }
        }
        return ok
    }

    /// Прочитать архив из SQLite
    private func readArchive() -> LoadedArchive {
        var loaded = LoadedArchive()
        dbQuery("SELECT conv_key, packet_id, from_node, text, date, is_incoming, status, channel_index, reply_id, lat, lon, alt FROM messages ORDER BY conv_key, id") { stmt in
            guard let convKey = colText(stmt, 0) else { return }
            let msg = ChatMessage(
                packetID: UInt32(exactly: colInt(stmt, 1) ?? 0) ?? 0,
                fromNode: UInt32(exactly: colInt(stmt, 2) ?? 0) ?? 0,
                text: colText(stmt, 3) ?? "",
                date: strToDate(colText(stmt, 4)),
                isIncoming: (colInt(stmt, 5) ?? 0) != 0,
                status: MessageStatus(rawValue: colText(stmt, 6) ?? "") ?? .delivered,
                channelIndex: Int32(exactly: colInt(stmt, 7) ?? 0) ?? 0,
                replyID: colInt(stmt, 8).flatMap { UInt32(exactly: $0) },
                latitude: colDouble(stmt, 9),
                longitude: colDouble(stmt, 10),
                altitude: colInt(stmt, 11).flatMap { Int32(exactly: $0) })
            if convKey.hasPrefix("node:") {
                if let num = UInt32(convKey.dropFirst(5)) { loaded.direct[num, default: []].append(msg) }
            } else if convKey.hasPrefix("chan:") {
                if let idx = Int32(convKey.dropFirst(5)) { loaded.channels[idx, default: []].append(msg) }
            }
        }
        dbQuery("SELECT conv_key, emoji, from_node, packet_id, date, status FROM reactions ORDER BY conv_key, id") { stmt in
            guard let convKey = colText(stmt, 0) else { return }
            let r = Reaction(
                emoji: colText(stmt, 1) ?? "",
                fromNode: UInt32(exactly: colInt(stmt, 2) ?? 0) ?? 0,
                packetID: UInt32(exactly: colInt(stmt, 3) ?? 0) ?? 0,
                date: strToDate(colText(stmt, 4)),
                status: MessageStatus(rawValue: colText(stmt, 5) ?? "") ?? .delivered)
            loaded.reactions[convKey, default: []].append(r)
        }
        dbQuery("SELECT key, value FROM settings") { stmt in
            guard let key = colText(stmt, 0), let value = colText(stmt, 1) else { return }
            if key.hasPrefix("unread:") {
                if let count = Int(value), count > 0 { loaded.unread[String(key.dropFirst(7))] = count }
                return
            }
            switch key {
            case "alertsEnabled": loaded.alertsEnabled = value == "1"
            case "alertsFavoritesOnly": loaded.alertsFavoritesOnly = value == "1"
            case "batteryAlertThreshold": loaded.batteryAlertThreshold = Int(value) ?? 20
            case "notHeardAlertHours": loaded.notHeardAlertHours = Int(value) ?? 24
            case "notifyAboutNewNodes": loaded.notifyAboutNewNodes = value == "1"
            case "notHeardAlertEnabled": loaded.notHeardAlertEnabled = value == "1"
            case "showChannelPositions": loaded.showChannelPositions = value == "1"
            case "manual_position":
                let parts = value.split(separator: ",")
                if parts.count >= 2, let lat = Double(parts[0]), let lon = Double(parts[1]) {
                    let alt = parts.count >= 3 ? Int32(parts[2]) : nil
                    loaded.manualPosition = ManualPosition(latitude: lat, longitude: lon, altitude: alt)
                }
            default: break
            }
        }
        dbQuery("SELECT set_name, node_num FROM node_sets") { stmt in
            guard let name = colText(stmt, 0), let num = colInt(stmt, 1) else { return }
            switch name {
            case "favorites": if let n = UInt32(exactly: num) { loaded.nodePrefs.favorites.insert(n) }
            case "ignored": if let n = UInt32(exactly: num) { loaded.nodePrefs.ignored.insert(n) }
            case "muted": if let n = UInt32(exactly: num) { loaded.nodePrefs.muted.insert(n) }
            case "known": if let n = UInt32(exactly: num) { loaded.knownNodes.insert(n) }
            case "chan_muted": if let i = Int32(exactly: num) { loaded.mutedChannels.insert(i) }
            default: break
            }
        }
        dbQuery("SELECT node_num, note FROM node_notes") { stmt in
            guard let num = colInt(stmt, 0), let note = colText(stmt, 1),
                  let n = UInt32(exactly: num), !note.isEmpty else { return }
            loaded.nodePrefs.notes[n] = note
        }
        return loaded
    }
}

private extension JSONDecoder {
    static var isoDate: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}