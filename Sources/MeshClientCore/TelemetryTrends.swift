import Foundation

/// Серии трендов для графиков карточки ноды (0.15.0 §4). Чистая логика —
/// векторы паритета MeshCTests testTelemetryTrendsParityVectors ↔
/// TelemetryTrendsTest.kt (Android). Источник данных — telemetry_samples
/// (схема v3, ретенция 500 сэмплов на ноду).
public enum TelemetryTrends {
    /// Точка серии: время (epoch-секунды) + значение. Hashable — id для Chart.
    public struct TrendPoint: Hashable {
        public let ts: Int64
        public let value: Double
        public init(ts: Int64, value: Double) {
            self.ts = ts
            self.value = value
        }
    }

    /// Серии батарея/напряжение/температура (старая → новая).
    /// battery — DeviceMetrics.battery_level (%), voltage — DeviceMetrics.voltage (V),
    /// temperature — EnvironmentMetrics.temperature (°C). Сэмплы без поля
    /// пропускаются; серия без данных пуста (график скрывается).
    public static func series(samples: [ChatStore.TelemetrySample])
        -> (battery: [TrendPoint], voltage: [TrendPoint], temperature: [TrendPoint]) {
        func collect(_ pick: (ChatStore.TelemetrySample) -> Double?) -> [TrendPoint] {
            samples.compactMap { s -> TrendPoint? in
                guard let v = pick(s) else { return nil }
                return TrendPoint(ts: Int64(s.ts), value: v)
            }
            .sorted { $0.ts < $1.ts }
        }
        return (
            battery: collect { $0.battery.map { Double($0) } },
            voltage: collect { $0.voltage },
            temperature: collect { $0.temperature }
        )
    }

    /// Форматирование последних значений (паритет строк на обеих платформах):
    /// батарея «87%», напряжение «4.05 V», температура «23.5 °C» — те же
    /// единицы, что у строк телеметрии (TelemetryInfoGrid / TelemetryInfoRows).
    public static func formatBattery(_ v: Double) -> String { "\(Int(v))%" }
    public static func formatVoltage(_ v: Double) -> String { String(format: "%.2f V", v) }
    public static func formatTemperature(_ v: Double) -> String { String(format: "%.1f °C", v) }
}