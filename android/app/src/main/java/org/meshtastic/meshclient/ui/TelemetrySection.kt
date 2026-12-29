package org.meshtastic.meshclient.ui

import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.MeshNode
import org.meshtastic.meshclient.R
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Порт TelemetrySection.swift (macOS): строки телеметрии для панелей
// информации о ноде (NodeInfoPanel) и об устройстве (DeviceInfoSection).

/** Секунды → «3д 4ч 12м» / «4ч 12м» / «12м 5с» / «5с» */
internal fun formatUptime(seconds: UInt, context: Context): String {
    val total = seconds.toLong()
    val d = total / 86400
    val h = (total % 86400) / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return when {
        d > 0 -> context.getString(R.string.common_uptime_dhm, d, h, m)
        h > 0 -> context.getString(R.string.common_uptime_hm, h, m)
        m > 0 -> context.getString(R.string.common_uptime_ms, m, s)
        else -> context.getString(R.string.common_uptime_s, s)
    }
}

/** «5 мин назад · 15.12, 18:20» — тот же формат, что «В сети» в NodeInfoPanel */
private fun formatTelemetryTime(date: Date, context: Context): String {
    val diffMs = Date().time - date.time
    val abs = SimpleDateFormat("dd.MM, HH:mm", Locale.getDefault()).format(date)
    val rel = when {
        diffMs < 60_000 -> context.getString(R.string.common_just_now)
        diffMs < 3_600_000 -> context.getString(R.string.common_minutes_ago, diffMs / 60_000)
        diffMs < 86_400_000 -> context.getString(R.string.common_hours_ago, diffMs / 3_600_000)
        else -> context.getString(R.string.common_days_ago, diffMs / 86_400_000)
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
    val context = LocalContext.current
    node.batteryText?.let { TelemetryLine(stringResource(R.string.telemetry_battery), it, labelFontSize) }
    node.voltage?.let {
        if (it > 0f) TelemetryLine(stringResource(R.string.telemetry_voltage), String.format(Locale.US, "%.2f V", it), labelFontSize)
    }
    node.channelUtilization?.let {
        // Прошивка шлёт значения в процентах 0–100 (замер на живом узле:
        // chUtil=1.6–7.9) — показываем как есть, без ×100 (паритет с
        // официальным клиентом: 6.158 → «6.2%»)
        if (it > 0f) TelemetryLine(stringResource(R.string.telemetry_channel_utilization),
            String.format(Locale.US, "%.1f%%", it), labelFontSize)
    }
    node.airUtilTx?.let {
        if (it > 0f) TelemetryLine(stringResource(R.string.telemetry_air_time),
            String.format(Locale.US, "%.1f%%", it), labelFontSize)
    }
    node.uptimeSeconds?.let { TelemetryLine(stringResource(R.string.telemetry_uptime), formatUptime(it, context), labelFontSize) }
    node.telemetry?.let { tel ->
        TelemetryLine(stringResource(R.string.telemetry_updated), formatTelemetryTime(tel.updatedAt, context), labelFontSize)
        if (tel.hasEnvironment) {
            tel.temperature?.let {
                TelemetryLine(stringResource(R.string.telemetry_temperature), String.format(Locale.US, "%.1f °C", it), labelFontSize)
            }
            tel.humidity?.let { TelemetryLine(stringResource(R.string.telemetry_humidity), "${it.toInt()}%", labelFontSize) }
            tel.pressure?.let { TelemetryLine(stringResource(R.string.telemetry_pressure), context.getString(R.string.telemetry_pressure_value, it.toInt()), labelFontSize) }
            tel.gasResistance?.let {
                TelemetryLine(stringResource(R.string.telemetry_gas), context.getString(R.string.telemetry_gas_value, it), labelFontSize)
            }
            tel.envVoltage?.let {
                if (it > 0f) {
                    TelemetryLine(stringResource(R.string.telemetry_sensor_voltage), String.format(Locale.US, "%.2f V", it), labelFontSize)
                }
            }
            tel.current?.let {
                TelemetryLine(stringResource(R.string.telemetry_current), String.format(Locale.US, "%.3f A", it), labelFontSize)
            }
            tel.iaq?.let { TelemetryLine(stringResource(R.string.telemetry_iaq), it.toString(), labelFontSize) }
        }
        powerText(tel.ch1Voltage, tel.ch1Current)?.let { TelemetryLine(stringResource(R.string.telemetry_power_channel, 1), it, labelFontSize) }
        powerText(tel.ch2Voltage, tel.ch2Current)?.let { TelemetryLine(stringResource(R.string.telemetry_power_channel, 2), it, labelFontSize) }
        powerText(tel.ch3Voltage, tel.ch3Current)?.let { TelemetryLine(stringResource(R.string.telemetry_power_channel, 3), it, labelFontSize) }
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
