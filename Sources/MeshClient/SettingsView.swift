import SwiftUI

/// Тема приложения (Настройки → «Внешний вид», ⌘,) — зеркало Android
/// AppTheme (Настройки → «Внешний вид»): Системная / Светлая / Тёмная.
/// Выбор хранится в UserDefaults (@AppStorage) и применяется мгновенно.
enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "Системная"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }

    /// nil — следовать системной теме (без принудительной colorScheme)
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Окно настроек приложения (⌘,): «Внешний вид» — выбор темы.
/// Единственная настройка прикладного уровня (настройки рации — в
/// DeviceSettingsView, доступном из панели устройства).
struct SettingsView: View {
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @State private var showDiagnostics = false

    var body: some View {
        Form {
            Section("Внешний вид") {
                Picker("Тема", selection: $appTheme) {
                    ForEach(AppTheme.allCases) { theme in
                        Text(theme.label).tag(theme)
                    }
                }
                .pickerStyle(.segmented)

                Text("Применяется мгновенно: окно, пузыри чатов и фон "
                   + "в стиле Telegram следуют выбранной теме. «Системная» "
                   + "переключается вместе с темой macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Диагностика") {
                Button("Открыть журнал диагностики…") {
                    showDiagnostics = true
                }
                Text("Журнал работы приложения: подключения, трассировка, ошибки. "
                   + "Копируйте или сохраняйте копию для отчёта о проблеме.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .padding()
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsLogView()
        }
    }
}
