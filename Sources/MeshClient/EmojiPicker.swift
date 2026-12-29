import SwiftUI
import MeshClientCore

/// Попап-выбор эмодзи: курируемый список по категориям.
/// Выбранный эмодзи передаётся в onPick: в текст сообщения (обычный UTF-8 —
/// совместим со всеми клиентами Meshtastic) или, в режиме реакции, — как
/// tapback-реакция (заголовок задаёт вызывающий).
struct EmojiPickerView: View {
    var onPick: (String) -> Void
    /// Заголовок (например «Реакция» в режиме реакции); nil — не показывать
    var title: String? = nil

    /// Вычисляемое (не static let): метки пересчитываются при смене языка
    /// (L10n.language читается на каждый рендер)
    private static var categories: [(String, [String])] {
        [
        (L("emoji_cat_smileys"), [
            "😀", "😃", "😄", "😁", "😆", "😅", "😂", "🤣", "😊", "😇",
            "🙂", "🙃", "😉", "😌", "😍", "🥰", "😘", "😋", "😛", "🤪",
            "🤩", "🥳", "😎", "🤓", "🧐", "😐", "😑", "🙄", "😏", "😣",
            "😥", "😮", "😪", "😫", "😴", "😞", "😔", "😟", "😕", "🙁",
            "😢", "😭", "😤", "😠", "😡", "🤬", "😈", "💀", "👻", "🤖",
        ]),
        (L("emoji_cat_gestures"), [
            "👍", "👎", "👌", "🤌", "✌️", "🤞", "🤟", "🤘", "🤙", "👈",
            "👉", "👆", "👇", "☝️", "👋", "🤚", "🖐️", "✋", "🖖", "🤝",
            "🙏", "👏", "🙌", "👐", "🤲", "💪", "👀", "🫡", "🤷", "🤦",
        ]),
        (L("emoji_cat_hearts"), [
            "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍", "🤎", "💔",
            "❣️", "💕", "💞", "💓", "💗", "💖", "💘", "💝", "💌", "💯",
        ]),
        (L("emoji_cat_nature"), [
            "🌸", "🌹", "🌺", "🌻", "🌼", "🌷", "🌳", "🌲", "🍀", "🍁",
            "🌈", "☀️", "🌙", "⭐", "⚡", "🔥", "💧", "🌊", "✨", "🐺",
            "🦅", "🐻", "🦊", "🐗", "🐿️",
        ]),
        (L("emoji_cat_misc"), [
            "📻", "📶", "📡", "🛰️", "🔦", "🗼", "🎉", "🎊", "🎁", "🏆",
            "🎯", "🔔", "🎵", "🎶", "✅", "❌", "⚠️", "🚫", "⏰", "📅",
            "📍", "📌", "🔒", "🔓", "🔑", "💡", "🔋", "🧭", "🗺️", "⛺",
            "🏠", "🚗", "🚲", "🚀", "✈️", "💬", "📝", "📷", "🎧", "📱",
            "💻", "⌚", "🛠️", "📦", "🚩", "🏁", "☕", "🍕", "🍺", "🥂",
        ]),
        ]
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let title {
                    Text(title)
                        .font(.headline)
                }
                ForEach(Self.categories, id: \.0) { category, emojis in
                    Text(category)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 2),
                                             count: 10), spacing: 2) {
                        ForEach(emojis, id: \.self) { emoji in
                            Button {
                                onPick(emoji)
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 19))
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)
                            .help(emoji)
                        }
                    }
                }
            }
            .padding(10)
        }
        .frame(width: 336, height: 320)
    }
}
