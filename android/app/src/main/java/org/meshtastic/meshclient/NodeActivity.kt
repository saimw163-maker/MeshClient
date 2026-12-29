package org.meshtastic.meshclient

/**
 * Агрегация heard-событий для UI «активность нод» (0.15.0 §2).
 * Чистая логика — векторы паритета NodeActivityTest.kt ↔ MeshCTests
 * testNodeActivity* (macOS NodeActivity.swift). Источник данных —
 * node_heard_events (схема v5: ≤1 события на ноду за 10 мин, ретенция
 * 30 дней).
 */
object NodeActivity {
    /**
     * Почасовые корзины за последние N часов (старая → новая).
     * buckets[0] — самый старый час окна (now-N*3600 .. now-N*3600+3599),
     * buckets[N-1] — текущий час. События старше окна не учитываются;
     * граница окна включительна (ts == windowStart → корзина 0).
     */
    fun hourlyBuckets(
        events: List<ChatStore.HeardEvent>,
        now: Long,
        hours: Int = 24,
    ): IntArray {
        val buckets = IntArray(maxOf(0, hours))
        if (hours <= 0) return buckets
        val windowStart = now - hours.toLong() * 3600
        for (e in events) {
            if (e.tsSec < windowStart) continue
            val idx = ((e.tsSec - windowStart) / 3600).toInt()
            if (idx in buckets.indices) buckets[idx]++
        }
        return buckets
    }

    /**
     * Русская плюрализация для счётчика событий: «1 событие» / «2 события» /
     * «5 событий» (правила: 1/21/31 — событие; 2-4 исключающие 12-14 —
     * события; остальное — событий). Паритет с macOS
     * NodeActivity.eventsPlural.
     */
    fun eventsPlural(n: Int): String {
        val mod10 = ((n % 10) + 10) % 10
        val mod100 = ((n % 100) + 100) % 100
        if (mod10 == 1 && mod100 != 11) return "событие"
        if (mod10 in 2..4 && mod100 !in 12..14) return "события"
        return "событий"
    }
}