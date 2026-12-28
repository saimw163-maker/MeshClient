package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Сеточная кластеризация карты (ROADMAP 1.0.0 п.7) — вектор паритета с
 * macOS: сценарии 1:1 с testMapClustering (Tests/MeshCTests/main.swift).
 */
class MapClustererTest {

    private fun node(num: UInt, lat: Double, lon: Double) = MeshNode(
        num = num, userID = "test-$num", latitude = lat, longitude = lon,
    )

    private fun ids(items: List<MapClusterer.Item>): List<String> = items.map {
        when (it) {
            is MapClusterer.Item.Single -> "single-${it.node.num}"
            is MapClusterer.Item.Cluster -> "cluster-${it.group.members.size}"
        }
    }

    @Test
    fun testNearbyNodesGroupIntoCluster() {
        // 1. Близкие ноды (одна ячейка) → 1 кластер, центроид = среднее
        val a = node(1u, 55.7510, 37.6170)
        val b = node(2u, 55.7515, 37.6175)
        val c = node(3u, 55.7505, 37.6165)
        val items = MapClusterer.cluster(listOf(a, b, c), cellLon = 0.01)
        assertEquals("3 близкие ноды → 1 кластер", 1, items.size)
        val group = (items[0] as MapClusterer.Item.Cluster).group
        assertEquals(3, group.members.size)
        assertEquals(55.7510, group.centroidLat, 1e-9)
        assertEquals(37.6170, group.centroidLon, 1e-9)
    }

    @Test
    fun testFarNodesStaySingle() {
        // 2. Далёкие ноды (разные ячейки) → одиночные
        val items = MapClusterer.cluster(
            listOf(node(1u, 55.0, 37.0), node(2u, 56.0, 38.0)), cellLon = 0.01,
        )
        assertEquals(2, items.size)
        assertTrue(items.all { it is MapClusterer.Item.Single })
    }

    @Test
    fun testWideCellGroupsNodes() {
        // 3. Размер ячейки влияет на группировку: широкая ячейка → 1 кластер
        val items = MapClusterer.cluster(
            listOf(node(1u, 55.0, 37.0), node(2u, 56.0, 38.0)), cellLon = 5.0,
        )
        assertEquals(1, items.size)
        assertTrue(items[0] is MapClusterer.Item.Cluster)
    }

    @Test
    fun testExcludedNodesStaySingle() {
        // 4. excluded (своя/фокусная) всегда одиночные, остальные — без пары
        val own = node(7u, 55.7510, 37.6170)
        val other = node(8u, 55.7512, 37.6172)
        val items = MapClusterer.cluster(listOf(own, other), cellLon = 0.01,
                                         excluded = setOf(7u))
        assertEquals(2, items.size)
        assertTrue(items.any { it is MapClusterer.Item.Single && it.node.num == 7u })
        assertTrue(items.all { it is MapClusterer.Item.Single })
    }

    @Test
    fun testLatitudeSeparatesCells() {
        // 5. Разная широта (одна долгота) — ордината Меркатора разносит ячейки
        val items = MapClusterer.cluster(
            listOf(node(1u, 55.0, 37.0), node(2u, 56.0, 37.0)), cellLon = 0.01,
        )
        assertEquals(2, items.size)
    }

    @Test
    fun testEmptyListAndZeroCell() {
        // 6. Пустой список / cellLon ≤ 0
        assertTrue(MapClusterer.cluster(emptyList(), cellLon = 0.01).isEmpty())
        val a = node(1u, 55.7510, 37.6170)
        val b = node(2u, 55.7515, 37.6175)
        val items = MapClusterer.cluster(listOf(a, b), cellLon = 0.0)
        assertEquals(2, items.size)
        assertTrue(items.all { it is MapClusterer.Item.Single })
    }

    @Test
    fun testDeterministicOrder() {
        // 7. Детерминированность: одинаковый вход → одинаковый порядок
        val nodes = listOf(
            node(1u, 55.7510, 37.6170), node(2u, 55.7515, 37.6175),
            node(3u, 55.7505, 37.6165), node(4u, 55.9, 37.9),
        )
        val r1 = MapClusterer.cluster(nodes, cellLon = 0.05)
        val r2 = MapClusterer.cluster(nodes, cellLon = 0.05)
        assertEquals(ids(r1), ids(r2))
    }

    @Test
    fun testInputOrderIndependent() {
        // 8. Независимость от порядка входа (абсолютная сетка — панорамирование
        //    не перестраивает кластеры)
        val a = node(1u, 55.7510, 37.6170)
        val b = node(2u, 55.7515, 37.6175)
        assertEquals(ids(MapClusterer.cluster(listOf(a, b), cellLon = 0.01)),
                     ids(MapClusterer.cluster(listOf(b, a), cellLon = 0.01)))
    }

    @Test
    fun testClusterSizeTiers() {
        // 9. Тиры размера маркера (паритет с macOS clusterSize)
        assertEquals(30, MapClusterer.clusterSizeDp(2))
        assertEquals(30, MapClusterer.clusterSizeDp(9))
        assertEquals(36, MapClusterer.clusterSizeDp(10))
        assertEquals(36, MapClusterer.clusterSizeDp(49))
        assertEquals(42, MapClusterer.clusterSizeDp(50))
    }

    @Test
    fun testMercatorProperties() {
        // 10. Ордината Меркатора: 0° → 0; симметрия; зажим ±85°
        assertEquals(0.0, MapClusterer.mercYDeg(0.0), 1e-12)
        assertEquals(0.0, MapClusterer.mercYDeg(45.0) + MapClusterer.mercYDeg(-45.0), 1e-9)
        assertEquals(MapClusterer.mercYDeg(85.0), MapClusterer.mercYDeg(89.0), 1e-12)
    }
}