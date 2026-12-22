import Foundation

/// Файловая диагностика: пишет в Application Support/MeshClient/diagnostics.log.
/// Надёжнее NSLog/unified log (который на этой системе сообщения приложения не показывает).
/// Публичный `url` — для экрана «Диагностика» в UI (чтение/экспорт журнала).
public enum Diagnostics {
    public static let url: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("MeshClient", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("diagnostics.log")
    }()

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let maxSize: UInt64 = 2 * 1024 * 1024

    /// Последовательная очередь записи: конкурентные глобальные async-блоки
    /// открывали файл параллельно (seekToEnd+write у нескольких потоков) —
    /// строки лога перемешивались и рвались (наблюдено в diagnostics.log)
    private static let writeQueue = DispatchQueue(label: "meshclient.diagnostics.write")

    public static func log(_ message: String) {
        NSLog("MeshClient: %@", message)
        // Форматирование и запись — на одной последовательной очереди
        // (ISO8601DateFormatter тоже не thread-safe)
        writeQueue.async {
            let line = "[\(formatter.string(from: Date()))] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            // Ротация: если файл большой — начинаем заново
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64, size > maxSize {
                try? FileManager.default.removeItem(at: url)
            }
            if FileManager.default.fileExists(atPath: url.path),
               let fh = try? FileHandle(forWritingTo: url) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
