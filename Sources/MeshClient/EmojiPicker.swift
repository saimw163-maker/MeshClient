import SwiftUI

/// Попап-выбор эмодзи: курируемый список по категориям.
/// Выбранный эмодзи вставляется в текст сообщения (обычный UTF-8 —
/// совместим со всеми клиентами Meshtastic).
struct EmojiPickerView: View {
    var onPick: (String) -> Void

    private static let categories: [(String, [String])] = [
        ("Смайлы", [
            "😀", "😃", "😄", "😁", "😆", "😅", "😂", "🤣", "😊", "😇",
            "🙂", "🙃", "😉", "😌", "😍", "🥰", "😘", "😋", "😛", "🤪",
            "🤩", "🥳", "😎", "🤓", "🧐", "😐", "😑", "🙄", "😏", "😣",
            "😥", "😮", "😪", "😫", "😴", "😞", "😔", "😟", "😕", "🙁",
            "😢", "😭", "😤", "😠", "😡", "🤬", "😈", "💀", "👻", "🤖",
        ]),
        ("Жесты", [
            "👍", "👎", "👌", "🤌", "✌️", "🤞", "🤟", "🤘", "🤙", "👈",
            "👉", "👆", "👇", "☝️", "👋", "🤚", "🖐️", "✋", "🖖", "🤝",
            "🙏", "👏", "🙌", "👐", "🤲", "💪", "👀", "🫡", "🤷", "🤦",
        ]),
        ("Сердца", [
            "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍", "🤎", "💔",
            "❣️", "💕", "💞", "💓", "💗", "💖", "💘", "💝", "💌", "💯",
        ]),
        ("Природа и погода", [
            "🌸", "🌹", "🌺", "🌻", "🌼", "🌷", "🌳", "🌲", "🍀", "🍁",
            "🌈", "☀️", "🌙", "⭐", "⚡", "🔥", "💧", "🌊", "✨", "🐺",
            "🦅", "🐻", "🦊", "🐗", "🐿️",
        ]),
        ("Сеть и разное", [
            "📻", "📶", "📡", "🛰️", "🔦", "🗼", "🎉", "🎊", "🎁", "🏆",
            "🎯", "🔔", "🎵", "🎶", "✅", "❌", "⚠️", "🚫", "⏰", "📅",
            "📍", "📌", "🔒", "🔓", "🔑", "💡", "🔋", "🧭", "🗺️", "⛺",
            "🏠", "🚗", "🚲", "🚀", "✈️", "💬", "📝", "📷", "🎧", "📱",
            "💻", "⌚", "🛠️", "📦", "🚩", "🏁", "☕", "🍕", "🍺", "🥂",
        ]),
    ]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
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