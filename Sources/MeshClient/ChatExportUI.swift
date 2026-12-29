import SwiftUI
import AppKit
import MeshClientCore
import UniformTypeIdentifiers

/// Экспорт истории чатов (фича 0.10.0): выбор формата → NSSavePanel → запись.
/// Общий слой для ChatView / GroupChatView («экспорт этого чата») и
/// SettingsView («экспорт всей истории»). Построители данных — чистый
/// ChatExport (MeshClientCore); здесь только UI/AppKit-обвязка.
enum ChatExportUI {

    /// Версия приложения для шапки экспорта: из бандла (CFBundleShortVersionString,
    /// проставляет make_app.sh); фолбэк — запуск без бандла (отладка/тесты)
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// Снапшот «личного чата» из БД (по номеру узла): полная выборка —
    /// оконная загрузка сессии (пагинация истории, 0.16.0 §1) на экспорт
    /// не влияет
    @MainActor
    static func snapshot(nodeNum: UInt32, session: MeshSession) -> ChatExport.Snapshot {
        ChatExport.makeSnapshot(direct: [nodeNum: session.allMessages(nodeNum: nodeNum)],
                                channels: [:],
                                nodes: session.nodes,
                                channelInfos: session.channels,
                                myNodeNum: session.myNodeNum)
    }

    /// Снапшот «группового чата канала» из БД (по индексу канала): полная
    /// выборка (семантика как у snapshot(nodeNum:))
    @MainActor
    static func snapshot(channelIndex: Int32, session: MeshSession) -> ChatExport.Snapshot {
        ChatExport.makeSnapshot(direct: [:],
                                channels: [channelIndex: session.allMessages(channelIndex: channelIndex)],
                                nodes: session.nodes,
                                channelInfos: session.channels,
                                myNodeNum: session.myNodeNum)
    }

    /// Снапшот «вся история»: все личные чаты + все каналы одним файлом
    /// (пустые чаты опускаются — экспортировать пустое не имеет смысла);
    /// полная выборка из БД на каждый чат (пагинация истории, 0.16.0 §1)
    @MainActor
    static func allHistorySnapshot(session: MeshSession) -> ChatExport.Snapshot {
        var direct: [UInt32: [ChatMessage]] = [:]
        for (num, msgs) in session.conversations where !msgs.isEmpty {
            direct[num] = session.allMessages(nodeNum: num)
        }
        var channels: [Int32: [ChatMessage]] = [:]
        for (idx, msgs) in session.channelMessages where !msgs.isEmpty {
            channels[idx] = session.allMessages(channelIndex: idx)
        }
        return ChatExport.makeSnapshot(direct: direct,
                                channels: channels,
                                nodes: session.nodes,
                                channelInfos: session.channels,
                                myNodeNum: session.myNodeNum)
    }

    /// Есть ли вообще история для экспорта (для disabled-состояния)
    @MainActor
    static func hasAnyHistory(session: MeshSession) -> Bool {
        session.conversations.values.contains { !$0.isEmpty }
            || session.channelMessages.values.contains { !$0.isEmpty }
    }

    /// «MeshClient-<чат>-YYYY-MM-DD.<ext>» (дата — локальная, как в UI);
    /// заголовок санитизируется от разделителей путей и запрещённых символов
    static func suggestedFilename(chatTitle: String, format: ChatExport.Format, date: Date = Date()) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        let datePart = df.string(from: date)
        let safe = chatTitle
            .replacingOccurrences(of: #"[/\\:*?"<>|\r\n\t]"#,
                                  with: "_", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = safe.isEmpty ? L("export_chat_fallback") : safe
        return "MeshClient-\(title)-\(datePart).\(format.fileExtension)"
    }

    /// UTI формата для панели сохранения (json/csv/html — стандартные типы)
    static func contentType(_ format: ChatExport.Format) -> UTType {
        switch format {
        case .json: return .json
        case .csv: return .commaSeparatedText
        case .html: return .html
        }
    }

