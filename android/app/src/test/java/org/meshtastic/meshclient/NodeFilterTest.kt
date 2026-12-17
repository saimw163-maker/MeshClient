package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Test
import org.meshtastic.meshclient.ui.NodeFilter
import org.meshtastic.meshclient.ui.filterNodesForList
import java.util.Date

/**
 * Юнит-тесты быстрых фильтров списка нод (ui.filterNodesForList).
 *
 * Ключевая регрессия: пресет («Избранные»/«Слышимые») обязан применяться,
 * даже когда строка поиска пуста — иначе чипы фильтра «не работают».
 */
class NodeFilterTest {

    private val now = Date()
    /** Слышана минуту назад — «в эфире» */
    private val fresh = MeshNode(num = 1u, longName = "alpha", userID = "!00000001",
        lastHeard = Date(now.time - 60_000))
    /** Слышана 2 часа назад — вне окна часа */
    private val stale = MeshNode(num = 2u, longName = "beta", userID = "!00000002",
        lastHeard = Date(now.time - 2 * 3_600_000))
    /** Без lastHeard — не «в эфире» */
    private val silent = MeshNode(num = 3u, longName = "gamma", userID = "!00000003")

    private val all = listOf(fresh, stale, silent)
    private val favorites = setOf(1u, 3u)
    private val isFav: (MeshNode) -> Boolean = { favorites.contains(it.num) }

    @Test
    fun testAllFilterKeepsEverything() {
        val r = filterNodesForList(all, NodeFilter.All, "", isFav)
        assertEquals(3, r.size)
    }

    @Test
    fun testFavoriteFilterWithoutQuery() {
        // Регрессия: пресет применяется при пустом поиске
        val r = filterNodesForList(all, NodeFilter.Favorite, "", isFav)
        assertEquals(listOf(1u, 3u), r.map { it.num })
    }

    @Test
    fun testHeardFilterWithoutQuery() {
        val r = filterNodesForList(all, NodeFilter.Heard, "", isFav)
        assertEquals(listOf(1u), r.map { it.num })
    }

    @Test
    fun testFavoriteAndQueryIntersect() {
        val r = filterNodesForList(all, NodeFilter.Favorite, "  alp ", isFav)
        assertEquals(listOf(1u), r.map { it.num })
    }

    @Test
    fun testHeardAndQueryNoMatch() {
        val r = filterNodesForList(all, NodeFilter.Heard, "zzz", isFav)
        assertEquals(0, r.size)
    }

    @Test
    fun testQueryMatchesByHardwareAndRole() {
        val tbeam = MeshNode(num = 9u, longName = "", userID = "!00000009",
            hwModelText = "TBeam", roleText = "Router")
        val r = filterNodesForList(listOf(tbeam), NodeFilter.All, "tbeam", isFav)
        assertEquals(listOf(9u), r.map { it.num })
        val r2 = filterNodesForList(listOf(tbeam), NodeFilter.All, "router", isFav)
        assertEquals(listOf(9u), r2.map { it.num })
    }
}
