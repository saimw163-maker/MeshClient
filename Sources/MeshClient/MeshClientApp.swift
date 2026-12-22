import SwiftUI
import MeshClientCore

@main
struct MeshClientApp: App {
    @StateObject private var session = MeshSession()
    /// Внешний вид: Настройки → «Внешний вид» (⌘,); зеркало Android
    /// AppThemeStore (SharedPreferences ↔ UserDefaults)
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    /// Открытие окна настроек (команда меню ⌘, и кнопка-слайдеры в тулбаре)
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(session)
                .frame(minWidth: 760, minHeight: 480)
                .preferredColorScheme(appTheme.colorScheme)
                .onAppear { session.start() }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // «Настройки…» (⌘,) — собственная команда вместо сцены Settings:
            // на macOS 27 связка Settings scene + sendAction(showSettingsWindow:)
            // сломана (действие возвращает true, но окно НЕ открывается —
            // проверено зондом на 27.2.1); openWindow(id:) — рабочий публичный API
            CommandGroup(after: .appInfo) {
                Button("Настройки…") {
                    openWindow(id: "app-settings")
                }
                .keyboardShortcut(",", modifiers: .command)
                // «Справка» — всегда доступна из главного меню (строки меню
                // macOS), не зависит от окна настроек
                Button("Справка") {
                    openWindow(id: "help")
                }
            }
        }

        // Окно настроек приложения: внешний вид/тема. Открывается палитрой
        // в тулбаре и командой меню (⌘,). preferredColorScheme не применяем:
        // окно настроек следует системной теме, главное окно — выбранной.
        Window("Настройки", id: "app-settings") {
            SettingsView()
                .environmentObject(session)
        }
        .windowResizability(.contentSize)

        // Окно справки: «MeshClient → Справка» в строке меню. Кнопка
        // «Готово» не нужна — окно закрывается штатно (⌘W/красная кнопка).
        Window("Справка", id: "help") {
            HelpView(showsDoneButton: false)
        }
        .windowResizability(.contentSize)
    }
}
