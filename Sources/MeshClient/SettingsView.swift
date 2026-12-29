import SwiftUI
import MeshClientCore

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
        case .system: return L("settings_theme_system")
        case .light: return L("settings_theme_light")
        case .dark: return L("settings_theme_dark")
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
    @EnvironmentObject var session: MeshSession
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    /// Локализация (0.16.0 §3): выбор языка пишется через
    /// session.setLanguage (UserDefaults + languageTick — перерисовка
    /// @EnvironmentObject-вью; @AppStorage в контенте окон не срабатывает —
    /// находка 29.12). Зеркало Android Настройки → «Язык» (LanguageStore +
    /// recreate — иной механизм, там работает)
    @State private var showDiagnostics = false
    @State private var showHelp = false
    /// Ошибка экспорта истории (alert; текст — в exportErrorMessage)
    @State private var showExportError = false
    @State private var exportErrorMessage = ""

    var body: some View {
        Form {
            Section(L("settings_language_title")) {
                Picker(L("settings_language_title"), selection: Binding(
                    get: { L10n.preference },
                    set: { session.setLanguage($0) }
                )) {
                    ForEach(L10n.Preference.allCases, id: \.self) { pref in
                        Text(languageLabel(pref)).tag(pref)
                    }
                }
                .pickerStyle(.segmented)

                Text(L("settings_language_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("settings_appearance")) {
                Picker(L("settings_theme_label"), selection: $appTheme) {
                    ForEach(AppTheme.allCases) { theme in
                        Text(theme.label).tag(theme)
                    }
                }
                .pickerStyle(.segmented)

                Text(L("settings_appearance_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("settings_chats")) {
                Toggle(L("settings_show_channel_positions"), isOn: Binding(
                    get: { session.showChannelPositions },
                    set: { session.setShowChannelPositions($0) }
                ))
                Text(L("settings_channel_positions_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("settings_export_history")) {
                // Экспорт всей истории одним файлом (фича 0.10.0; паритет
                // с Android SettingsScreen → «Экспорт всей истории…»)
                ChatExportUI.ExportMenu(label: L("export_all_history"),
                                  help: L("export_all_history_help"),
                                  session: session, target: .all,
                                  chatTitle: L("export_all_chats"),
                                  onError: {
                                      exportErrorMessage = $0
                                      showExportError = true
                                  })
                    .disabled(!ChatExportUI.hasAnyHistory(session: session))
                Text(L("settings_export_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("alerts_title")) {
                Toggle(L("alerts_enable"), isOn: Binding(
                    get: { session.alertsEnabled },
                    set: { session.setAlertsEnabled($0) }
                ))
                Toggle(L("alerts_new_node"), isOn: Binding(
                    get: { session.notifyAboutNewNodes },
                    set: { session.setNotifyAboutNewNodes($0) }
                ))
                Toggle(L("alerts_not_heard"), isOn: Binding(
                    get: { session.notHeardAlertEnabled },
                    set: { session.setNotHeardAlertEnabled($0) }
                ))
                Toggle(L("alerts_favorites_only"), isOn: Binding(
                    get: { session.alertsFavoritesOnly },
                    set: { session.setAlertsFavoritesOnly($0) }
                ))
                Stepper(L("alerts_battery_threshold", session.batteryAlertThreshold),
                        value: Binding(
                            get: { session.batteryAlertThreshold },
                            set: { session.setBatteryAlertThreshold($0) }
                        ), in: 5...50, step: 5)
                Stepper(L("alerts_not_heard_hours", session.notHeardAlertHours),
                        value: Binding(
                            get: { session.notHeardAlertHours },
                            set: { session.setNotHeardAlertHours($0) }
                        ), in: 1...168, step: 1)
                Text(L("alerts_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("settings_diagnostics")) {
                Button(L("settings_diagnostics_open")) {
                    showDiagnostics = true
                }
                Text(L("settings_diagnostics_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("menu_help")) {
                Button(L("settings_help_open")) {
                    showHelp = true
                }
                Text(L("settings_help_caption"))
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
        .sheet(isPresented: $showHelp) {
            HelpView()
        }
        .alert(Text(L("export_error_title")), isPresented: $showExportError) {
            Button(L("common_ok"), role: .cancel) {}
        } message: {
            Text(exportErrorMessage)
        }
    }
}

// MARK: - Локализация (0.16.0 §3)

extension SettingsView {
    /// Метка в пикере: «Системный» локализуется; названия языков пишутся
    /// на своём языке (стандартная практика — пользователь должен найти
    /// свой язык в списке независимо от текущего языка UI)
    private func languageLabel(_ pref: L10n.Preference) -> String {
        switch pref {
        case .system: return L("settings_language_system")
        case .ru: return "Русский"
        case .en: return "English"
        }
    }
}
