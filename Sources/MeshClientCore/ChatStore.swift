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
}

/// Пользовательские настройки нод (локальные + зеркалируются на рацию
/// admin-операциями favorite/ignored/muted)
struct NodePrefs {
    var favorites: Set<UInt32> = []
    var ignored: Set<UInt32> = []
    var muted: Set<UInt32> = []
}

/// Результат загрузки архива (типизированный, без громоздких кортежей)
struct LoadedArchive {
    var direct: [UInt32: [ChatMessage]] = [:]
    var channels: [Int32: [ChatMessage]] = [:]
    var reactions: [String: [Reaction]] = [:]
    var unread: [String: Int] = [:]
    var nodePrefs = NodePrefs()
}

/// Простое хранилище истории чатов в JSON (Application Support/MeshClient)
final class ChatStore {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "meshclient.store", qos: .utility)

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("MeshClient", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("chats.json")
    }

    private static func nodeSet(_ arr: [String]?) -> Set<UInt32> {
        guard let arr else { return [] }
        return Set(arr.compactMap { UInt32($0) })
    }

    /// Загружает архив; старый формат (плоский [nodeNum: messages]) читается как direct
    func load() -> LoadedArchive {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL) else { return LoadedArchive() }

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

    func save(direct: [UInt32: [ChatMessage]], channels: [Int32: [ChatMessage]],
              reactions: [String: [Reaction]], unread: [String: Int],
              prefs: NodePrefs) {
        queue.async { [fileURL] in
            var archive = ChatArchive()
            archive.direct = Dictionary(uniqueKeysWithValues: direct.map { (String($0.key), $0.value) })
            archive.channels = Dictionary(uniqueKeysWithValues: channels.map { (String($0.key), $0.value) })
            archive.reactions = reactions
            archive.unread = unread.isEmpty ? nil : unread
            archive.nodeFavorites = prefs.favorites.isEmpty ? nil : prefs.favorites.map(String.init).sorted()
            archive.nodeIgnored = prefs.ignored.isEmpty ? nil : prefs.ignored.map(String.init).sorted()
            archive.nodeMuted = prefs.muted.isEmpty ? nil : prefs.muted.map(String.init).sorted()
            guard let data = try? JSONEncoder.isoDate.encode(archive) else { return }
            try? data.write(to: fileURL, options: .atomic)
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
