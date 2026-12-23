import Foundation

/// Архив чатов: личные чаты (по номеру узла) и групповые (по индексу канала).
/// Ключи хранятся строками — так JSON надёжнее.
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
    /// Опционально: в старых файлах формата поле отсутствует.
    var notifyAboutNewNodes: Bool? = nil
    /// Переключатель уведомления «нода пропала (не слышна N часов)»
    /// (дефолт: вкл). Опционально: в старых файлах формата поле отсутствует.
    var notHeardAlertEnabled: Bool? = nil
    /// Номера нод, замеченные за все сессии (дедупликация алерта
    /// «нода появилась»): при переподключении база льётся молча — шторма
    /// уведомлений нет. Опционально: в старых файлах формата поле отсутствует.
    var knownNodes: [UInt32]? = nil
    /// Локальные заметки нод (номер узла строкой → текст). Опционально:
    /// в старых файлах формата поле отсутствует.
    var nodeNotes: [String: String]? = nil
    /// Ручная (фиксированная) позиция своей ноды: персистится, чтобы
    /// координаты из настроек переживали перезапуск приложения (опционально:
    /// в старых файлах формата поле отсутствует).
    var manualPosition: ManualPosition? = nil
    /// Показ позиционных рассылок каналов как сообщений в чатах каналов
    /// (по умолчанию выключено). Опционально: в старых файлах формата
    /// поле отсутствует (nil = выключено).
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
    var nodePrefs = NodePrefs()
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
    /// (старые файлы без поля → false)
    public var showChannelPositions: Bool = false
}

/// Простое хранилище истории чатов в JSON (Application Support/MeshClient)
public final class ChatStore {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "meshclient.store", qos: .utility)
    /// Интервал debounce записи: save() в пределах интервала объединяются
    /// в одну запись (побеждает последнее состояние) — иначе весь chats.json
    /// перезаписывался бы на каждое сообщение активной сессии
    private static let saveDebounceInterval: TimeInterval = 0.6
    private var pendingArchive: ChatArchive?
    private var pendingWrite: DispatchWorkItem?

    /// fileURL — переопределение пути (юнит-тесты: временный файл вместо
    /// Application Support); nil — стандартный путь приложения
    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            return
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("MeshClient", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("chats.json")
    }

    private static func nodeSet(_ arr: [String]?) -> Set<UInt32> {
        guard let arr else { return [] }
        return Set(arr.compactMap { UInt32($0) })
    }

    /// Загружает архив; старый формат (плоский [nodeNum: messages]) читается как direct
    public func load() -> LoadedArchive {
        queue.sync {
            // Дочитываем отложенную запись (debounce save()), чтобы load()
            // видел актуальное состояние (save→load в тестах и при старте)
            flushPendingLocked()
            guard let data = loadableData() else { return LoadedArchive() }

            // Новый формат
            if let archive = try? JSONDecoder.isoDate.decode(ChatArchive.self, from: data) {
                var direct: [UInt32: [ChatMessage]] = [:]
                for (key, value) in archive.direct {
                    if let num = UInt32(key) { direct[num] = value }
                }
                var channels: [Int32: [ChatMessage]] = [:]
                for (key, value) in archive.channels {
                    if let idx = Int32(key) { channels[idx] = value }
                }
                var loaded = LoadedArchive()
                loaded.direct = direct
                loaded.channels = channels
                loaded.reactions = archive.reactions
                loaded.unread = archive.unread ?? [:]
        loaded.nodePrefs.favorites = Self.nodeSet(archive.nodeFavorites)
        loaded.nodePrefs.ignored = Self.nodeSet(archive.nodeIgnored)
        loaded.nodePrefs.muted = Self.nodeSet(archive.nodeMuted)
        loaded.mutedChannels = Set((archive.channelMuted ?? []).compactMap { Int32(exactly: $0) })
        loaded.alertsEnabled = archive.alertsEnabled ?? true
        loaded.alertsFavoritesOnly = archive.alertsFavoritesOnly ?? true
        loaded.batteryAlertThreshold = archive.batteryAlertThreshold ?? 20
        loaded.notHeardAlertHours = archive.notHeardAlertHours ?? 24
        loaded.notifyAboutNewNodes = archive.notifyAboutNewNodes ?? true
        loaded.notHeardAlertEnabled = archive.notHeardAlertEnabled ?? true
        loaded.knownNodes = Set(archive.knownNodes ?? [])
                // Ключи заметок — строки (номера нод): конвертируем обратно
                if let notes = archive.nodeNotes {
                    for (key, value) in notes {
                        if let num = UInt32(key) { loaded.nodePrefs.notes[num] = value }
                    }
                }
                loaded.manualPosition = archive.manualPosition
                loaded.showChannelPositions = archive.showChannelPositions ?? false
                return loaded
            }

            // Старый формат: [String(nodeNum): [ChatMessage]]
            if let legacy = try? JSONDecoder.isoDate.decode([String: [ChatMessage]].self, from: data) {
                var direct: [UInt32: [ChatMessage]] = [:]
                for (key, value) in legacy {
                    if let num = UInt32(key) { direct[num] = value }
                }
                var loaded = LoadedArchive()
                loaded.direct = direct
                return loaded
            }

            return LoadedArchive()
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

    /// Бэкап chats.json (ROADMAP 1.5): пишется перед каждой записью; load()
    /// откатывается на него, если основной файл повреждён.
    private var backupURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("json.bak")
    }

    /// Данные основного файла или откат на .bak (ROADMAP 1.5): если основной
    /// файл отсутствует/повреждён (не декодируется ни новый, ни старый формат)
    /// — берём .bak. Иначе повреждение истории означало бы её потерю.
    private func loadableData() -> Data? {
        if let d = try? Data(contentsOf: fileURL) {
            if (try? JSONDecoder.isoDate.decode(ChatArchive.self, from: d)) != nil
                || (try? JSONDecoder.isoDate.decode([String: [ChatMessage]].self, from: d)) != nil {
                return d
            }
        }
        return try? Data(contentsOf: backupURL)
    }

    private func writeToDisk(_ archive: ChatArchive) {
        guard let data = try? JSONEncoder.isoDate.encode(archive) else { return }
        // .bak перед записью (ROADMAP 1.5): бэкап предыдущей версии — на случай
        // повреждения основного файла (load() откатится на .bak).
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: backupURL)
            try? FileManager.default.copyItem(at: fileURL, to: backupURL)
        }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Принудительно записать отложенное сохранение (важные моменты сессии —
    /// например, обрыв соединения; load() вызывает сброс автоматически)
    public func flushNow() {
        queue.sync { flushPendingLocked() }
    }

    /// Вызывается под queue.sync: serial-очередь гарантирует, что отложенная
    /// запись либо уже завершена, либо ещё не началась — двойной записи нет
    private func flushPendingLocked() {
        pendingWrite?.cancel()
        pendingWrite = nil
        if let archive = pendingArchive {
            pendingArchive = nil
            writeToDisk(archive)
        }
    }
}

private extension JSONEncoder {
    static var isoDate: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

private extension JSONDecoder {
    static var isoDate: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
