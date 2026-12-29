import SwiftUI
import MeshClientCore

/// Секция «Активность» карточки ноды (0.15.0 §2): почасовой гистограм
/// за последние 24 ч + таймлайн свежих heard-событий (node_heard_events,
/// схема v5; история накапливается во время работы приложения). Паритет с
/// Android NodeActivitySection (Compose); поведение/тексты 1:1.
struct NodeActivitySection: View {
    let nodeNum: UInt32
    @EnvironmentObject var session: MeshSession

    private static let eventLimit = 100
    private static let recentShown = 5

    var body: some View {
        let events = session.heardEvents(nodeNum: nodeNum, limit: Self.eventLimit)
        let now = Int64(Date().timeIntervalSince1970)
        let buckets = NodeActivity.hourlyBuckets(events: events, now: now)
        let total24 = buckets.reduce(0, +)
        let maxCount = max(1, buckets.max() ?? 1)

        VStack(alignment: .leading, spacing: 5) {
            Text("Активность")
                .font(.callout.weight(.semibold))

            if events.isEmpty {
                Text("Данных об активности пока нет")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("История накапливается во время работы приложения")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // Почасовая гистограмма за 24 ч (старая → новая)
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(buckets.indices, id: \.self) { i in
                        let count = buckets[i]
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(count > 0 ? Color.accentColor : Color.gray.opacity(0.3))
                            .frame(height: count > 0
                                   ? max(3.0, 28.0 * CGFloat(count) / CGFloat(maxCount))
                                   : 1.5)
                    }
                }
                .frame(height: 28, alignment: .bottom)

                Text("За 24 ч: \(total24) \(NodeActivity.eventsPlural(total24))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Свежие события (сначала свежие)
                ForEach(Array(events.prefix(Self.recentShown).enumerated()),
                        id: \.offset) { _, event in
                    let date = Date(timeIntervalSince1970: TimeInterval(event.tsSec))
                    HStack(spacing: 6) {
                        Text(date.formatted(date: .omitted, time: .shortened))
                            .monospacedDigit()
                        Text(date.formatted(.relative(presentation: .named)))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
        }
    }
}