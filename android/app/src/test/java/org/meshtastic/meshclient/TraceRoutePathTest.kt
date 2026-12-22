package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Чистая логика геометрии маршрута трассировки на карте (фича 2.4; порт
    теста TraceRoutePath MeshCTests): цепочка своя → hop-и → целевая,
    пропуск hop-ов без позиции, нумерация бейджей, легенда. */
class TraceRoutePathTest {

    @Test
    fun testChainSkipsHopsWithoutPosition() {
        // Цепочка: своя(1) → hop A(2) → hop B(3) → целевая(4); у B нет позиции
        val positions = mapOf<UInt, Pair<Double, Double>>(
            1u to (55.0 to 37.0),
            2u to (56.0 to 37.0),
            4u to (58.0 to 37.0),
        )
        val path = TraceRoutePath.build(listOf(1u, 2u, 3u, 4u), 1u, positions)
        assertNotNull("маршрут строится", path)
        requireNotNull(path)
        assertEquals(3, path.points.size) // hop без позиции (3) пропущен
        assertEquals(listOf(1u, 2u, 4u), path.points.map { it.nodeNum })
        assertEquals(2, path.hopCount)
        assertEquals(1, path.missingCount)
        assertNull(path.points[0].badge) // своя нода — без бейджа
        assertEquals(1, path.points[1].badge) // hop A — бейдж 1
        assertNull(path.points[2].badge) // целевая нода — без бейджа
    }

    @Test
    fun testBadgeNumberingKeepsHopOrdinals() {
        // Нумерация бейджей не смещается при пропуске hop-а без позиции:
        // своя(1) → A(2) → B(3, без позиции) → C(4) → целевая(5)
        val positions = mapOf<UInt, Pair<Double, Double>>(
            1u to (55.0 to 37.0),
            2u to (56.0 to 37.0),
            4u to (57.0 to 37.0),
            5u to (58.0 to 37.0),
        )
        val path = TraceRoutePath.build(listOf(1u, 2u, 3u, 4u, 5u), 1u, positions)
        requireNotNull(path)
        assertEquals(3, path.hopCount) // hop-ов 3 (B без позиции тоже считается)
        assertEquals(1, path.missingCount)
        // Бейджи сохраняют номер hop-а (пропуск виден): своя — nil,
        // A(2) — 1, B(3) пропущен, C(4) — 3, целевая — nil
        assertEquals(listOf<Int?>(null, 1, 3, null), path.points.map { it.badge })
    }

    @Test
    fun testZeroPositionMeansUnset() {
        // (0,0) = позиция не задана (паритет с hasValidPosition)
        val positions = mapOf<UInt, Pair<Double, Double>>(
            1u to (55.0 to 37.0),
            2u to (0.0 to 0.0),
        )
        val path = TraceRoutePath.build(listOf(1u, 2u), 1u, positions)
        requireNotNull(path)
        assertEquals(1, path.points.size)
        assertEquals(0, path.hopCount) // прямая связь — hop-ов 0
        assertEquals(1, path.missingCount)
    }

    @Test
    fun testEmptyRouteReturnsNull() {
        val positions = mapOf<UInt, Pair<Double, Double>>(1u to (55.0 to 37.0))
        assertNull(TraceRoutePath.build(null, 1u, positions))
        assertNull(TraceRoutePath.build(emptyList(), 1u, positions))
    }

    @Test
    fun testRouteWithoutOwnNode() {
        // pkt_to == 0: цепочка начинается с первого hop-а (он промежуточный)
        val positions = mapOf<UInt, Pair<Double, Double>>(
            2u to (55.0 to 37.0),
            3u to (56.0 to 37.0),
            4u to (57.0 to 37.0),
        )
        val path = TraceRoutePath.build(listOf(2u, 3u, 4u), 1u, positions)
        requireNotNull(path)
        assertEquals(2, path.hopCount)
        assertEquals(listOf<Int?>(1, 2, null), path.points.map { it.badge })
    }

    @Test
    fun testLegendAndHopsWord() {
        // Склонение и легенда (паритет с macOS TraceRoutePath)
        assertEquals("1 хоп", TraceRoutePath.hopsWord(1))
        assertEquals("2 хопа", TraceRoutePath.hopsWord(2))
        assertEquals("5 хопов", TraceRoutePath.hopsWord(5))
        assertEquals("11 хопов", TraceRoutePath.hopsWord(11))
        assertEquals("Маршрут: 3 хопа", TraceRoutePath.legend(3, 0))
        assertEquals("Маршрут: 3 хопа, 1 без позиции", TraceRoutePath.legend(3, 1))
        assertEquals("Маршрут: прямая связь", TraceRoutePath.legend(0, 0))
        assertTrue(TraceRoutePath.legend(3, 1).contains("без позиции"))
    }
}
