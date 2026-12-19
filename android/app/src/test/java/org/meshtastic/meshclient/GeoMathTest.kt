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
}
