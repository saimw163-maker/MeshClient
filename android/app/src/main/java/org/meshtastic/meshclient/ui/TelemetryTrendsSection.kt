package org.meshtastic.meshclient.ui

// Порт TelemetryTrendsSection.swift (macOS): секция «Тренды» карточки ноды
// (0.15.0 §4) — спарклайны батареи/напряжения/температуры за период
// ретенции (telemetry_samples). Данные/строки 1:1 с macOS
// (TelemetryTrends — общие векторы паритета); серии без данных скрыты,
// секция без данных — полностью. Спарклайн — Canvas (без новых зависимостей).

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.MeshSession
import org.meshtastic.meshclient.TelemetryTrends
import org.meshtastic.meshclient.R
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val TREND_BATTERY_COLOR = Color(0xFF4CAF50)
private val TREND_VOLTAGE_COLOR = Color(0xFF2196F3)
private val TREND_TEMPERATURE_COLOR = Color(0xFFFF9800)

@Composable
fun TelemetryTrendsSection(session: MeshSession?, nodeNum: UInt) {
    val context = LocalContext.current
    val samples = session?.telemetrySamples(nodeNum) ?: emptyList()
    val series = TelemetryTrends.series(samples)
    if (series.battery.isEmpty() && series.voltage.isEmpty() && series.temperature.isEmpty()) {
        return
    }
    val secondary = MaterialTheme.colorScheme.secondary
    Column(Modifier.fillMaxWidth().padding(vertical = 4.dp)) {
        Text(
            stringResource(R.string.telemetry_trends),
            fontSize = 13.sp,
            fontWeight = FontWeight.SemiBold,
        )
        series.battery.lastOrNull()?.let { last ->
            TrendRow(stringResource(R.string.telemetry_battery), TelemetryTrends.formatBattery(last.value), TREND_BATTERY_COLOR) {
                Sparkline(series.battery, TREND_BATTERY_COLOR)
            }
        }
        series.voltage.lastOrNull()?.let { last ->
            TrendRow(stringResource(R.string.telemetry_voltage), TelemetryTrends.formatVoltage(last.value), TREND_VOLTAGE_COLOR) {
                Sparkline(series.voltage, TREND_VOLTAGE_COLOR)
            }
        }
        series.temperature.lastOrNull()?.let { last ->
            TrendRow(stringResource(R.string.telemetry_temperature), TelemetryTrends.formatTemperature(last.value), TREND_TEMPERATURE_COLOR) {
                Sparkline(series.temperature, TREND_TEMPERATURE_COLOR)
            }
        }
        // Период наблюдений + число сэмплов (все серии ретенции)
        val firstTs = samples.minOfOrNull { it.ts.toLong() }
        val lastTs = samples.maxOfOrNull { it.ts.toLong() }
        if (firstTs != null && lastTs != null) {
            val countText = context.resources.getQuantityString(
                R.plurals.telemetry_observations, samples.size, samples.size,
            )
            Text(
                "$countText · "
                    + formatTrendDate(firstTs) + " — " + formatTrendDate(lastTs),
                fontSize = 10.sp,
                color = secondary,
            )
        }
    }
}

@Composable
private fun TrendRow(
    title: String,
    latest: String,
    color: Color,
    chart: @Composable () -> Unit,
) {
    Column(Modifier.fillMaxWidth().padding(vertical = 2.dp)) {
        Row(Modifier.fillMaxWidth()) {
            Text(
                title,
                fontSize = 11.sp,
                color = MaterialTheme.colorScheme.secondary,
                modifier = Modifier.weight(1f),
            )
            Text(
                latest,
                fontSize = 11.sp,
                fontWeight = FontWeight.Medium,
            )
        }
        chart()
    }
}

/** Спарклайн: линия (≥2 точек) или точка (1 точка); оси скрыты —
 *  компактный тренд, последнее значение вынесено в заголовок строки
 *  (паритет с macOS sparkline: Swift Charts) */
@Composable
private fun Sparkline(points: List<TelemetryTrends.Point>, color: Color) {
    Canvas(Modifier.fillMaxWidth().height(44.dp)) {
        if (points.isEmpty()) return@Canvas
        val w = size.width
        val h = size.height
        val pad = 3.dp.toPx()
        val minX = points.first().ts.toFloat()
        val maxX = points.last().ts.toFloat()
        val spanX = if (maxX > minX) maxX - minX else 1f
        var minY = points[0].value.toFloat()
        var maxY = points[0].value.toFloat()
        points.forEach {
            val f = it.value.toFloat()
            if (f < minY) minY = f
            if (f > maxY) maxY = f
        }
        val spanY = if (maxY > minY) maxY - minY else 0f
        fun xy(p: TelemetryTrends.Point): Offset {
            val x = pad + (p.ts.toFloat() - minX) / spanX * (w - 2 * pad)
            // Плоская серия (spanY == 0) — точка по центру, а не у края
            val y = if (spanY > 0f) {
                h - pad - (p.value.toFloat() - minY) / spanY * (h - 2 * pad)
            } else {
                h / 2f
            }
            return Offset(x, y)
        }
        if (points.size < 2) {
            drawCircle(color = color, radius = 2.5.dp.toPx(), center = xy(points[0]))
        } else {
            val path = Path()
            val start = xy(points[0])
            path.moveTo(start.x, start.y)
            points.drop(1).forEach { p ->
                val pt = xy(p)
                path.lineTo(pt.x, pt.y)
            }
            drawPath(path, color, style = Stroke(width = 1.5.dp.toPx()))
        }
    }
}

/** «15.12, 18:20» — тот же формат времени, что formatLastHeard/формат
 *  «В сети» в карточке ноды */
private fun formatTrendDate(epochSec: Long): String =
    SimpleDateFormat("dd.MM, HH:mm", Locale.getDefault()).format(Date(epochSec * 1000))