    /// Записать экспорт через NSSavePanel (AppKit; из SwiftUI-действия —
    /// штатно на macOS 14). Ошибки записи — через onError (alert во вью).
    @MainActor
    static func save(snapshot: ChatExport.Snapshot, format: ChatExport.Format,
                     chatTitle: String, onError: @escaping (String) -> Void) {
        let panel = NSSavePanel()
        panel.title = L("export_panel_title")
        panel.prompt = L("common_save")
        panel.allowedContentTypes = [contentType(format)]
        panel.nameFieldStringValue = suggestedFilename(chatTitle: chatTitle, format: format)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // Построение данных и запись — на фоновой очереди (ревью P1.7:
            // на большой истории main-thread подвешивал бы UI); onError —
            // обратно на main (мутация @State во вью)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = ChatExport.data(snapshot, format: format,
                                               version: appVersion, exportedAt: Date())
                    try data.write(to: url, options: .atomic)
                    Diagnostics.log("Экспорт истории: \(url.path) (\(format.rawValue), «\(chatTitle)», \(data.count) байт)")
                } catch {
                    Diagnostics.log("Ошибка экспорта истории: \(error.localizedDescription)")
                    DispatchQueue.main.async {
                        onError(L("export_save_failed", error.localizedDescription))
                    }
                }
            }
        }
    }

    /// Что экспортируем: личный чат, групповой чат канала или вся история
    enum Target {
        case node(UInt32)
        case channel(Int32)
        case all
    }

    /// Меню «Экспорт истории…» (три формата → NSSavePanel → запись).
    /// Снапшот строится лениво — в момент выбора формата (актуальное
    /// состояние сессии на момент клика).
    /// Имя отличается от SwiftUI.Menu намеренно (без коллизии имён)
    struct ExportMenu: View {
        var label: String = L("export_menu_label")
        var help: String = L("export_menu_help")
        let session: MeshSession
        let target: Target
        /// Заголовок чата для suggested filename
        let chatTitle: String
        let onError: (String) -> Void

        var body: some View {
            Menu {
                ForEach(ChatExport.Format.allCases, id: \.rawValue) { format in
                    Button(format.rawValue.uppercased()) {
                        save(format: format)
                    }
                }
            } label: {
                Label(label, systemImage: "square.and.arrow.up")
            }
            .help(help)
        }

        @MainActor
        private func save(format: ChatExport.Format) {
            let snapshot: ChatExport.Snapshot
            switch target {
            case .node(let num): snapshot = ChatExportUI.snapshot(nodeNum: num, session: session)
            case .channel(let index): snapshot = ChatExportUI.snapshot(channelIndex: index, session: session)
            case .all: snapshot = ChatExportUI.allHistorySnapshot(session: session)
            }
            ChatExportUI.save(snapshot: snapshot, format: format,
                              chatTitle: chatTitle, onError: onError)
        }
    }
}

/// Экспорт позиций нод (0.13.0 §3): формат → NSSavePanel → запись
/// (порт Android MapScreen «📤 Позиции»). Построители — чистый
/// NodePositionsExport (MeshClientCore; паритет с Android).
enum NodePositionsSave {
    @MainActor
    static func save(points: [NodePositionsExport.Point],
                     format: NodePositionsExport.Format,
                     onError: @escaping (String) -> Void) {
        let panel = NSSavePanel()
        panel.title = L("export_positions")
        panel.prompt = L("common_save")
        // gpx/kml — расширенные типы; нет в системе — без ограничения
        if let ext = UTType(filenameExtension: format.rawValue) {
            panel.allowedContentTypes = [ext]
        }
        panel.nameFieldStringValue = NodePositionsExport.suggestedFilename(format)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // Построение и запись — на фоновой очереди (паттерн ChatExportUI.save)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = NodePositionsExport.data(points, format: format)
                    try data.write(to: url, options: .atomic)
                    Diagnostics.log("Экспорт позиций: \(url.path) (\(format.rawValue), \(data.count) байт)")
                } catch {
                    Diagnostics.log("Ошибка экспорта позиций: \(error.localizedDescription)")
                    DispatchQueue.main.async {
                        onError(L("export_save_failed", error.localizedDescription))
                    }
                }
            }
        }
    }
}
