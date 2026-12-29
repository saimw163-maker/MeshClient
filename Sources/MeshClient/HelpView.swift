import SwiftUI
import MeshClientCore

/// Экран справки: Markdown-документ `HelpContent` (зеркало docs/HELP.md
/// и Android assets/help.md), отрисовка через `MarkdownText` (порт Android
/// MarkdownView.kt). Используется в двух контекстах:
/// - sheet из настроек приложения (`showsDoneButton = true` — кнопка
///   «Готово» закрывает sheet через dismiss);
/// - отдельное окно из строки меню «MeshClient → Справка»
///   (`showsDoneButton = false` — окно закрывается штатно, ⌘W/красная кнопка).
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss
    // Локализация (0.16.0 §3): при открытой справке смена языка не
    // перерисовывает её (окно справки не читает session); при закрытии/
    // повторном открытии контент пересоздаётся — L() читает актуальный язык
    var showsDoneButton: Bool = true

    var body: some View {
        NavigationStack {
            ScrollView {
                MarkdownText(markdown: HelpContent.markdown)
                    .padding(20)
            }
            .navigationTitle(L("menu_help"))
            .toolbar {
                if showsDoneButton {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("common_done")) { dismiss() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 640)
    }
}
