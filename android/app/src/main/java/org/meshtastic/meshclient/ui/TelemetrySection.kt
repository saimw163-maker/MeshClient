package org.meshtastic.meshclient.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.MeshNode
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Порт TelemetrySection.swift (macOS): строки телеметрии для панелей
// информации о ноде (NodeInfoPanel) и об устройстве (DeviceInfoSection).

/** Секунды → «3д 4ч 12м» / «4ч 12м» / «12м 5с» / «5с» */
internal fun formatUptime(seconds: UInt): String {
    val total = seconds.toLong()
    val d = total / 86400
    val h = (total % 86400) / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return when {
        d > 0 -> "${d}д ${h}ч ${m}м"
        h > 0 -> "${h}ч ${m}м"
        m > 0 -> "${m}м ${s}с"
        else -> "${s}с"
    }
}

/** «5 мин назад · 15.12, 18:20» — тот же формат, что «В сети» в NodeInfoPanel */
private fun formatTelemetryTime(date: Date): String {
    val diffMs = Date().time - date.time
    val abs = SimpleDateFormat("dd.MM, HH:mm", Locale.getDefault()).format(date)
    val rel = when {
        diffMs < 60_000 -> "только что"
        diffMs < 3_600_000 -> "${diffMs / 60_000} мин назад"
        diffMs < 86_400_000 -> "${diffMs / 3_600_000} ч назад"
        else -> "${diffMs / 86_400_000} дн назад"
    }
    return "$rel · $abs"
}

/** Канал PowerMetrics: «5.12 V · 0.250 A» (null — ни одного значения) */
internal fun powerText(voltage: Float?, current: Float?): String? {
    val parts = mutableListOf<String>()
    voltage?.let { parts.add(String.format(Locale.US, "%.2f V", it)) }
    current?.let { parts.add(String.format(Locale.US, "%.3f A", it)) }
    return parts.joinToString(" · ").ifEmpty { null }
}

/** Есть ли у ноды хотя бы одно значение телеметрии */
fun hasTelemetryData(node: MeshNode): Boolean {
    return node.batteryText != null || node.voltage != null ||
        node.channelUtilization != null || node.airUtilTx != null ||
        node.uptimeSeconds != null || node.telemetry != null
}

/** Строки телеметрии: метрики устройства (батарея, напряжение, загрузка
    канала, эфирное время, аптайм), окружение (EnvironmentMetrics из
    TELEMETRY_APP), питание (PowerMetrics каналы 1–3) и время последнего
    пакета. Каждая строка опциональна — показывается только при наличии
    данных (порт TelemetryInfoGrid.swift). */
@Composable
fun TelemetryInfoRows(node: MeshNode, labelFontSize: TextUnit = 12.sp) {
    node.batteryText?.let { TelemetryLine("Батарея", it, labelFontSize) }
    node.voltage?.let {
        if (it > 0f) TelemetryLine("Напряжение", String.format(Locale.US, "%.2f V", it), labelFontSize)
    }
    node.channelUtilization?.let {
        // Прошивка шлёт значения в процентах 0–100 (замер на живом узле:
        // chUtil=1.6–7.9) — показываем как есть, без ×100 (паритет с
        // официальным клиентом: 6.158 → «6.2%»)
        if (it > 0f) TelemetryLine("Загрузка канала",
            String.format(Locale.US, "%.1f%%", it), labelFontSize)
    }
    node.airUtilTx?.let {
        if (it > 0f) TelemetryLine("Эфирное время (Tx)",
            String.format(Locale.US, "%.1f%%", it), labelFontSize)
    }
    node.uptimeSeconds?.let { TelemetryLine("Аптайм", formatUptime(it), labelFontSize) }
    node.telemetry?.let { tel ->
        TelemetryLine("Телеметрия", formatTelemetryTime(tel.updatedAt), labelFontSize)
        if (tel.hasEnvironment) {
            tel.temperature?.let {
                TelemetryLine("Температура", String.format(Locale.US, "%.1f °C", it), labelFontSize)
            }
            tel.humidity?.let { TelemetryLine("Влажность", "${it.toInt()}%", labelFontSize) }
            tel.pressure?.let { TelemetryLine("Давление", "${it.toInt()} гПа", labelFontSize) }
            tel.gasResistance?.let {
                TelemetryLine("Газ (сопротивление)", String.format(Locale.US, "%.1f МОм", it), labelFontSize)
            }
            tel.envVoltage?.let {
                if (it > 0f) {
                    TelemetryLine("Напряжение датчика", String.format(Locale.US, "%.2f V", it), labelFontSize)
                }
            }
            tel.current?.let {
                TelemetryLine("Ток", String.format(Locale.US, "%.3f A", it), labelFontSize)
            }
            tel.iaq?.let { TelemetryLine("Качество воздуха (IAQ)", it.toString(), labelFontSize) }
        }
        powerText(tel.ch1Voltage, tel.ch1Current)?.let { TelemetryLine("Питание, канал 1", it, labelFontSize) }
        powerText(tel.ch2Voltage, tel.ch2Current)?.let { TelemetryLine("Питание, канал 2", it, labelFontSize) }
        powerText(tel.ch3Voltage, tel.ch3Current)?.let { TelemetryLine("Питание, канал 3", it, labelFontSize) }
    }
}

@Composable
private fun TelemetryLine(label: String, value: String, labelFontSize: TextUnit) {
    Row(
        Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(label, fontSize = labelFontSize, color = MaterialTheme.colorScheme.secondary)
        Text(value, fontSize = labelFontSize, fontWeight = FontWeight.Medium)
    }
}
