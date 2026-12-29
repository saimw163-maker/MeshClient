import SwiftUI
import Charts
import MeshClientCore

/// Секция «Тренды» карточки ноды (0.15.0 §4): спарклайны батареи/напряжения/
/// температуры за период ретенции (telemetry_samples, read-API
/// telemetrySamples). Паритет с Android TelemetryTrendsSection (Compose +
/// Canvas): данные/строки 1:1 (TelemetryTrends — общие векторы паритета);
/// серии без данных скрыты, секция без данных — полностью.
struct TelemetryTrendsSection: View {
    let nodeNum: UInt32
    @EnvironmentObject var session: MeshSession

    var body: some View {
        let samples = session.telemetrySamples(nodeNum: nodeNum)
        let series = TelemetryTrends.series(samples: samples)
        if !series.battery.isEmpty || !series.voltage.isEmpty || !series.temperature.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("node_card_trends"))
                    .font(.callout.weight(.semibold))

                if let last = series.battery.last {
                    trendRow(L("node_card_battery"), TelemetryTrends.formatBattery(last.value), color: .green) {
                        sparkline(series.battery, color: .green)
                    }
                }
                if let last = series.voltage.last {
                    trendRow(L("node_card_voltage"), TelemetryTrends.formatVoltage(last.value), color: .blue) {
                        sparkline(series.voltage, color: .blue)
                    }
                }
                if let last = series.temperature.last {
                    trendRow(L("node_card_temperature"), TelemetryTrends.formatTemperature(last.value), color: .orange) {
                        sparkline(series.temperature, color: .orange)
                    }
                }

                // Период наблюдений + число сэмплов (все серии ретенции);
                // формат даты — как у строки «В сети» (.abbreviated + .shortened)
                if let firstTs = samples.map({ $0.ts }).min(),
                   let lastTs = samples.map({ $0.ts }).max() {
                    Text(L("node_card_trends_period",
                            samples.count,
                            Date(timeIntervalSince1970: TimeInterval(firstTs))
                                .formatted(date: .abbreviated, time: .shortened),
                            Date(timeIntervalSince1970: TimeInterval(lastTs))
                                .formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func trendRow(_ title: String, _ latest: String, color: Color,
                          @ViewBuilder chart: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(latest)
                    .font(.caption.monospacedDigit())
            }
            chart()
        }
    }

    /// Спарклайн: линия (≥2 точек) или точка (1 точка); оси скрыты —
    /// компактный тренд, последнее значение вынесено в заголовок строки
    private func sparkline(_ points: [TelemetryTrends.TrendPoint], color: Color) -> some View {
        Chart(points, id: \.ts) { p in
            if points.count < 2 {
                PointMark(x: .value("t", Date(timeIntervalSince1970: TimeInterval(p.ts))),
                          y: .value("v", p.value))
                    .foregroundStyle(color)
            } else {
                LineMark(x: .value("t", Date(timeIntervalSince1970: TimeInterval(p.ts))),
                         y: .value("v", p.value))
                    .foregroundStyle(color)
                    .interpolationMethod(.catmullRom)
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .frame(height: 44)
    }
}
