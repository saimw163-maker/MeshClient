import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import MeshClientCore

/// Журнал диагностики в приложении: хвост файла diagnostics.log
/// (последние 800 строк), автообновление каждые 3 с, копирование в буфер
/// и сохранение копии через save panel. Паритет с Android: секция
/// «Диагностика» в настройках. Нужен для отчёта о проблемах (например,
/// трассировки) без открытия терминала.
struct DiagnosticsLogView: View {
    @State private var text: String = ""
    @State private var statusNote: String?
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(L("settings_diagnostics_log_title")).font(.headline)
                Spacer()
                if let statusNote {
                    Text(statusNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button(L("common_copy")) { copyToClipboard() }
                Button(L("common_save_ellipsis")) { saveCopy() }
                Button(L("common_refresh")) { reload() }
            }
            Text(Diagnostics.url.path)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            ScrollView {
                Text(text.isEmpty ? L("settings_diagnostics_empty") : text)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
        }
        .padding()
        .frame(width: 760, height: 520)
        .onAppear { reload() }
        .onReceive(timer) { _ in reload(quiet: true) }
    }

    /// Хвост журнала: последние 800 строк (файл ротируется на 2 МБ)
    private func reload(quiet: Bool = false) {
        guard let contents = try? String(contentsOf: Diagnostics.url, encoding: .utf8) else {
            if !quiet {
                text = ""
                statusNote = L("settings_diagnostics_not_found")
            }
            return
        }
        let lines = contents.components(separatedBy: "\n")
        text = lines.suffix(800).joined(separator: "\n")
    }

    private func copyToClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        statusNote = L("settings_diagnostics_copied", max(1, text.count / 1024))
    }

    private func saveCopy() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "diagnostics.log"
        panel.allowedContentTypes = [.log, .plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                statusNote = L("settings_diagnostics_saved", url.lastPathComponent)
            } catch {
                statusNote = L("settings_diagnostics_save_error", error.localizedDescription)
            }
        }
    }
}
