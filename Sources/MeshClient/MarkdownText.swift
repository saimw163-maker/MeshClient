import SwiftUI

/// Лёгкий рендерер Markdown для справки (без внешних зависимостей).
///
/// Поддерживает подмножество, которое использует `HelpContent`: заголовки
/// `#`/`##`/`###`, абзацы, маркированные (`- `) и нумерованные (`1. `)
/// списки, цитаты `> `, разделитель `---`, инлайн-разметку **жирный**,
/// *курсив*, `код` и [ссылки](url). Логика зеркалит Android
/// `MarkdownView.kt` (паритет рендера).
enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case bulletList([String])
    case numberedList([String])
    case quote(String)
    case hr
}

/// Разбор Markdown-документа в блоки (построчно).
func parseMarkdownBlocks(_ md: String) -> [MarkdownBlock] {
    var blocks: [MarkdownBlock] = []
    let lines = md.components(separatedBy: "\n")
    var i = 0
    let numberedListPattern = #"^\d+\.\s"#

    func isBlockStart(_ t: String) -> Bool {
        !t.isEmpty && (t.hasPrefix("#") || t.hasPrefix("- ") || t.hasPrefix("* ")
            || t.hasPrefix("> ") || t == "---"
            || t.range(of: numberedListPattern, options: .regularExpression) != nil)
    }
    func headingText(_ t: String) -> String {
        String(t.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
    }

    while i < lines.count {
        let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            i += 1
        } else if trimmed.hasPrefix("###") {
            blocks.append(.heading(3, headingText(trimmed))); i += 1
        } else if trimmed.hasPrefix("##") {
            blocks.append(.heading(2, headingText(trimmed))); i += 1
        } else if trimmed.hasPrefix("#") {
            blocks.append(.heading(1, headingText(trimmed))); i += 1
        } else if trimmed == "---" || trimmed == "***" {
            blocks.append(.hr); i += 1
        } else if trimmed.hasPrefix("> ") {
            var sb = String(trimmed.dropFirst(2))
            i += 1
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("> ") else { break }
                sb += " " + String(t.dropFirst(2))
                i += 1
            }
            blocks.append(.quote(sb))
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            var items: [String] = []
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("- ") || t.hasPrefix("* ") {
                    items.append(String(t.dropFirst(2))); i += 1
                } else if t.isEmpty || isBlockStart(t) {
                    break
                } else {
                    if !items.isEmpty { items[items.count - 1] += " " + t }
                    i += 1
                }
            }
            blocks.append(.bulletList(items))
        } else if trimmed.range(of: numberedListPattern, options: .regularExpression) != nil {
            var items: [String] = []
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.range(of: numberedListPattern, options: .regularExpression) != nil {
                    items.append(t.replacingOccurrences(
                        of: #"^\d+\.\s+"#, with: "", options: .regularExpression))
                    i += 1
                } else if t.isEmpty || isBlockStart(t) {
                    break
                } else {
                    if !items.isEmpty { items[items.count - 1] += " " + t }
                    i += 1
                }
            }
            blocks.append(.numberedList(items))
        } else {
            var sb = trimmed
            i += 1
            while i < lines.count && !isBlockStart(lines[i].trimmingCharacters(in: .whitespaces)) {
                sb += " " + lines[i].trimmingCharacters(in: .whitespaces)
                i += 1
            }
            blocks.append(.paragraph(sb))
        }
    }
    return blocks
}

/// Инлайн-разметка → `Text` (конкатенация стилизованных фрагментов):
/// **жирный**, *курсив*, `код`, [текст](url). Форматирование не вкладывается —
/// последовательного сканера достаточно (паритет с Android).
func markdownInlineText(_ text: String) -> Text {
    let chars = Array(text)
    let n = chars.count
    var result = Text("")
    var plain = ""

    func find(_ target: Character, from: Int) -> Int? {
        var j = from
        while j < n { if chars[j] == target { return j }; j += 1 }
        return nil
    }
    func findBold(from: Int) -> Int? {
        var j = from
        while j < n - 1 { if chars[j] == "*" && chars[j + 1] == "*" { return j }; j += 1 }
        return nil
    }
    func flush() {
        if !plain.isEmpty { result = result + Text(plain); plain = "" }
    }

    var i = 0
    while i < n {
        let c = chars[i]
        if c == "*", i + 1 < n, chars[i + 1] == "*", let end = findBold(from: i + 2) {
            flush()
            result = result + Text(String(chars[i + 2..<end])).bold()
            i = end + 2
        } else if c == "*", let end = find("*", from: i + 1) {
            flush()
            result = result + Text(String(chars[i + 1..<end])).italic()
            i = end + 1
        } else if c == "`", let end = find("`", from: i + 1) {
            flush()
            result = result + Text(String(chars[i + 1..<end]))
                .font(.system(.body, design: .monospaced))
            i = end + 1
        } else if c == "[", let cb = find("]", from: i + 1), cb + 1 < n, chars[cb + 1] == "(",
                  let cp = find(")", from: cb + 2) {
            flush()
            result = result + Text(String(chars[i + 1..<cb])).foregroundColor(.accentColor)
            i = cp + 1
        } else {
            plain.append(c)
            i += 1
        }
    }
    flush()
    return result
}

/// Кэш разобранной разметки: контент markdown статичен (HelpContent),
/// повторный парсинг на каждый re-render SwiftUI — лишняя работа.
/// Поток-безопасно (NSLock); ёмкость не ограничена (контент статичен и мал).
private final class MarkdownBlocksCache {
    static let shared = MarkdownBlocksCache()
    private var cache: [String: [MarkdownBlock]] = [:]
    private let lock = NSLock()

    func blocks(for markdown: String) -> [MarkdownBlock] {
        lock.lock()
        let hit = cache[markdown]
        lock.unlock()
        if let hit { return hit }
        let parsed = parseMarkdownBlocks(markdown)
        lock.lock()
        cache[markdown] = parsed
        lock.unlock()
        return parsed
    }
}

/// Отрисовка Markdown-документа: заголовки, абзацы, списки, цитаты,
/// разделители. Скролл — на вызывающей стороне (обёрните в ScrollView).
struct MarkdownText: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(MarkdownBlocksCache.shared.blocks(for: markdown).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    markdownInlineText(text)
                        .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                        .padding(.top, 8)
                case .paragraph(let text):
                    markdownInlineText(text)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                case .bulletList(let items):
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                            markdownInlineText(item)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                case .numberedList(let items):
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                        HStack(alignment: .top, spacing: 6) {
                            Text("\(idx + 1).")
                            markdownInlineText(item)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                case .quote(let text):
                    markdownInlineText(text)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                case .hr:
                    Divider().padding(.vertical, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
