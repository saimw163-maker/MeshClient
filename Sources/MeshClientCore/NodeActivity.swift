import Foundation

/// Агрегация heard-событий для UI «активность нод» (0.15.0 §2).
/// Чистая логика — векторы паритета MeshCTests testNodeActivity* ↔
/// NodeActivityTest.kt (Android). Источник данных — node_heard_events
/// (схема v5: ≤1 события на ноду за 10 мин, ретенция 30 дней).
public enum NodeActivity {
    /// Почасовые корзины за последние N часов (старая → новая).
    /// buckets[0] — самый старый час окна (now-N*3600 .. now-N*3600+3599),
    /// buckets[N-1] — текущий час. События старше окна не учитываются;
    /// граница окна включительна (ts == windowStart → корзина 0).
    public static func hourlyBuckets(events: [ChatStore.HeardEvent], now: Int64,
                                     hours: Int = 24) -> [Int] {
        var buckets = [Int](repeating: 0, count: max(0, hours))
        guard hours > 0 else { return buckets }
        let windowStart = now - Int64(hours) * 3600
        for e in events where e.tsSec >= windowStart {
            let idx = Int((e.tsSec - windowStart) / 3600)
            if idx >= 0, idx < buckets.count { buckets[idx] += 1 }
        }
        return buckets
    }

    /// Русская плюрализация для счётчика событий: «1 событие» / «2 события» /
    /// «5 событий» (правила: 1/21/31 — событие; 2-4 исключающие 12-14 —
    /// события; остальное — событий). Паритет с Android NodeActivity.eventsPlural.
    public static func eventsPlural(_ n: Int) -> String {
        let mod10 = ((n % 10) + 10) % 10
        let mod100 = ((n % 100) + 100) % 100
        if mod10 == 1, mod100 != 11 { return "событие" }
        if (2...4).contains(mod10), !(12...14).contains(mod100) { return "события" }
        return "событий"
    }
}