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
    /// Конфигурация каналов (имена/роли/uplink — без PSK, 0.13.1): каналы
    /// последнего полного config-дампа; pskKnown=false (восстановлены без
    /// ключа до следующего дампа)
    public var channelInfos: [ChannelInfo] = []
    /// Восстановленная ручная позиция (nil — не задавалась/сброшена)
    public var manualPosition: ManualPosition? = nil
    /// Восстановленная настройка показа позиционных рассылок каналов
    public var showChannelPositions: Bool = false
    /// Ноды из таблицы nodes: последние известные имена и геопозиции
    /// (персистятся между сессиями; дамп рации при подключении обновляет)
    public var nodes: [UInt32: MeshNode] = [:]
    /// Офлайн-очередь отправки (0.15.0 §3, схема v6): сообщения, отправленные
    /// в офлайне, переживают рестарт приложения — сессия восстанавливает
    /// очередь при init и сбрасывает при подключении
    public var offlineSends: [ChatStore.OfflineSendRecord] = []
    /// Пагинация истории (0.16.0 §1, схема v7): для каждого чата с
    /// сообщениями — rowid самой старой загруженной строки (окно load());
    /// сессия использует как курсор «загрузить более старые» (messagesPage)
    public var messageCursors: [String: Int64] = [:]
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
    /// Ноды для отложенной записи (nil — таблицу nodes не трогать)
    private var pendingNodes: [MeshNode]?
    /// Отложенная запись конфигурации каналов (nil — таблицу channels не
    /// трогать; сессия передаёт только при configReady — см. save())
    private var pendingChannelInfos: [ChannelInfo]?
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
    ///
    /// Шифрование at rest (долг D2): персистентный chats.db — контейнер
    /// MCHDBE1; рабочий открытый SQLite — chats.db.work (время работы
    /// приложения). encryption nil → ChatStore.defaultEncryption (прод —
    /// .keychain; юнит-тесты выставляют .none один раз при старте).
    public init(fileURL: URL? = nil, encryption: StoreEncryption? = nil) {
        self.encryption = encryption ?? ChatStore.defaultEncryption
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

    /// Режим по умолчанию: .keychain (прод). Юнит-тесты (MeshCTests)
    /// выставляют .none один раз при старте — существующие вызовы
    /// ChatStore(fileURL:) не трогают; D2-тесты передают .cipher(...) явно.
    public static var defaultEncryption: StoreEncryption = .keychain

    /// Режим шифрования этого хранилища (долг D2)
    private let encryption: StoreEncryption
    /// Рабочий открытый SQLite (chats.db.work) — в режимах шифрования;
    /// в .none открывается сам dbURL (поведение как до D2)
    private var workURL: URL {
        dbURL.appendingPathExtension("work")
    }
    /// Путь открытого SQLite (устанавливает prepareDBFile)
    private var dbOpenPath: URL?
    /// Активный шир (ключ/.cipher); nil — режим .none или prepare не удался
    private var activeCipher: DbCipher?
    /// Шифрование активно: синхронизации контейнера разрешены. false —
    /// .none или fail-open (миграция на шифрование не удалась — открытый
    /// файл не шифруем на месте; повтор при следующем запуске)
    private var encryptionActive = false
    /// Новая БД: контейнер синхронизировать после установки схемы
    private var pendingFirstSync = false
    private let sharedKeychainCipher = KeychainDbCipher()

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

    private func colData(_ stmt: OpaquePointer?, _ i: Int32) -> Data? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(stmt, i) else { return nil }
        let len = sqlite3_column_bytes(stmt, i)
        return len > 0 ? Data(bytes: bytes, count: Int(len)) : Data()
    }

    private func bindData(_ stmt: OpaquePointer?, _ i: Int32, _ v: Data?) {
        if let v, !v.isEmpty {
            v.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, i, raw.baseAddress, Int32(v.count), Self.sqliteTransient)
            }
        } else {
            sqlite3_bind_null(stmt, i)
        }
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
        // Шифрование at rest (долг D2): подготовить файл (дешифровка/миграция/
        // новый) до открытия SQLite. Ошибка — false (load() ставит loadFailed:
        // запись пропускается, данные на диске целы)
        guard prepareDBFile() else { return false }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbOpenPath?.path ?? dbURL.path, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, let handle else {
            Diagnostics.log("ChatStore: не удалось открыть БД \(dbOpenPath?.path ?? dbURL.path)")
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
            """
            CREATE TABLE IF NOT EXISTS nodes (
                node_num INTEGER PRIMARY KEY,
                long_name TEXT NOT NULL DEFAULT '',
                short_name TEXT NOT NULL DEFAULT '',
                latitude REAL, longitude REAL, alt INTEGER,
                last_heard TEXT)
            """,
            // Якорь версии для будущих ALTER TABLE-миграций (паритет с
            // Android; ревью 0.11.0, finding 5)
            "PRAGMA user_version = 1",
        ]
        for sql in schema where !dbExec(sql) { return false }
        guard migrateIfNeeded() else { return false }
        installSchemaDocs()
        // Новая зашифрованная БД: контейнер — сразу (и до первого сообщения)
        if pendingFirstSync {
            pendingFirstSync = false
            syncContainerLocked()
        }
        return true
    }

    // MARK: - Шифрование at rest (долг D2)

    /// Подготовка файла БД перед открытием (вызывается из ensureDB на serial
    /// очереди — до первого SQLite-оператора):
    /// - .none — открываем dbURL как раньше (чистый SQLite, поведение до D2);
    /// - контейнер MCHDBE1 есть — дешифруем в рабочий файл (атомарно);
    /// - открытый legacy-файл — миграция: контейнер (с верификацией) вместо
    ///   открытого файла, открытые байты в рабочий файл; сбой шифра/ключа —
    ///   fail-open (открытый файл как раньше; миграция повторится);
    /// - файла нет — новая БД: рабочий файл создаст SQLite, контейнер
    ///   синхронизируется после установки схемы (pendingFirstSync).
    /// Ошибка дешифровки/нераспознанный файл — false: ensureDB не откроет БД,
    /// load() поставит loadFailed (защита от потери данных — save пропускается).
    private func prepareDBFile() -> Bool {
        if dbOpenPath != nil { return true } // уже подготовлено (идемпотентно;
        // ensureDB зовётся многократно; неудача — повтор при след. load())
        switch encryption {
        case .none:
            dbOpenPath = dbURL
            return true
        case .keychain:
            activeCipher = sharedKeychainCipher
        case .cipher(let cipher):
            activeCipher = cipher
        }
        guard let cipher = activeCipher else { return false }
        encryptionActive = true

        let fm = FileManager.default
        if fm.fileExists(atPath: dbURL.path),
           let data = try? Data(contentsOf: dbURL) {
            if DbContainer.isContainer(data) {
                do {
                    let plain = try cipher.decrypt(data)
                    try plain.write(to: workURL, options: .atomic)
                    dbOpenPath = workURL
                    return true
                } catch {
                    Diagnostics.log("ChatStore: дешифровка БД не удалась — \(error) (данные на диске целы; запись пропускается до починки)")
                    return false
                }
            } else if DbContainer.isPlaintextSqlite(data) {
                do {
                    let container = try cipher.encrypt(data)
                    // Верификация миграции: дешифровка контейнера == открытые байты
                    guard try cipher.decrypt(container) == data else {
                        throw DbCipherError.authenticationFailed
                    }
                    try container.write(to: dbURL, options: .atomic)
                    try data.write(to: workURL, options: .atomic)
                    dbOpenPath = workURL
                    Diagnostics.log("ChatStore: открытая БД мигрирована в зашифрованный контейнер \(dbURL.lastPathComponent)")
                    return true
                } catch {
                    // Fail-open: ключ/шир недоступен — работаем с открытым
                    // файлом как раньше; синхронизации отключены (открытый
                    // файл не шифруем на месте); миграция — при след. запуске
                    Diagnostics.log("ChatStore: миграция на шифрование не удалась — \(error); работаем открытым файлом до починки")
                    encryptionActive = false
                    activeCipher = nil
                    dbOpenPath = dbURL
                    return true
                }
            } else {
                Diagnostics.log("ChatStore: файл БД не распознан (ни контейнер MCHDBE1, ни открытый SQLite) — БД не открыта")
                return false
            }
        }
        // Файла нет — новая БД (рабочий файл создаст SQLite)
        dbOpenPath = workURL
        pendingFirstSync = true
        return true
    }

    /// Синхронизация рабочего файла в персистентный контейнер (долг D2):
    /// после каждой точки записи (полная замена истории, телеметрия,
    /// heard-events, закрытие). Best-effort: ошибка — лог (контейнер
    /// отстаёт; рабочий открытый файл и память сессии — источник истины,
    /// данные не теряются). В .none/fail-open-режиме — no-op.
    private func syncContainerLocked() {
        guard encryptionActive, let cipher = activeCipher,
              let openPath = dbOpenPath,
              let plain = try? Data(contentsOf: openPath) else { return }
        do {
            let container = try cipher.encrypt(plain)
            try container.write(to: dbURL, options: .atomic)
        } catch {
            Diagnostics.log("ChatStore: синхронизация контейнера не удалась — \(error)")
        }
    }

    // MARK: - Миграции схемы (якорь user_version; ревью 0.11.0 finding 5)

    /// FTS5 доступна (macOS: системный libsqlite3 — да; флаг для паритета
    /// с Android-пробой). Недоступна — глобальный поиск падает на LIKE.
    private var ftsAvailable = true

    /// Даунсемплинг heard-events: ≤1 события на ноду за интервал (сек).
    /// Паритет с Android HEARD_EVENT_INTERVAL_SEC (top-level const).
    public static let heardEventIntervalSec: Int64 = 600
    /// Ретенция heard-events (30 дней). Паритет с Android HEARD_RETENTION_SEC.
    public static let heardRetentionSec: Int64 = 30 * 86400

    /// Инкрементальные миграции: v1→v2 (FTS5-глобальный поиск, 0.13.0 §4),
    /// v2→v3 (персист телеметрии, 0.13.0 §5). Идемпотентно: DDL — IF NOT
    /// EXISTS; rebuild FTS защищён версией (на больших БД дорогой — только
    /// при реальном переходе v1→v2).
    private func migrateIfNeeded() -> Bool {
        var version = 0
        dbQuery("PRAGMA user_version") { stmt in
            version = Int(colInt(stmt, 0) ?? 0)
        }
        if version < 2 {
            ftsAvailable = dbExec("""
                CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                    text, conv_key UNINDEXED, packet_id UNINDEXED,
                    content='messages', content_rowid='id')
            """)
            if ftsAvailable {
                // Триггеры синхронизируют FTS с messages (запись — полная
                // замена DELETE+INSERT под транзакцией; UPDATE текста нет)
                let triggers = [
                    """
                    CREATE TRIGGER IF NOT EXISTS messages_fts_ai AFTER INSERT ON messages BEGIN
                      INSERT INTO messages_fts(rowid, text, conv_key, packet_id)
                      VALUES (new.id, new.text, new.conv_key, new.packet_id);
                    END
                    """,
                    """
                    CREATE TRIGGER IF NOT EXISTS messages_fts_ad AFTER DELETE ON messages BEGIN
                      INSERT INTO messages_fts(messages_fts, rowid, text, conv_key, packet_id)
                      VALUES ('delete', old.id, old.text, old.conv_key, old.packet_id);
                    END
                    """,
                ]
                for sql in triggers where !dbExec(sql) { return false }
                // Наполнение существующих БД (свежая — пустая, rebuild no-op)
                if !dbExec("INSERT INTO messages_fts(messages_fts) VALUES ('rebuild')") {
                    return false
                }
            } else {
                Diagnostics.log("ChatStore: FTS5 недоступна — глобальный поиск на LIKE")
            }
            if !dbExec("PRAGMA user_version = 2") { return false }
            version = 2
        }
        if version < 3 {
            let ok = dbExec("""
                CREATE TABLE IF NOT EXISTS telemetry_samples (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    node_num INTEGER NOT NULL, ts INTEGER NOT NULL, kind INTEGER NOT NULL,
                    battery INTEGER, voltage REAL, env_voltage REAL,
                    channel_utilization REAL,
                    air_util_tx REAL, uptime_seconds INTEGER,
                    temperature REAL, humidity REAL, pressure REAL,
                    gas_resistance REAL, current REAL, iaq INTEGER,
                    ch1_voltage REAL, ch1_current REAL, ch2_voltage REAL,
                    ch2_current REAL, ch3_voltage REAL, ch3_current REAL)
            """)
                && dbExec("CREATE INDEX IF NOT EXISTS idx_telemetry_node ON telemetry_samples(node_num, ts)")
                && dbExec("PRAGMA user_version = 3")
            if !ok { return false }
        }
        if version < 4 {
            // Конфигурация каналов без PSK (0.13.1): имена/роли для списка
            // каналов до подключения (паттерн таблицы nodes, 0.11.0)
            let ok = dbExec("""
                CREATE TABLE IF NOT EXISTS channels (
                    idx INTEGER PRIMARY KEY,
                    name TEXT NOT NULL DEFAULT '',
                    role INTEGER NOT NULL DEFAULT 0,
                    uplink INTEGER NOT NULL DEFAULT 1)
            """) && dbExec("PRAGMA user_version = 4")
            if !ok { return false }
        }
        if version < 5 {
            // heard-events: время ↔ активность видимых нод (схема v5) —
            // ≤1 события на ноду в 10 мин (даунсемплинг кэшем сессии),
            // ретенция 30 дней; rssi/snr зарезервированы (NULL пока)
            let ok = dbExec("""
                CREATE TABLE IF NOT EXISTS node_heard_events (
                    node_num INTEGER NOT NULL,
                    ts INTEGER NOT NULL,
                    rssi INTEGER,
                    snr REAL,
                    PRIMARY KEY (node_num, ts))
            """) && dbExec("CREATE INDEX IF NOT EXISTS idx_heard_ts ON node_heard_events(ts)")
                && dbExec("PRAGMA user_version = 5")
            if !ok { return false }
        }
        if version < 6 {
            // Офлайн-очередь отправки (0.15.0 §3): сообщения, отправленные в
            // офлайне, переживают рестарт приложения — сессия восстанавливает
            // очередь при init (LoadedArchive.offlineSends) и сбрасывает при
            // подключении. data — закодированный ToRadio целиком (BLOB);
            // conv_kind/conv_id — цель восстановления («node»/nodeNum —
            // личный текст, «chan»/индекс канала — broadcast канала)
            let ok = dbExec("""
                CREATE TABLE IF NOT EXISTS offline_sends (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    packet_id INTEGER NOT NULL,
                    conv_kind TEXT NOT NULL,
                    conv_id INTEGER NOT NULL,
                    needs_ack INTEGER NOT NULL,
                    portnum INTEGER NOT NULL,
                    data BLOB NOT NULL,
                    queue_note TEXT NOT NULL DEFAULT '',
                    ts INTEGER NOT NULL)
            """) && dbExec("PRAGMA user_version = 6")
            if !ok { return false }
        }
        if version < 7 {
            // Пагинация истории (0.16.0 §1): msg_key — детерминированный
            // ключ сообщения («<ключ чата>-fromNode-packetID-dateISO»);
            // запись — INSERT OR
            // REPLACE по ключу (сообщения вне окна сессии не затрагиваются,
            // удаления — явные deleteMessageRow/deleteConversationRows).
            // Бэкфилл существующих строк со схлопыванием точных дублей
            // ключа (дубли доставки одного пакета в ту же секунду — UNIQUE
            // -индекс дубли не держит; хранится самая ранняя строка).
            // ВАЖНО: якорь user_version=1 в схеме сбрасывает версию при
            // каждом открытии (ревью 0.11.0, finding 5) — миграции обязаны
            // быть идемпотентны; ALTER не идемпотентен → гейт по наличию
            // колонки (остальные шаги идемпотентны: WHERE msg_key IS NULL,
            // IF NOT EXISTS, дедуп — no-op без дублей)
            let hasMsgKey = dbScalar("SELECT COUNT(*) FROM pragma_table_info('messages') WHERE name='msg_key'") != "0"
            var ok = true
            if !hasMsgKey {
                ok = dbExec("ALTER TABLE messages ADD COLUMN msg_key TEXT")
            }
            ok = dbExec("UPDATE messages SET msg_key = conv_key || '-' || from_node || '-' || packet_id || '-' || date WHERE msg_key IS NULL") && ok
            ok = dbExec("DELETE FROM messages WHERE id NOT IN (SELECT MIN(id) FROM messages WHERE msg_key IS NOT NULL GROUP BY msg_key)") && ok
            ok = dbExec("CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_msg_key ON messages(msg_key)") && ok
            ok = dbExec("PRAGMA user_version = 7") && ok
            if !ok { return false }
        }
        // Ретенция heard-events (30 дней) — один раз на экземпляр (ensureDB
        // открывает БД единственный раз); очистка использует idx_heard_ts
        let heardCutoff = Int64(Date().timeIntervalSince1970) - Self.heardRetentionSec
        dbRun("DELETE FROM node_heard_events WHERE ts < ?") { stmt in
            sqlite3_bind_int64(stmt, 1, heardCutoff)
        }
        return true
    }

    // MARK: - Пагинация истории (0.16.0 §1, схема v7)

    /// Размер окна начальной загрузки и страницы «загрузить более старые»
    /// (единый на обеих платформах — паритет)
    public static let historyPageSize = 50

    /// Страница истории: сообщения по возрастанию (старые → новые — порядок
    /// отображения), курсор — rowid самой старой вернувшейся строки (nil —
    /// страница пуста), hasMore — есть ли в чате более старые строки.
    public struct MessagePage {
        public let messages: [ChatMessage]
        public let oldestLoadedID: Int64?
        public let hasMore: Bool

        public init(messages: [ChatMessage], oldestLoadedID: Int64?, hasMore: Bool) {
            self.messages = messages
            self.oldestLoadedID = oldestLoadedID
            self.hasMore = hasMore
        }
    }

    /// Оконная выборка сообщений чата (older than курсора; beforeID == nil —
    /// последние сообщения, как окно load()). Использует idx_messages_conv
    /// (conv_key, id); порядок отображения не меняется (по возрастанию id).
    public func messagesPage(convKey: String, beforeID: Int64?, limit: Int = ChatStore.historyPageSize) -> MessagePage {
        queue.sync {
            guard ensureDB() else { return MessagePage(messages: [], oldestLoadedID: nil, hasMore: false) }
            let cols = "conv_key, id, packet_id, from_node, text, date, is_incoming, status, channel_index, reply_id, lat, lon, alt"
            var window: [(msg: ChatMessage, id: Int64)] = []
            if let beforeID {
                dbQuery("SELECT \(cols) FROM messages WHERE conv_key = ? AND id < ? ORDER BY id DESC LIMIT ?",
                        { stmt in
                            bindText(stmt, 1, convKey)
                            bindInt(stmt, 2, beforeID)
                            bindInt(stmt, 3, Int64(limit))
                        }) { stmt in
                    guard let row = messageRowFromStmt(stmt) else { return }
                    window.append((row.message, row.id))
                }
            } else {
                dbQuery("SELECT \(cols) FROM messages WHERE conv_key = ? ORDER BY id DESC LIMIT ?",
                        { stmt in
                            bindText(stmt, 1, convKey)
                            bindInt(stmt, 2, Int64(limit))
                        }) { stmt in
                    guard let row = messageRowFromStmt(stmt) else { return }
                    window.append((row.message, row.id))
                }
            }
            // window — DESC (новые первыми): самая старая вернувшаяся = last
            guard let oldest = window.last?.id else {
                return MessagePage(messages: [], oldestLoadedID: beforeID, hasMore: false)
            }
            var hasMore = false
            dbQuery("SELECT 1 FROM messages WHERE conv_key = ? AND id < ? LIMIT 1",
                    { stmt in
                        bindText(stmt, 1, convKey)
                        bindInt(stmt, 2, oldest)
                    }) { _ in hasMore = true }
            return MessagePage(messages: window.reversed().map { $0.msg },
                               oldestLoadedID: oldest,
                               hasMore: hasMore)
        }
    }

    /// Есть ли в чате сообщения старше курсора (кнопка «загрузить более
    /// старые» в UI; beforeID == nil — нет)
    public func hasMoreMessages(convKey: String, beforeID: Int64?) -> Bool {
        guard let beforeID else { return false }
        return queue.sync {
            guard ensureDB() else { return false }
            var found = false
            dbQuery("SELECT 1 FROM messages WHERE conv_key = ? AND id < ? LIMIT 1",
                    { stmt in
                        bindText(stmt, 1, convKey)
                        bindInt(stmt, 2, beforeID)
                    }) { _ in found = true }
            return found
        }
    }

    /// Полная выборка сообщений чата (по возрастанию id) — экспорт и прочие
    /// потребители полной истории (0.16.0 §1: оконная загрузка сессии на
    /// полные выборки не влияет)
    public func allMessages(convKey: String) -> [ChatMessage] {
        queue.sync {
            guard ensureDB() else { return [] }
            var msgs: [ChatMessage] = []
            dbQuery("SELECT conv_key, id, packet_id, from_node, text, date, is_incoming, status, channel_index, reply_id, lat, lon, alt FROM messages WHERE conv_key = ? ORDER BY id ASC",
                    { stmt in bindText(stmt, 1, convKey) }) { stmt in
                guard let row = messageRowFromStmt(stmt) else { return }
                msgs.append(row.message)
            }
            return msgs
        }
    }

    /// Удалить строку сообщения из чата по msg_key (сессия deleteMessage —
    /// 0.16.0 §1: запись стала инкрементальной (INSERT OR REPLACE), полная
    /// замена больше не стирает строки)
    public func deleteMessageRow(convKey: String, _ m: ChatMessage) {
        queue.sync {
            guard ensureDB() else { return }
            dbRun("DELETE FROM messages WHERE msg_key = ?") { stmt in
                bindText(stmt, 1, msgKey(convKey, m))
            }
        }
    }

    /// Удалить все строки чата (сессия clearConversation — включая сообщения
    /// вне загруженного окна)
    public func deleteConversationRows(convKey: String) {
        queue.sync {
            guard ensureDB() else { return }
            dbRun("DELETE FROM messages WHERE conv_key = ?") { stmt in
                bindText(stmt, 1, convKey)
            }
        }
    }

    /// Строка таблицы messages (conv_key, id, packet_id, from_node, text,
    /// date, is_incoming, status, channel_index, reply_id, lat, lon, alt):
    /// ключ чата + ChatMessage + rowid (пагинация истории, 0.16.0 §1)
    private func messageRowFromStmt(_ stmt: OpaquePointer?) -> (convKey: String, message: ChatMessage, id: Int64)? {
        guard let convKey = colText(stmt, 0) else { return nil }
        let msg = ChatMessage(
            packetID: UInt32(exactly: colInt(stmt, 2) ?? 0) ?? 0,
            fromNode: UInt32(exactly: colInt(stmt, 3) ?? 0) ?? 0,
            text: colText(stmt, 4) ?? "",
            date: strToDate(colText(stmt, 5)),
            isIncoming: (colInt(stmt, 6) ?? 0) != 0,
            status: MessageStatus(rawValue: colText(stmt, 7) ?? "") ?? .delivered,
            channelIndex: Int32(exactly: colInt(stmt, 8) ?? 0) ?? 0,
            replyID: colInt(stmt, 9).flatMap { UInt32(exactly: $0) },
            latitude: colDouble(stmt, 10),
            longitude: colDouble(stmt, 11),
            altitude: colInt(stmt, 12).flatMap { Int32(exactly: $0) })
        return (convKey, msg, colInt(stmt, 1) ?? 0)
    }

    // MARK: - Глобальный поиск по всем чатам (0.13.0 §4)

    /// Результат поиска: чат (conv_key «node:N»/«chan:N»), id пакета,
    /// полный текст и сниппет (FTS5 snippet; LIKE-путь — текст целиком).
    public struct SearchHit {
        public let convKey: String
        public let packetID: UInt32
        public let text: String
        public let snippet: String

        public init(convKey: String, packetID: UInt32, text: String, snippet: String) {
            self.convKey = convKey
            self.packetID = packetID
            self.text = text
            self.snippet = snippet
        }
    }

    /// Поиск по всем чатам и каналам (FTS5; без FTS5 — LIKE, паритет с
    /// Android). Запрос: токены кавычкируются и трактуются как префиксы
    /// ("tok1"* "tok2"*) — спецсимволы FTS5 экранируются кавычками.
    public func search(_ query: String, limit: Int = 50) -> [SearchHit] {
        queue.sync {
            guard ensureDB() else { return [] }
            let tokens = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !tokens.isEmpty else { return [] }
            var hits: [SearchHit] = []
            if ftsAvailable {
                let match = tokens.map {
                    "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*"
                }.joined(separator: " ")
                dbQuery("""
                    SELECT m.conv_key, m.packet_id, m.text,
                           snippet(messages_fts, 0, '', '', '…', 12)
                    FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid
                    WHERE messages_fts MATCH ?
                    ORDER BY rank LIMIT ?
                    """, { stmt in
                    bindText(stmt, 1, match)
                    bindInt(stmt, 2, Int64(limit))
                }, { stmt in
                    guard let key = colText(stmt, 0),
                          let pid = colInt(stmt, 1), let id = UInt32(exactly: pid),
                          let text = colText(stmt, 2) else { return }
                    hits.append(SearchHit(convKey: key, packetID: id, text: text,
                                          snippet: colText(stmt, 3) ?? text))
                })
            } else {
                // LIKE-фолбэк (нет FTS5): contains по токенам, свежие первыми
                let pattern = "%" + tokens.joined(separator: "%") + "%"
                dbQuery("""
                    SELECT conv_key, packet_id, text FROM messages
                    WHERE text LIKE ? ORDER BY id DESC LIMIT ?
                    """, { stmt in
                    bindText(stmt, 1, pattern)
                    bindInt(stmt, 2, Int64(limit))
                }, { stmt in
                    guard let key = colText(stmt, 0),
                          let pid = colInt(stmt, 1), let id = UInt32(exactly: pid),
                          let text = colText(stmt, 2) else { return }
                    hits.append(SearchHit(convKey: key, packetID: id, text: text, snippet: text))
                })
            }
            return hits
        }
    }

    // MARK: - heard-events: время ↔ активность нод (v5)

    /// heard-событие: ноду услышали в момент tsSec (Unix epoch, секунды).
    public struct HeardEvent {
        public let nodeNum: UInt32
        public let tsSec: Int64
        public let rssi: Int?
        public let snr: Double?

        public init(nodeNum: UInt32, tsSec: Int64, rssi: Int?, snr: Double?) {
            self.nodeNum = nodeNum
            self.tsSec = tsSec
            self.rssi = rssi
            self.snr = snr
        }
    }

    /// Записать heard-событие (ноду услышали). Даунсемплинг (≤1 на ноду за
    /// heardEventIntervalSec) — на стороне сессии (кэш); здесь лишь
    /// INSERT OR IGNORE (PK (node_num, ts) дедуплицирует точные дубликаты).
    /// rssi/snr — зарезервированы (NULL пока: в точке «услышал» недоступны).
    public func addHeardEvent(nodeNum: UInt32, tsSec: Int64,
                              rssi: Int? = nil, snr: Double? = nil) {
        queue.sync {
            guard ensureDB() else { return }
            dbRun("INSERT OR IGNORE INTO node_heard_events (node_num, ts, rssi, snr) VALUES (?,?,?,?)") { stmt in
                bindInt(stmt, 1, Int64(nodeNum))
                bindInt(stmt, 2, tsSec)
                bindInt(stmt, 3, rssi.flatMap { Int64($0) })
                bindDouble(stmt, 4, snr)
            }
            // Долг D2: контейнер синхронизируется (heard-events — редкие,
            // даунсемплинг ≤1/10 мин на ноду)
            syncContainerLocked()
        }
    }

    /// heard-события (свежие первыми); nodeNum == nil — все ноды.
    public func heardEvents(nodeNum: UInt32? = nil, limit: Int = 100) -> [HeardEvent] {
        queue.sync {
            guard ensureDB() else { return [] }
            var result: [HeardEvent] = []
            let sql = nodeNum != nil
                ? "SELECT node_num, ts, rssi, snr FROM node_heard_events WHERE node_num = ? ORDER BY ts DESC LIMIT ?"
                : "SELECT node_num, ts, rssi, snr FROM node_heard_events ORDER BY ts DESC LIMIT ?"
            dbQuery(sql, { stmt in
                if let nodeNum {
                    bindInt(stmt, 1, Int64(nodeNum))
                    bindInt(stmt, 2, Int64(limit))
                } else {
                    bindInt(stmt, 1, Int64(limit))
                }
            }) { stmt in
                result.append(HeardEvent(
                    nodeNum: colInt(stmt, 0).flatMap { UInt32(exactly: $0) } ?? 0,
                    tsSec: colInt(stmt, 1) ?? 0,
                    rssi: colInt(stmt, 2).flatMap { Int(exactly: $0) },
                    snr: colDouble(stmt, 3)))
            }
            return result
        }
    }

    // MARK: - Офлайн-очередь отправки: персист (0.15.0 §3)

    /// Запись офлайн-очереди (схема v6): при init сессии сообщение
    /// восстанавливается в OfflineSend (обработчик сбоя пересоздаётся сессией
    /// из conv_kind — see MeshSession.restoredSendFailure). Паритет с
    /// Android ChatStore.OfflineSendRecord.
    public struct OfflineSendRecord {
        public var packetID: UInt32
        /// «node» — личный текст (conv_id = nodeNum); «chan» — broadcast
        /// канала (conv_id = индекс канала)
        public var convKind: String
        public var convID: Int64
        public var needsAck: Bool
        public var portnum: UInt32
        /// Закодированный ToRadio целиком (BLOB) — при flush уходит как есть
        public var data: Data
        public var queueNote: String
        /// Момент постановки в очередь (Unix epoch, секунды)
        public var ts: Int64

        public init(packetID: UInt32, convKind: String, convID: Int64,
                    needsAck: Bool, portnum: UInt32, data: Data,
                    queueNote: String, ts: Int64) {
            self.packetID = packetID
            self.convKind = convKind
            self.convID = convID
            self.needsAck = needsAck
            self.portnum = portnum
            self.data = data
            self.queueNote = queueNote
            self.ts = ts
        }
    }

    /// Постановка сообщения в очередь (один INSERT; порядок — порядок
    /// вставки id). D2-контейнер синхронизируется (очередь — редкая запись:
    /// только офлайн-отправка)
    public func addOfflineSend(_ r: OfflineSendRecord) {
        queue.sync {
            guard ensureDB() else { return }
            dbRun("INSERT INTO offline_sends (packet_id, conv_kind, conv_id, needs_ack, portnum, data, queue_note, ts) VALUES (?,?,?,?,?,?,?,?)") { stmt in
                bindInt(stmt, 1, Int64(r.packetID))
                bindText(stmt, 2, r.convKind)
                bindInt(stmt, 3, r.convID)
                bindInt(stmt, 4, r.needsAck ? 1 : 0)
                bindInt(stmt, 5, Int64(r.portnum))
                bindData(stmt, 6, r.data)
                bindText(stmt, 7, r.queueNote)
                bindInt(stmt, 8, r.ts)
            }
            syncContainerLocked()
        }
    }

    /// Удаление сброшенных записей по packet_id (flushOfflineQueue)
    public func removeOfflineSends(_ packetIDs: [UInt32]) {
        guard !packetIDs.isEmpty else { return }
        queue.sync {
            guard ensureDB() else { return }
            let placeholders = packetIDs.map { _ in "?" }.joined(separator: ",")
            dbRun("DELETE FROM offline_sends WHERE packet_id IN (\(placeholders))") { stmt in
                for (i, id) in packetIDs.enumerated() {
                    bindInt(stmt, Int32(i + 1), Int64(id))
                }
            }
            syncContainerLocked()
        }
    }

    /// Очередь (порядок вставки) — readArchive наполняет
    /// LoadedArchive.offlineSends (восстановление при init сессии)
    private func loadOfflineSendsLocked() -> [OfflineSendRecord] {
        var result: [OfflineSendRecord] = []
        dbQuery("SELECT packet_id, conv_kind, conv_id, needs_ack, portnum, data, queue_note, ts FROM offline_sends ORDER BY id") { stmt in
            guard let kind = colText(stmt, 1) else { return }
            result.append(OfflineSendRecord(
                packetID: colInt(stmt, 0).flatMap { UInt32(exactly: $0) } ?? 0,
                convKind: kind,
                convID: colInt(stmt, 2) ?? 0,
                needsAck: (colInt(stmt, 3) ?? 0) != 0,
                portnum: colInt(stmt, 4).flatMap { UInt32(exactly: $0) } ?? 0,
                data: colData(stmt, 5) ?? Data(),
                queueNote: colText(stmt, 6) ?? "",
                ts: colInt(stmt, 7) ?? 0))
        }
        return result
    }

    // MARK: - Персист телеметрии (0.13.0 §5)

    /// Образец телеметрии ноды (TELEMETRY_APP): поля по вариантам —
    /// отсутствующие NULL. kind — MESHC_TEL_* (1 device, 2 env, 3 power).
    public struct TelemetrySample {
        public var nodeNum: UInt32
        public var ts: UInt32          // epoch-секунды (tel_time пакета или приём)
        public var kind: Int32
        public var battery: UInt32?
        public var voltage: Double?
        /// EnvironmentMetrics.voltage (отдельно от device voltage — один
        /// пакет может нести оба варианта)
        public var envVoltage: Double?
        public var channelUtilization: Double?
        public var airUtilTx: Double?
        public var uptimeSeconds: UInt32?
        public var temperature: Double?
        public var humidity: Double?
        public var pressure: Double?
        public var gasResistance: Double?
        public var current: Double?
        public var iaq: UInt32?
        public var ch1Voltage: Double?
        public var ch1Current: Double?
        public var ch2Voltage: Double?
        public var ch2Current: Double?
        public var ch3Voltage: Double?
        public var ch3Current: Double?

        public init(nodeNum: UInt32, ts: UInt32, kind: Int32) {
            self.nodeNum = nodeNum
            self.ts = ts
            self.kind = kind
        }
    }

    /// Хранить samples на ноду (ретенция: DELETE лишних при вставке)
    public static let telemetryRetentionPerNode = 500

    /// Вставка образца (очередь store; ретенция per-node — самые свежие N)
    public func addTelemetrySample(_ s: TelemetrySample) {
        queue.async { [weak self] in
            guard let self, self.ensureDB() else { return }
            self.insertTelemetryLocked(s)
            // Долг D2: контейнер синхронизируется (телеметрия — пакеты рации,
            // не горячий путь)
            self.syncContainerLocked()
        }
    }

    /// Samples ноды (свежие первыми) — для графиков (0.14?) и тестов
    public func telemetrySamples(nodeNum: UInt32, limit: Int = 500) -> [TelemetrySample] {
        queue.sync {
            guard ensureDB() else { return [] }
            var out: [TelemetrySample] = []
            dbQuery("""
                SELECT node_num, ts, kind, battery, voltage, env_voltage,
                       channel_utilization, air_util_tx, uptime_seconds, temperature,
                       humidity, pressure, gas_resistance, current, iaq, ch1_voltage,
                       ch1_current, ch2_voltage, ch2_current, ch3_voltage, ch3_current
                FROM telemetry_samples WHERE node_num = ?
                ORDER BY ts DESC, id DESC LIMIT ?
                """, { stmt in
                bindInt(stmt, 1, Int64(nodeNum))
                bindInt(stmt, 2, Int64(limit))
            }, { stmt in
                guard let num = colInt(stmt, 0), let n = UInt32(exactly: num),
                      let ts = colInt(stmt, 1), let t = UInt32(exactly: ts),
                      let kind = colInt(stmt, 2) else { return }
                var s = TelemetrySample(nodeNum: n, ts: t, kind: Int32(kind))
                s.battery = colInt(stmt, 3).flatMap { UInt32(exactly: $0) }
                s.voltage = colDouble(stmt, 4)
                s.envVoltage = colDouble(stmt, 5)
                s.channelUtilization = colDouble(stmt, 6)
                s.airUtilTx = colDouble(stmt, 7)
                s.uptimeSeconds = colInt(stmt, 8).flatMap { UInt32(exactly: $0) }
                s.temperature = colDouble(stmt, 9)
                s.humidity = colDouble(stmt, 10)
                s.pressure = colDouble(stmt, 11)
                s.gasResistance = colDouble(stmt, 12)
                s.current = colDouble(stmt, 13)
                s.iaq = colInt(stmt, 14).flatMap { UInt32(exactly: $0) }
                s.ch1Voltage = colDouble(stmt, 15)
                s.ch1Current = colDouble(stmt, 16)
                s.ch2Voltage = colDouble(stmt, 17)
                s.ch2Current = colDouble(stmt, 18)
                s.ch3Voltage = colDouble(stmt, 19)
                s.ch3Current = colDouble(stmt, 20)
                out.append(s)
            })
            return out
        }
    }

    private func insertTelemetryLocked(_ s: TelemetrySample) {
        let ok = dbRun("""
            INSERT INTO telemetry_samples (node_num, ts, kind, battery, voltage,
                env_voltage, channel_utilization, air_util_tx, uptime_seconds,
                temperature, humidity, pressure, gas_resistance, current, iaq,
                ch1_voltage, ch1_current, ch2_voltage, ch2_current, ch3_voltage,
                ch3_current)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """) { stmt in
            bindInt(stmt, 1, Int64(s.nodeNum))
            bindInt(stmt, 2, Int64(s.ts))
            bindInt(stmt, 3, Int64(s.kind))
            bindInt(stmt, 4, s.battery.map(Int64.init))
            bindDouble(stmt, 5, s.voltage)
            bindDouble(stmt, 6, s.envVoltage)
            bindDouble(stmt, 7, s.channelUtilization)
            bindDouble(stmt, 8, s.airUtilTx)
            bindInt(stmt, 9, s.uptimeSeconds.map(Int64.init))
            bindDouble(stmt, 10, s.temperature)
            bindDouble(stmt, 11, s.humidity)
            bindDouble(stmt, 12, s.pressure)
            bindDouble(stmt, 13, s.gasResistance)
            bindDouble(stmt, 14, s.current)
            bindInt(stmt, 15, s.iaq.map(Int64.init))
            bindDouble(stmt, 16, s.ch1Voltage)
            bindDouble(stmt, 17, s.ch1Current)
            bindDouble(stmt, 18, s.ch2Voltage)
            bindDouble(stmt, 19, s.ch2Current)
            bindDouble(stmt, 20, s.ch3Voltage)
            bindDouble(stmt, 21, s.ch3Current)
        }
        guard ok else { return }
        // Ретенция per-node: самые свежие Self.telemetryRetentionPerNode
        dbRun("""
            DELETE FROM telemetry_samples WHERE node_num = ? AND id NOT IN (
                SELECT id FROM telemetry_samples WHERE node_num = ?
                ORDER BY ts DESC, id DESC LIMIT ?)
            """) { stmt in
            bindInt(stmt, 1, Int64(s.nodeNum))
            bindInt(stmt, 2, Int64(s.nodeNum))
            bindInt(stmt, 3, Int64(Self.telemetryRetentionPerNode))
        }
    }

    // MARK: - Дискрипторы схемы (на русском)

    /// Дискрипторы схемы для сторонних инструментов (DBeaver и т.п.): таблица
    /// schema_docs (объект/поле/описание) + rus-представления над таблицами.
    /// Приложение эти объекты не использует; создание идемпотентно и
    /// best-effort (ошибка не ломает открытие БД). Наполнение пересоздаётся
    /// при каждом экземпляре (самолечение): условное «только если таблица
    /// пуста» не добавило бы новые описания на существующих БД (пробел
    /// telemetry_samples/channels — ревью 28.12).
    private func installSchemaDocs() {
        let docsTable = """
            CREATE TABLE IF NOT EXISTS schema_docs (
                object_name TEXT NOT NULL,
                field_name TEXT NOT NULL,
                description TEXT NOT NULL)
            """
        guard dbExec(docsTable) else { return }
        dbExec("DELETE FROM schema_docs")
        dbExec(Self.schemaDocsSQL)
        for sql in Self.schemaViewsSQL { dbExec(sql) }
    }

    /// Покрытие справочника схемы: таблицы/колонки БЕЗ русского описания в
    /// schema_docs (пусто — полное покрытие). FTS5-теневые таблицы
    /// (<имя>_data/_idx/_docsize/_config) исключены — внутреннее устройство
    /// виртуальной таблицы, не схема пользователя. Публично для проверки
    /// паритета с Android ChatStoreTest.testSchemaDocsCoverAllTablesAndColumns
    /// (ревью 28.12: неэкранированные кавычки в schemaDocsSQL обнулили
    /// справочник на живой БД — тест поймал бы такое и здесь).
    public func undocumentedSchemaObjects() -> [String] {
        var docs = Set<String>()
        dbQuery("SELECT object_name, field_name FROM schema_docs") { stmt in
            if let o = colText(stmt, 0), let f = colText(stmt, 1) {
                docs.insert("\(o)\u{1}\(f)")
            }
        }
        var fts: [String] = []
        dbQuery("SELECT name FROM sqlite_master WHERE sql LIKE '%USING fts5%'") { stmt in
            if let n = colText(stmt, 0) { fts.append(n) }
        }
        var missing: [String] = []
        dbQuery("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'") { stmt in
            guard let t = colText(stmt, 0) else { return }
            if fts.contains(where: { t.hasPrefix($0 + "_") }) { return }
            if !docs.contains("\(t)\u{1}") { missing.append("\(t) (таблица)") }
            dbQuery("PRAGMA table_info(\(t))") { s2 in
                if let c = colText(s2, 1), !docs.contains("\(t)\u{1}\(c)") {
                    missing.append("\(t).\(c)")
                }
            }
        }
        return missing
    }

    /// Строки schema_docs — русские описания таблиц и полей.
    private static let schemaDocsSQL = """
        INSERT INTO schema_docs (object_name, field_name, description) VALUES
        ('messages','','История сообщений чатов — личная и групповая переписка. Порядок внутри чата: по возрастанию id.'),
        ('messages','id','Номер строки (первичный ключ, автоинкремент).'),
        ('messages','conv_key','Ключ чата: «node:<номер ноды>» — личный чат; «chan:<индекс канала>» — групповой канал.'),
        ('messages','packet_id','ID пакета Meshtastic (используется для корреляции подтверждений ACK/NAK).'),
        ('messages','from_node','Номер ноды-отправителя; 0 — своё исходящее сообщение.'),
        ('messages','text','Текст сообщения (UTF-8, возможны эмодзи).'),
        ('messages','date','Дата сообщения, формат ISO8601, UTC.'),
        ('messages','is_incoming','1 — входящее сообщение; 0 — исходящее (отправлено с этой ноды).'),
        ('messages','status','Статус доставки: «sending» — отправлено в рацию, ждём подтверждение; «delivered» — получены ACK/подтверждение маршрутизации; «failed» — NAK или ошибка маршрутизации.'),
        ('messages','channel_index','Индекс канала; 0 для личных чатов.'),
        ('messages','reply_id','ID пакета, на которое это ответ (reply); NULL — обычный текст.'),
        ('messages','lat','Широта геопозиции в сообщении; NULL — нет геопозиции.'),
        ('messages','lon','Долгота геопозиции в сообщении; NULL — нет геопозиции.'),
        ('messages','alt','Высота геопозиции, метры; NULL — нет геопозиции.'),
        ('messages','msg_key','Детерминированный ключ сообщения («<ключ чата>-отправитель-packetID-dateISO8601», схема v7, 0.16.0): уникален в пределах чата; INSERT OR REPLACE обновляет строку статуса без дублирования.'),
        ('reactions','','Эмодзи-реакции на сообщения (Meshtastic reaction).'),
        ('reactions','id','Номер строки (первичный ключ, автоинкремент).'),
        ('reactions','conv_key','Ключ чата, где оставлена реакция («node:<номер>» / «chan:<индекс>»).'),
        ('reactions','emoji','Символ эмодзи реакции.'),
        ('reactions','from_node','Номер ноды-отправителя реакции.'),
        ('reactions','packet_id','ID пакета Meshtastic реакции.'),
        ('reactions','date','Дата реакции, формат ISO8601, UTC.'),
        ('reactions','status','Статус: «sending» / «delivered» / «failed» (см. messages.status).'),
        ('settings','','Настройки приложения в формате ключ–значение (все значения — строки).'),
        ('settings','key','Ключ настройки.'),
        ('settings','value','Значение настройки.'),
        ('settings','alertsEnabled','«1»/«0» — алерты по нодам включены (Настройки → Алерты).'),
        ('settings','alertsFavoritesOnly','«1»/«0» — алерты только для избранных нод.'),
        ('settings','batteryAlertThreshold','Порог батареи для алерта, проценты (целое число).'),
        ('settings','notHeardAlertHours','Порог алерта «нода не слышна», часов (целое число).'),
        ('settings','notifyAboutNewNodes','«1»/«0» — уведомление «новая нода в сети».'),
        ('settings','notHeardAlertEnabled','«1»/«0» — уведомление «нода пропала (не слышна N часов)».'),
        ('settings','showChannelPositions','«1»/«0» — показывать позиционные рассылки каналов как сообщения в чатах каналов.'),
        ('settings','manual_position','Ручная (фиксированная) позиция своей ноды: «широта,долгота[,высота]»; ключ отсутствует — позиция не задана.'),
        ('settings','unread:<ключ чата>','Счётчик непрочитанных сообщений, например «unread:node:463725936» = 3.'),
        ('settings','__migrated_json','«1» — миграция chats.json в SQLite выполнена (служебный флаг).'),
        ('node_sets','','Наборы нод и каналов: избранное/игнорируемые/заглушённые и служебные списки.'),
        ('node_sets','set_name','Имя набора: «favorites» — избранные; «ignored» — игнорируемые; «muted» — заглушённые; «known» — замеченные за все сессии ноды (дедупликация алерта «нода появилась»); «chan_muted» — заглушённые каналы.'),
        ('node_sets','node_num','Номер ноды; для набора «chan_muted» — индекс канала.'),
        ('node_notes','','Локальные заметки о нодах («чья это нода»).'),
        ('node_notes','node_num','Номер ноды (первичный ключ).'),
        ('node_notes','note','Текст заметки.'),
        ('nodes','','Узлы mesh-сети: последние известные имена и геопозиции. Персистятся между сессиями; обновляются с рации при подключении (дамп node_info / POSITION_APP).'),
        ('nodes','node_num','Номер ноды (первичный ключ).'),
        ('nodes','long_name','Полное имя ноды (NodeInfo.user.long_name); пусто — неизвестно.'),
        ('nodes','short_name','Короткое имя ноды (NodeInfo.user.short_name).'),
        ('nodes','latitude','Широта последней известной позиции; NULL — не задана.'),
        ('nodes','longitude','Долгота последней известной позиции; NULL — не задана.'),
        ('nodes','alt','Высота последней известной позиции, метры; NULL — не задана.'),
        ('nodes','last_heard','Когда ноду последний раз слышали (ISO8601, UTC); NULL — не слышали/неизвестно.'),
        ('telemetry_samples','','Сэмплы телеметрии рации (0.13.0 §5): по строке на пакет TELEMETRY_APP. Под графики трендов батареи/напряжения/температуры (кандидат 0.14); ретенция 500 сэмплов на ноду при вставке.'),
        ('telemetry_samples','id','Номер строки (первичный ключ, автоинкремент).'),
        ('telemetry_samples','node_num','Номер ноды — отправителя пакета телеметрии.'),
        ('telemetry_samples','ts','Время пакета (Unix epoch, секунды; tel_time пакета или время приёма).'),
        ('telemetry_samples','kind','Вид пакета: 1 — метрики устройства (DeviceMetrics), 2 — окружение (EnvironmentMetrics), 3 — питание (PowerMetrics).'),
        ('telemetry_samples','battery','Уровень батареи, проценты (DeviceMetrics); NULL — нет данных.'),
        ('telemetry_samples','voltage','Напряжение батареи, вольты (DeviceMetrics); NULL — нет данных.'),
        ('telemetry_samples','env_voltage','Напряжение датчика, вольты (EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','channel_utilization','Загрузка канала, проценты 0–100 (DeviceMetrics); NULL — нет данных.'),
        ('telemetry_samples','air_util_tx','Эфирное время на передачу, проценты 0–100 (DeviceMetrics); NULL — нет данных.'),
        ('telemetry_samples','uptime_seconds','Аптайм ноды, секунды (DeviceMetrics); NULL — нет данных.'),
        ('telemetry_samples','temperature','Температура воздуха, °C (EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','humidity','Влажность, проценты (EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','pressure','Атмосферное давление, гПа (EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','gas_resistance','Сопротивление газа, МОм (EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','current','Ток, амперы (EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','iaq','Индекс качества воздуха (IAQ, EnvironmentMetrics); NULL — нет данных.'),
        ('telemetry_samples','ch1_voltage','Напряжение канала 1, вольты (PowerMetrics); NULL — нет данных.'),
        ('telemetry_samples','ch1_current','Ток канала 1, амперы (PowerMetrics); NULL — нет данных.'),
        ('telemetry_samples','ch2_voltage','Напряжение канала 2, вольты (PowerMetrics); NULL — нет данных.'),
        ('telemetry_samples','ch2_current','Ток канала 2, амперы (PowerMetrics); NULL — нет данных.'),
        ('telemetry_samples','ch3_voltage','Напряжение канала 3, вольты (PowerMetrics); NULL — нет данных.'),
        ('telemetry_samples','ch3_current','Ток канала 3, амперы (PowerMetrics); NULL — нет данных.'),
        ('channels','','Конфигурация каналов БЕЗ PSK (0.13.1): имена/роли для списка каналов до подключения (паттерн таблицы nodes). PSK не персистится (решение: без новой экспозиции ключей в БД).'),
        ('channels','idx','Индекс канала (первичный ключ).'),
        ('channels','name','Имя канала; пусто — неизвестно.'),
        ('channels','role','Роль канала: 0 — выключен, 1 — основной, 2 — вторичный (ChannelRole).'),
        ('channels','uplink','1 — uplink включён (сообщения уходят в mesh); 0 — выключен.'),
        ('messages_fts','','Полнотекстовый индекс FTS5 по текстам сообщений (0.13.0 §4): внешняя content-таблица (content=''messages''), синхронизируется триггерами; используется глобальным поиском search(); rebuild при миграции v1→v2.'),
        ('messages_fts','text','Текст сообщения (поисковая колонка).'),
        ('messages_fts','conv_key','Ключ чата («node:<номер>» / «chan:<индекс>»); UNINDEXED — не ищется, фильтрует результаты.'),
        ('messages_fts','packet_id','ID пакета Meshtastic; UNINDEXED — не ищется, открывает чат результата.'),
        ('schema_docs','','Справочник русских описаний таблиц и полей (эта таблица); пересоздаётся при каждом экземпляре ChatStore (самолечение для существующих БД).'),
        ('schema_docs','object_name','Имя таблицы; пустой field_name — описание таблицы.'),
        ('schema_docs','field_name','Имя поля; пусто — описание уровня таблицы.'),
        ('schema_docs','description','Описание на русском языке.'),
        ('node_heard_events','','События «услышал ноду» (время ↔ активность видимых нод, схема v5): ≤1 события на ноду в 10 мин (даунсемплинг кэшем сессии), ретенция 30 дней. Снимок last_heard в nodes историю не хранит; сырые rx-события не персистятся.'),
        ('node_heard_events','node_num','Номер ноды (известная нода — источник сущности node_info).'),
        ('node_heard_events','ts','Время события (Unix epoch, секунды).'),
        ('node_heard_events','rssi','Уровень сигнала, dBm — зарезервировано (пока NULL: в точке «услышал» недоступен).'),
        ('node_heard_events','snr','Отношение сигнал/шум, дБ — зарезервировано (пока NULL).'),
        ('offline_sends','','Офлайн-очередь отправки (0.15.0 §3, схема v6): сообщения, отправленные в офлайне, переживают рестарт приложения — сессия восстанавливает очередь при init и сбрасывает при подключении. Порядок — порядок вставки (id).'),
        ('offline_sends','id','Номер строки (первичный ключ, автоинкремент — порядок вставки).'),
        ('offline_sends','packet_id','ID пакета Meshtastic (коррелирует с сообщением в архиве чатов).'),
        ('offline_sends','conv_kind','Цель восстановления: «node» — личный текст, «chan» — broadcast канала.'),
        ('offline_sends','conv_id','nodeNum для «node» / индекс канала для «chan».'),
        ('offline_sends','needs_ack','1 — личный текст (при flush регистрирует pendingAcks + ACK-таймаут); 0 — broadcast канала (ACK не ждёт).'),
        ('offline_sends','portnum','portnum пакета (TEXT_MESSAGE_APP = 1).'),
        ('offline_sends','data','Закодированный ToRadio целиком (BLOB) — при flush уходит как есть.'),
        ('offline_sends','queue_note','Заметка статуса для UI (очередь rate-limit).'),
        ('offline_sends','ts','Момент постановки в очередь (Unix epoch, секунды).')
        """

    /// Представления с русскими именами и колонками — для просмотра в DBeaver.
    private static let schemaViewsSQL: [String] = [
        """
        CREATE VIEW IF NOT EXISTS "Сообщения" AS
        SELECT id            AS "Номер",
               conv_key      AS "Ключ чата",
               packet_id     AS "ID пакета",
               from_node     AS "Нода отправителя",
               text          AS "Текст",
               date          AS "Дата UTC",
               is_incoming   AS "Входящее",
               status        AS "Статус",
               channel_index AS "Индекс канала",
               reply_id      AS "ID ответа",
               lat           AS "Широта",
               lon           AS "Долгота",
               alt           AS "Высота"
        FROM messages
        """,
        """
        CREATE VIEW IF NOT EXISTS "Реакции" AS
        SELECT id         AS "Номер",
               conv_key   AS "Ключ чата",
               emoji      AS "Эмодзи",
               from_node  AS "Нода отправителя",
               packet_id  AS "ID пакета",
               date       AS "Дата UTC",
               status     AS "Статус"
        FROM reactions
        """,
        """
        CREATE VIEW IF NOT EXISTS "Настройки" AS
        SELECT key   AS "Ключ",
               value AS "Значение"
        FROM settings
        """,
        """
        CREATE VIEW IF NOT EXISTS "НаборыНод" AS
        SELECT set_name AS "Набор",
               node_num AS "Номер ноды"
        FROM node_sets
        """,
        """
        CREATE VIEW IF NOT EXISTS "ЗаметкиНод" AS
        SELECT node_num AS "Номер ноды",
               note     AS "Заметка"
        FROM node_notes
        """,
        """
        CREATE VIEW IF NOT EXISTS "Ноды" AS
        SELECT node_num  AS "Номер ноды",
               long_name AS "Полное имя",
               short_name AS "Короткое имя",
               latitude  AS "Широта",
               longitude AS "Долгота",
               alt       AS "Высота",
               last_heard AS "Последний раз слышана (UTC)"
        FROM nodes
        """,
    ]

    // MARK: - Вставка строк

    @discardableResult
    private func insertMessage(_ convKey: String, _ m: ChatMessage) -> Bool {
        dbRun("INSERT OR REPLACE INTO messages (conv_key, packet_id, from_node, text, date, is_incoming, status, channel_index, reply_id, lat, lon, alt, msg_key) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)") { stmt in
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
            bindText(stmt, 13, msgKey(convKey, m))
        }
    }

    /// Детерминированный ключ сообщения (0.16.0 §1, схема v7): совпадает с
    /// бэкфиллом миграции v7 (conv_key || '-' || from_node || '-' ||
    /// packet_id || '-' || date); включает conv_key — одно и то же сообщение
    /// в личном и канальном чате — разные строки; INSERT OR REPLACE обновляет
    /// строку (статус) без дублирования
    private func msgKey(_ convKey: String, _ m: ChatMessage) -> String {
        "\(convKey)-\(m.fromNode)-\(m.packetID)-\(dateToStr(m.date))"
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

    /// Предыдущая load() упала (напр. транзиентная SQL-ошибка чтения): полная
    /// замена в save (writeToDisk) стёрла бы всю БД пустым архивом (история +
    /// настройки) — защита от потери данных. Сбрасывается успешной загрузкой
    /// (ревью 0.11.0, finding 6).
    private var loadFailed = false

    /// Загружает архив из SQLite (выполняет отложенную запись и миграцию)
    public func load() -> LoadedArchive {
        queue.sync {
            flushPendingLocked()
            guard ensureDB() else {
                self.loadFailed = true
                return LoadedArchive()
            }
            migrateFromJSONIfNeeded()
            let archive = readArchive()
            self.loadFailed = false
            return archive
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
                     notHeardAlertEnabled: Bool = true,
                     nodes: [MeshNode]? = nil,
                     channelInfos: [ChannelInfo]? = nil) {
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
            self.pendingNodes = nodes
            self.pendingChannelInfos = channelInfos
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingWrite = nil
                self.pendingArchive = nil
                let nodesSnapshot = self.pendingNodes
                self.pendingNodes = nil
                let channelInfosSnapshot = self.pendingChannelInfos
                self.pendingChannelInfos = nil
                self.writeToDisk(archive, nodes: nodesSnapshot,
                                 channelInfos: channelInfosSnapshot)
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
            let nodesSnapshot = pendingNodes
            pendingNodes = nil
            let channelInfosSnapshot = pendingChannelInfos
            pendingChannelInfos = nil
            writeToDisk(archive, nodes: nodesSnapshot, channelInfos: channelInfosSnapshot)
        }
    }

    /// Записать архив в SQLite (транзакционная полная замена); nodes —
    /// аналогично полной заменой таблицы nodes (nil — таблицу не трогать)
    private func writeToDisk(_ archive: ChatArchive, nodes: [MeshNode]? = nil,
                             channelInfos: [ChannelInfo]? = nil) {
        if loadFailed {
            Diagnostics.log("ChatStore: запись пропущена — предыдущая load() упала, полная замена стёрла бы БД (защита от потери данных)")
            return
        }
        guard ensureDB() else { return }
        dbExec("BEGIN TRANSACTION")
        var ok = writeAllLocked(archive)
        if let nodes {
            ok = writeNodesLocked(nodes) && ok
        }
        if let channelInfos {
            ok = writeChannelInfosLocked(channelInfos) && ok
        }
        if ok {
            dbExec("COMMIT")
            // Долг D2: контейнер синхронизируется после каждой записи
            syncContainerLocked()
        } else {
            dbExec("ROLLBACK")
        }
    }

    /// Полная замена конфигурации каналов (под транзакцией): idx/name/role/
    /// uplink — БЕЗ PSK (0.13.1): ключи в БД не кладём; pskKnown при
    /// восстановлении=false до следующего config-дампа
    private func writeChannelInfosLocked(_ channelInfos: [ChannelInfo]) -> Bool {
        var ok = dbExec("DELETE FROM channels")
        for ch in channelInfos {
            ok = dbRun("INSERT OR REPLACE INTO channels (idx, name, role, uplink) VALUES (?,?,?,?)") { stmt in
                bindInt(stmt, 1, Int64(ch.index))
                bindText(stmt, 2, ch.name)
                bindInt(stmt, 3, Int64(ch.roleRaw))
                bindInt(stmt, 4, ch.uplinkEnabled ? 1 : 0)
            } && ok
        }
        return ok
    }

    /// Запись содержимого (вызывается под открытой транзакцией): messages —
    /// INSERT OR REPLACE по msg_key (0.16.0 §1: инкрементально — сообщения
    /// вне окна сессии не затрагиваются; удаления — явные
    /// deleteMessageRow/deleteConversationRows); reactions — DELETE + INSERT;
    /// settings — INSERT OR REPLACE (флаг __migrated_json сохраняется);
    /// node_sets/node_notes — перезапись.
    private func writeAllLocked(_ archive: ChatArchive) -> Bool {
        var ok = true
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

    /// Полная замена таблицы nodes (вызывается под открытой транзакцией):
    /// последние известные имена/позиции/время приёма каждой ноды.
    private func writeNodesLocked(_ nodes: [MeshNode]) -> Bool {
        var ok = dbExec("DELETE FROM nodes")
        for node in nodes {
            ok = dbRun("INSERT OR REPLACE INTO nodes (node_num, long_name, short_name, latitude, longitude, alt, last_heard) VALUES (?,?,?,?,?,?,?)") { stmt in
                bindInt(stmt, 1, Int64(node.num))
                bindText(stmt, 2, node.longName)
                bindText(stmt, 3, node.shortName)
                bindDouble(stmt, 4, node.latitude)
                bindDouble(stmt, 5, node.longitude)
                bindInt(stmt, 6, node.altitude.map(Int64.init))
                bindText(stmt, 7, node.lastHeard.map(dateToStr))
            } && ok
        }
        return ok
    }

    /// Прочитать архив из SQLite
    private func readArchive() -> LoadedArchive {
        var loaded = LoadedArchive()
        // Пагинация истории (0.16.0 §1): окно из последних historyPageSize
        // сообщений на чат + курсор (rowid самой старой загруженной строки)
        // для «загрузить более старые»; порядок отображения не меняется
        // (по возрастанию id — как полная выборка)
        var convKeys: [String] = []
        dbQuery("SELECT conv_key FROM messages GROUP BY conv_key") { stmt in
            if let key = colText(stmt, 0) { convKeys.append(key) }
        }
        for convKey in convKeys {
            var window: [(msg: ChatMessage, id: Int64)] = []
            dbQuery("SELECT conv_key, id, packet_id, from_node, text, date, is_incoming, status, channel_index, reply_id, lat, lon, alt FROM messages WHERE conv_key = ? ORDER BY id DESC LIMIT ?",
                    { stmt in
                        bindText(stmt, 1, convKey)
                        bindInt(stmt, 2, Int64(Self.historyPageSize))
                    }) { stmt in
                guard let row = messageRowFromStmt(stmt) else { return }
                window.append((row.message, row.id))
            }
            // window — DESC (новые первыми): самая старая загруженная = last
            if let oldest = window.last?.id {
                loaded.messageCursors[convKey] = oldest
            }
            for row in window.reversed() {
                let msg = row.msg
                if convKey.hasPrefix("node:") {
                    if let num = UInt32(convKey.dropFirst(5)) { loaded.direct[num, default: []].append(msg) }
                } else if convKey.hasPrefix("chan:") {
                    if let idx = Int32(convKey.dropFirst(5)) { loaded.channels[idx, default: []].append(msg) }
                }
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
        dbQuery("SELECT node_num, long_name, short_name, latitude, longitude, alt, last_heard FROM nodes ORDER BY node_num") { stmt in
            guard let num = colInt(stmt, 0), let n = UInt32(exactly: num) else { return }
            // userID не персистится — восстанавливается из номера (единый
            // формат "!%08x"); канал/телеметрия — состояние сессии (дамп рации)
            var node = MeshNode(num: n,
                                longName: colText(stmt, 1) ?? "",
                                shortName: colText(stmt, 2) ?? "",
                                userID: String(format: "!%08x", n),
                                lastHeard: colText(stmt, 6).flatMap { Self.isoFormatter.date(from: $0) })
            node.latitude = colDouble(stmt, 3)
            node.longitude = colDouble(stmt, 4)
            node.altitude = colInt(stmt, 5).flatMap { Int32(exactly: $0) }
            loaded.nodes[n] = node
        }
        // Конфигурация каналов (0.13.1): имена/роли без PSK — список каналов
        // доступен до подключения (паттерн nodes); pskKnown=false до
        // следующего config-дампа (PSK-аудит по этим каналам молчит)
        dbQuery("SELECT idx, name, role, uplink FROM channels ORDER BY idx") { stmt in
            guard let idx = colInt(stmt, 0), let i = Int32(exactly: idx) else { return }
            let ch = ChannelInfo(index: i,
                                 name: colText(stmt, 1) ?? "",
                                 uplinkEnabled: (colInt(stmt, 3) ?? 1) != 0,
                                 roleRaw: Int32(colInt(stmt, 2) ?? 0),
                                 pskSize: 0, psk: Data(), pskKnown: false)
            loaded.channelInfos.append(ch)
        }
        // Офлайн-очередь отправки (0.15.0 §3): восстановление при init сессии
        loaded.offlineSends = loadOfflineSendsLocked()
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
