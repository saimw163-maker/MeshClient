package org.meshtastic.meshclient.ui

// Порт NodeActivitySection.swift (macOS): секция «Активность» карточки
// ноды (0.15.0 §2) — почасовая гистограмма за последние 24 ч + таймлайн
// свежих heard-событий (node_heard_events, схема v5; история накапливается
// во время работы приложения). Поведение/тексты 1:1 с macOS.

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.MeshSession
import org.meshtastic.meshclient.NodeActivity
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private const val EVENT_LIMIT = 100
private const val RECENT_SHOWN = 5

/** «HH:mm · 5 мин назад» — та же структура, что macOS (время · относительное) */
private fun formatEventTime(date: Date): String {
    val diffMs = Date().time - date.time
    val abs = SimpleDateFormat("HH:mm", Locale.getDefault()).format(date)
    val rel = when {
        diffMs < 60_000 -> "только что"
        diffMs < 3_600_000 -> "${diffMs / 60_000} мин назад"
        diffMs < 86_400_000 -> "${diffMs / 3_600_000} ч назад"
        else -> "${diffMs / 86_400_000} дн назад"
    }
    return "$abs · $rel"
}

@Composable
fun NodeActivitySection(session: MeshSession?, nodeNum: UInt) {
    val events = session?.heardEvents(nodeNum, EVENT_LIMIT) ?: emptyList()
    val now = System.currentTimeMillis() / 1000
    val buckets = NodeActivity.hourlyBuckets(events, now)
    val total24 = buckets.sum()
    val maxCount = maxOf(1, buckets.maxOrNull() ?: 1)

    Column(Modifier.fillMaxWidth().padding(vertical = 4.dp)) {
        Text(
            "Активность",
            fontSize = 13.sp,
            fontWeight = FontWeight.SemiBold,
        )
        if (events.isEmpty()) {
            Text(
                "Данных об активности пока нет",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
            Text(
                "История накапливается во время работы приложения",
                fontSize = 11.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
        } else {
            // Почасовая гистограмма за 24 ч (старая → новая)
            Row(
                Modifier
                    .fillMaxWidth()
                    .height(28.dp)
                    .padding(vertical = 2.dp),
                horizontalArrangement = Arrangement.spacedBy(2.dp),
                verticalAlignment = Alignment.Bottom,
            ) {
                buckets.forEach { count ->
                    Box(
                        Modifier
                            .weight(1f)
                            .fillMaxHeight(
                                if (count > 0) maxOf(count.toFloat() / maxCount, 0.1f) else 0.05f,
                            )
                            .background(
                                if (count > 0) MaterialTheme.colorScheme.primary
                                else Color.Gray.copy(alpha = 0.3f),
                            ),
                    )
                }
            }
            Text(
                "За 24 ч: $total24 ${NodeActivity.eventsPlural(total24)}",
                fontSize = 11.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
            // Свежие события (сначала свежие)
            events.take(RECENT_SHOWN).forEach { event ->
                Text(
                    formatEventTime(Date(event.tsSec * 1000)),
                    fontSize = 11.sp,
                )
            }
        }
    }
}