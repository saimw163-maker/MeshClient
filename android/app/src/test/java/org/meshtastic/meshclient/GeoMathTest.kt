package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Чистая гео-логика (порт GeoMath-тестов MeshCTests): расстояния,
    пеленги, роза ветров, текст расстояния. */
class GeoMathTest {

    @Test
    fun testDistanceKm() {
        // 1° широты ≈ 111.2 км (меридиан ≈ 40026 км / 360)
        val dLat = GeoMath.distanceKm(0.0, 0.0, 1.0, 0.0)
        assertTrue("1° широты ≈ 111 км (получено $dLat)", kotlin.math.abs(dLat - 111.19) < 0.5)
        // Москва → Санкт-Петербург: большая дуга ≈ 630–640 км
        val d = GeoMath.distanceKm(55.75, 37.62, 59.94, 30.31)
        assertTrue("Москва–СПб ≈ 630 км (получено $d)", d in 600.0..660.0)
        // Расстояние симметрично
        val dRev = GeoMath.distanceKm(59.94, 30.31, 55.75, 37.62)
        assertEquals(d, dRev, 1e-6)
        // Нулевое расстояние
        assertEquals(0.0, GeoMath.distanceKm(55.75, 37.62, 55.75, 37.62), 1e-9)
    }

    @Test
    fun testBearingDeg() {
        // Север = 0°, восток = 90°, юг = 180°
        assertEquals(0.0, GeoMath.bearingDeg(0.0, 0.0, 1.0, 0.0), 0.01)
        assertEquals(90.0, GeoMath.bearingDeg(0.0, 0.0, 0.0, 1.0), 0.01)
        assertEquals(180.0, GeoMath.bearingDeg(1.0, 0.0, 0.0, 0.0), 0.01)
    }

    @Test
    fun testCompassRussian() {
        assertEquals("С", GeoMath.compassRussian(0.0))
        assertEquals("СВ", GeoMath.compassRussian(45.0))
        assertEquals("В", GeoMath.compassRussian(90.0))
        assertEquals("ЮВ", GeoMath.compassRussian(135.0))
        assertEquals("Ю", GeoMath.compassRussian(180.0))
        assertEquals("ЮЗ", GeoMath.compassRussian(225.0))
        assertEquals("З", GeoMath.compassRussian(270.0))
        assertEquals("СЗ", GeoMath.compassRussian(315.0))
        assertEquals("С", GeoMath.compassRussian(350.0))
    }

    @Test
    fun testDistanceText() {
        assertEquals("850 m", GeoMath.distanceText(0.85))
        assertEquals("12.4 km", GeoMath.distanceText(12.44))
        // ≥1 км — всегда один знак после запятой (паритет со Swift)
        assertEquals("1.0 km", GeoMath.distanceText(1.0))
    }

    @Test
    fun testEstimatedDistanceKmFromRssi() {
        // Грубая оценка дальности по RSSI (log-distance модель; порт
        // testRxLevelDistanceEstimate MeshCTests). Параметры по умолчанию:
        // Ptx=+17 дБм, n=3.0, f=869.5 МГц → FSPL(1 км) ≈ 91.2 дБ
        val d1km = GeoMath.estimatedDistanceKmFromRssi(-74.0)
        assertTrue("-74 дБм ≈ 1 км (получено $d1km)", kotlin.math.abs(d1km - 1.0) < 0.05)
        val dWeak = GeoMath.estimatedDistanceKmFromRssi(-100.0)
        val dStrong = GeoMath.estimatedDistanceKmFromRssi(-60.0)
        // Монотонность: слабее сигнал — дальше, сильнее — ближе
        assertTrue("слабее сигнал → дальше", dWeak > d1km)
        assertTrue("сильнее сигнал → ближе", dStrong < d1km)
        assertTrue("-100 дБм ≈ 7 км (получено $dWeak)", dWeak in 3.0..15.0)
        assertTrue("-60 дБм ≈ 0.3 км (получено $dStrong)", dStrong in 0.1..0.7)
        // Round-trip: d из RSSI → RSSI из d → d обратно (уравнение модели)
        val rssi = 17.0 - (32.44 + 20 * kotlin.math.log10(869.5) + 30 * kotlin.math.log10(d1km))
        val back = GeoMath.estimatedDistanceKmFromRssi(rssi)
        assertEquals(d1km, back, 0.01)
    }
}
