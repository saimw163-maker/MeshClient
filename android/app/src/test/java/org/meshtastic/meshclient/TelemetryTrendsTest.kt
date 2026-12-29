package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Векторы паритета TelemetryTrends (0.15.0 §4) — 1:1 с macOS MeshCTests
 * testTelemetryTrendsParityVectors (TelemetryTrends.swift): серии
 * батарея/напряжение/температура + форматирование последних значений.
 */
class TelemetryTrendsTest {

    private fun s(
        ts: UInt,
        battery: UInt? = null,
        voltage: Double? = null,
        temperature: Double? = null,
    ) = ChatStore.TelemetrySample(nodeNum = 7u, ts = ts, kind = 1).apply {
        this.battery = battery
        this.voltage = voltage
        this.temperature = temperature
    }

    @Test
    fun testSeriesParity() {
        // Пусто — пустые серии (секция скрывается)
        val empty = TelemetryTrends.series(emptyList())
        assertTrue(empty.battery.isEmpty() && empty.voltage.isEmpty() && empty.temperature.isEmpty())
        // Вход свежие-первыми → серии старая→новая; поля без данных пропущены;
        // спец-значения батареи (101 = USB, 1001 = неизвестно) исключены —
        // только реальные проценты 0...100 (граница 100 включительно)
        val series = TelemetryTrends.series(
            listOf(
                s(500u, battery = 101u),
                s(400u, battery = 100u),
                s(300u, battery = 80u, temperature = 21.0),
                s(200u, battery = 85u, voltage = 4.1),
                s(100u, voltage = 4.2, temperature = 20.5),
                s(50u, battery = 1001u),
            ),
        )
        assertEquals(listOf(200L, 300L, 400L), series.battery.map { it.ts })
        assertEquals(listOf(85.0, 80.0, 100.0), series.battery.map { it.value })
        assertEquals(3, series.battery.size)
        assertEquals(listOf(100L, 200L), series.voltage.map { it.ts })
        assertEquals(listOf(20.5, 21.0), series.temperature.map { it.value })
    }

    @Test
    fun testFormats() {
        // Форматирование (паритет строк на обеих платформах)
        assertEquals("87%", TelemetryTrends.formatBattery(87.0))
        assertEquals("4.05 V", TelemetryTrends.formatVoltage(4.05))
        assertEquals("23.5 °C", TelemetryTrends.formatTemperature(23.46))
    }
}