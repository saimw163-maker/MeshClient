package org.meshtastic.meshclient

import java.util.Locale

/**
 * Серии трендов для графиков карточки ноды (0.15.0 §4). Чистая логика —
 * векторы паритета TelemetryTrendsTest.kt ↔ MeshCTests
 * testTelemetryTrendsParityVectors (macOS TelemetryTrends.swift).
 * Источник данных — telemetry_samples (схема v3, ретенция 500 сэмплов
 * на ноду).
 */
object TelemetryTrends {
    /** Точка серии: время (epoch-секунды) + значение. */
    data class Point(val ts: Long, val value: Double)

    /** Серии (старая → новая). */
    data class Series(
        val battery: List<Point>,
        val voltage: List<Point>,
        val temperature: List<Point>,
    )

    /**
     * Серии батарея/напряжение/температура. battery — DeviceMetrics
     * .battery_level (%), voltage — DeviceMetrics.voltage (V), temperature —
     * EnvironmentMetrics.temperature (°C). Сэмплы без поля пропускаются;
     * серия без данных пуста (график скрывается). Спец-значения батареи
     * прошивки (101 = USB, 1001 = неизвестно) не попадают в серию — только
     * реальные проценты 0...100 (конвенция алертов батареи; batteryText
     * для спец-значений показывает «Питание USB»/«Неизвестно»).
     */
    fun series(samples: List<ChatStore.TelemetrySample>): Series {
        fun collect(pick: (ChatStore.TelemetrySample) -> Double?): List<Point> =
            samples.mapNotNull { s ->
                val v = pick(s) ?: return@mapNotNull null
                Point(ts = s.ts.toLong(), value = v)
            }.sortedBy { it.ts }
        return Series(
            battery = collect { s -> s.battery?.takeIf { it <= 100u }?.toDouble() },
            voltage = collect { it.voltage },
            temperature = collect { it.temperature },
        )
    }

    /** Форматирование последних значений (паритет строк на обеих платформах):
     *  батарея «87%», напряжение «4.05 V», температура «23.5 °C» — те же
     *  единицы, что у строк телеметрии (TelemetryInfoRows). */
    fun formatBattery(v: Double): String = "${v.toInt()}%"
    fun formatVoltage(v: Double): String = String.format(Locale.US, "%.2f V", v)
    fun formatTemperature(v: Double): String = String.format(Locale.US, "%.1f °C", v)
}