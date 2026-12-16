package org.meshtastic.meshclient.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * Пикер эмодзи (порт EmojiPicker.swift): те же 5 категорий, ~170 эмодзи.
 * Выбранный эмодзи передаётся в onPick: в черновик сообщения или —
 * в режиме реакции — как tapback-реакция (заголовок задаёт вызывающий).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun EmojiPickerSheet(
    onPick: (String) -> Unit,
    onDismiss: () -> Unit,
    title: String = "Эмодзи",
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheetState) {
        Column(
            Modifier
                .fillMaxWidth()
                .heightIn(max = 420.dp)
                .padding(horizontal = 12.dp),
        ) {
            Text(
                title,
                style = MaterialTheme.typography.titleMedium,
                modifier = Modifier.padding(bottom = 8.dp),
            )
            LazyVerticalGrid(
                columns = GridCells.Adaptive(38.dp),
                horizontalArrangement = Arrangement.spacedBy(2.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                items(EmojiPickerData.flatItems) { item ->
                    when (item) {
                        is EmojiItem.Header -> Text(
                            item.title,
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.secondary,
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(top = 8.dp, bottom = 2.dp),
                        )
                        is EmojiItem.Emoji -> Text(
                            item.emoji,
                            fontSize = 22.sp,
                            textAlign = TextAlign.Center,
                            modifier = Modifier
                                .clickable { onPick(item.emoji) }
                                .padding(4.dp),
                        )
                    }
                }
            }
        }
    }
}

// ---- Данные (порт категорий EmojiPicker.swift) ----

private sealed class EmojiItem {
    data class Header(val title: String) : EmojiItem()
    data class Emoji(val emoji: String) : EmojiItem()
}

private object EmojiPickerData {
    val categories: List<Pair<String, List<String>>> = listOf(
        "Смайлы" to listOf(
            "😀", "😃", "😄", "😁", "😆", "😅", "😂", "🤣", "😊", "😇",
            "🙂", "🙃", "😉", "😌", "😍", "🥰", "😘", "😋", "😛", "🤪",
            "🤩", "🥳", "😎", "🤓", "🧐", "😐", "😑", "🙄", "😏", "😣",
            "😥", "😮", "😪", "😫", "😴", "😞", "😔", "😟", "😕", "🙁",
            "😢", "😭", "😤", "😠", "😡", "🤬", "😈", "💀", "👻", "🤖",
        ),
        "Жесты" to listOf(
            "👍", "👎", "👌", "🤌", "✌️", "🤞", "🤟", "🤘", "🤙", "👈",
            "👉", "👆", "👇", "☝️", "👋", "🤚", "🖐️", "✋", "🖖", "🤝",
            "🙏", "👏", "🙌", "👐", "🤲", "💪", "👀", "🫡", "🤷", "🤦",
        ),
        "Сердца" to listOf(
            "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍", "🤎", "💔",
            "❣️", "💕", "💞", "💓", "💗", "💖", "💘", "💝", "💌", "💯",
        ),
        "Природа и погода" to listOf(
            "🌸", "🌹", "🌺", "🌻", "🌼", "🌷", "🌳", "🌲", "🍀", "🍁",
            "🌈", "☀️", "🌙", "⭐", "⚡", "🔥", "💧", "🌊", "✨", "🐺",
            "🦅", "🐻", "🦊", "🐗", "🐿️",
        ),
        "Сеть и разное" to listOf(
            "📻", "📶", "📡", "🛰️", "🔦", "🗼", "🎉", "🎊", "🎁", "🏆",
            "🎯", "🔔", "🎵", "🎶", "✅", "❌", "⚠️", "🚫", "⏰", "📅",
            "📍", "📌", "🔒", "🔓", "🔑", "💡", "🔋", "🧭", "🗺️", "⛺",
            "🏠", "🚗", "🚲", "🚀", "✈️", "💬", "📝", "📷", "🎧", "📱",
            "💻", "⌚", "🛠️", "📦", "🚩", "🏁", "☕", "🍕", "🍺", "🥂",
        ),
    )

    /** Плоский список: заголовки категорий чередуются с эмодзи */
    val flatItems: List<EmojiItem> = buildList {
        for ((title, emojis) in categories) {
            add(EmojiItem.Header(title))
            emojis.forEach { add(EmojiItem.Emoji(it)) }
        }
    }
}
