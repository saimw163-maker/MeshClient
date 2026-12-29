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
    @EnvironmentObject var session: MeshSession
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    /// Локализация (0.16.0 §3): выбор языка — зеркало Android
    /// Настройки → «Язык» (SharedPreferences); изменение применяется
    /// мгновенно (rebuild корневого вью через .id(L10n.rootIdentifier))
    @State private var languagePref = L10n.preference
    @State private var showDiagnostics = false
    @State private var showHelp = false
    /// Ошибка экспорта истории (alert; текст — в exportErrorMessage)
    @State private var showExportError = false
    @State private var exportErrorMessage = ""

    var body: some View {
        Form {
            Section(L("settings_language_title")) {
                Picker(L("settings_language_title"), selection: $languagePref) {
                    ForEach(L10n.Preference.allCases, id: \.self) { pref in
                        Text(languageLabel(pref)).tag(pref)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: languagePref) { _, newValue in
                    L10n.preference = newValue
                }

                Text(L("settings_language_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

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

            Section("Чаты") {
                Toggle("Показывать позиционные рассылки каналов", isOn: Binding(
                    get: { session.showChannelPositions },
                    set: { session.setShowChannelPositions($0) }
                ))
                Text("Выключено (по умолчанию): позиции, которые рации других "
                   + "узлов транслируют в канал (LongFast и др.), обновляют их "
                   + "координаты на карте, но не создают сообщения в чатах "
                   + "каналов — как в официальном клиенте Meshtastic. Личные "
                   + "позиции (отправленные в личный чат) показываются всегда.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Экспорт истории") {
                // Экспорт всей истории одним файлом (фича 0.10.0; паритет
                // с Android SettingsScreen → «Экспорт всей истории…»)
                ChatExportUI.ExportMenu(label: "Экспорт всей истории…",
                                  help: "Сохранить все личные чаты и каналы в один файл (JSON, CSV или HTML)",
                                  session: session, target: .all,
                                  chatTitle: "Все чаты",
                                  onError: {
                                      exportErrorMessage = $0
                                      showExportError = true
                                  })
                    .disabled(!ChatExportUI.hasAnyHistory(session: session))
                Text("Все личные чаты и каналы одним файлом в формате JSON, "
                   + "CSV или HTML. Tapback-реакции не экспортируются.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Алерты") {
                Toggle("Включить алерты нод", isOn: Binding(
                    get: { session.alertsEnabled },
                    set: { session.setAlertsEnabled($0) }
                ))
                Toggle("Новая нода в сети", isOn: Binding(
                    get: { session.notifyAboutNewNodes },
                    set: { session.setNotifyAboutNewNodes($0) }
                ))
                Toggle("Нода пропала (не слышна N часов)", isOn: Binding(
                    get: { session.notHeardAlertEnabled },
                    set: { session.setNotHeardAlertEnabled($0) }
                ))
                Toggle("Только для избранных нод", isOn: Binding(
                    get: { session.alertsFavoritesOnly },
                    set: { session.setAlertsFavoritesOnly($0) }
                ))
                Stepper("Порог батареи: \(session.batteryAlertThreshold)%",
                        value: Binding(
                            get: { session.batteryAlertThreshold },
                            set: { session.setBatteryAlertThreshold($0) }
                        ), in: 5...50, step: 5)
                Stepper("Не слышна: \(session.notHeardAlertHours) ч",
                        value: Binding(
                            get: { session.notHeardAlertHours },
                            set: { session.setNotHeardAlertHours($0) }
                        ), in: 1...168, step: 1)
                Text("Уведомление, когда батарея ноды опускается ниже порога "
                   + "или нода не слышна N часов (сообщения в истории не "
                   + "погибают). Учитываются только реальные проценты батареи: "
                   + "питание USB и неизвестный уровень игнорируются. Своя "
                   + "нода не алертится. Новая нода уведомляется при первом "
                   + "упоминании в сети после загрузки базы — вне зависимости "
                   + "от «только для избранных»; при переподключении дамп "
                   + "базы молчит, чтобы не заспамить уведомлениями.")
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

            Section("Справка") {
                Button("Открыть справку…") {
                    showHelp = true
                }
                Text("Описание всех возможностей приложения: подключение, чаты, "
                   + "карта, управление нодами, трассировка маршрута, уровень "
                   + "приёма, телеметрия и настройки.")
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
        .alert("Ошибка экспорта", isPresented: $showExportError) {
            Button("ОК", role: .cancel) {}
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
