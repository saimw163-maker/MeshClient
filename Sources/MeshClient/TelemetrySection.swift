import SwiftUI
import MeshClientCore

/// Форматирование значений телеметрии
enum TelemetryFormat {
    /// Секунды → «3д 4ч 12м» / «4ч 12м» / «12м 5с» / «5с»
    static func uptime(_ seconds: UInt32) -> String {
        let total = Int(seconds)
        let d = total / 86400
        let h = (total % 86400) / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if d > 0 { return L("node_card_uptime_d", d, h, m) }
        if h > 0 { return L("node_card_uptime_h", h, m) }
        if m > 0 { return L("node_card_uptime_m", m, s) }
        return L("node_card_uptime_s", s)
    }

    /// Канал PowerMetrics: «5.12 V · 0.250 A» (nil — ни одного значения)
    static func powerText(_ voltage: Float?, _ current: Float?) -> String? {
        var parts: [String] = []
        if let v = voltage { parts.append(String(format: "%.2f V", v)) }
        if let a = current { parts.append(String(format: "%.3f A", a)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Панель телеметрии ноды: метрики устройства (батарея, напряжение,
/// загрузка канала, эфирное время, аптайм), окружение (EnvironmentMetrics
/// из TELEMETRY_APP), питание (PowerMetrics каналы 1–3) и время
/// последнего пакета. Используется в панели информации о ноде
/// (NodeInfoPanel) и в панели информации о подключённой рации (DeviceView).
/// Каждая строка опциональна — показывается только при наличии данных.
struct TelemetryInfoGrid: View {
    let node: MeshNode

    /// Есть ли у ноды хотя бы одно значение телеметрии
    static func hasData(_ node: MeshNode) -> Bool {
        node.batteryText != nil || node.voltage != nil
            || node.channelUtilization != nil || node.airUtilTx != nil
            || node.uptimeSeconds != nil || node.telemetry != nil
    }

    var body: some View {
        Grid(horizontalSpacing: 14, verticalSpacing: 5) {
            if let battery = node.batteryText {
                infoRow(L("node_card_battery"), battery)
            }
            if let voltage = node.voltage, voltage > 0 {
                infoRow(L("node_card_voltage"), String(format: "%.2f V", voltage))
            }
            if let util = node.channelUtilization, util > 0 {
                // Прошивка шлёт значения в процентах 0–100 (замер на живом
                // узле: chUtil=1.6–7.9) — показываем как есть, без ×100
                // (паритет с официальным клиентом: 6.158 → «6.2%»)
                infoRow(L("node_card_channel_util"), String(format: "%.1f%%", util))
            }
            if let airtime = node.airUtilTx, airtime > 0 {
                infoRow(L("node_card_airtime"), String(format: "%.1f%%", airtime))
            }
            if let uptime = node.uptimeSeconds {
                infoRow(L("node_card_uptime_label"), TelemetryFormat.uptime(uptime))
            }
            if let tel = node.telemetry {
                infoRow(L("node_card_telemetry_label"),
                         tel.updatedAt.formatted(.relative(presentation: .named)))
                if tel.hasEnvironment {
                    if let t = tel.temperature {
                        infoRow(L("node_card_temperature"), String(format: "%.1f °C", t))
                    }
                    if let h = tel.humidity {
                        infoRow(L("node_card_humidity"), String(format: "%.0f%%", h))
                    }
                    if let p = tel.pressure {
                        infoRow(L("node_card_pressure"), L("node_card_pressure_value", p))
                    }
                    if let g = tel.gasResistance {
                        infoRow(L("node_card_gas_resistance"), L("node_card_gas_value", g))
                    }
                    if let v = tel.envVoltage, v > 0 {
                        infoRow(L("node_card_sensor_voltage"), String(format: "%.2f V", v))
                    }
                    if let c = tel.current {
                        infoRow(L("node_card_current"), String(format: "%.3f A", c))
                    }
                    if let i = tel.iaq {
                        infoRow(L("node_card_iaq"), "\(i)")
                    }
                }
                if let t = TelemetryFormat.powerText(tel.ch1Voltage, tel.ch1Current) {
                    infoRow(L("node_card_power_channel", 1), t)
                }
                if let t = TelemetryFormat.powerText(tel.ch2Voltage, tel.ch2Current) {
                    infoRow(L("node_card_power_channel", 2), t)
                }
                if let t = TelemetryFormat.powerText(tel.ch3Voltage, tel.ch3Current) {
                    infoRow(L("node_card_power_channel", 3), t)
                }
            }
        }
        .font(.callout)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
