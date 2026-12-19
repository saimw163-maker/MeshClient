package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Date

/** Чистая логика трассировки (без JNI): масштабирование таймаута по
    размеру сети и подсказка свежести цели (порт логики macOS). */
class TracerouteLogicTest {

    @Test
    fun testTimeoutScalesWithNetworkSize() {
        // Малая сеть — база 30 с
        assertEquals(30_000L, MeshSession.tracerouteTimeoutMs(0))
        // Линейный рост: 0.25 с на ноду
        assertEquals(40_000L, MeshSession.tracerouteTimeoutMs(40))
        // 145–250 нод — 66–90 с вместо прежних 30 с
        assertEquals(66_250L, MeshSession.tracerouteTimeoutMs(145))
        assertEquals(77_500L, MeshSession.tracerouteTimeoutMs(190))
        assertEquals(90_000L, MeshSession.tracerouteTimeoutMs(250))
        // Кап 90 с и на более крупных сетях
        assertEquals(90_000L, MeshSession.tracerouteTimeoutMs(1000))
    }

    @Test
    fun testLastHeardAgeText() {
        val now = Date()
        fun nodeAgo(seconds: Long) =
            MeshNode(num = 7u, lastHeard = Date(now.time - seconds * 1000))
        assertEquals("только что", nodeAgo(30).lastHeardAgeText(now = now))
        assertEquals("26 мин", nodeAgo(26 * 60).lastHeardAgeText(now = now))
        assertEquals("59 мин", nodeAgo(59 * 60).lastHeardAgeText(now = now))
        assertEquals("1 ч 20 мин", nodeAgo(80 * 60).lastHeardAgeText(now = now))
        assertEquals("23 ч 59 мин", nodeAgo((24 * 60 - 1) * 60).lastHeardAgeText(now = now))
        assertEquals("2 д 3 ч", nodeAgo(51 * 3600).lastHeardAgeText(now = now))
        // lastHeard неизвестен — возраст не показать
        assertNull(MeshNode(num = 7u).lastHeardAgeText(now = now))
    }

    @Test
    fun testIsStaleHeard() {
        val now = Date()
        // lastHeard неизвестен — всегда «застарелая» (предупреждаем)
        assertTrue(MeshNode(num = 7u).isStaleHeard(now = now))
        // Старше часового окна — предупреждение нужно
        assertTrue(MeshNode(num = 7u, lastHeard = Date(now.time - 3601_000)).isStaleHeard(now = now))
        // Свежая нода — предупреждение не показываем
        assertFalse(MeshNode(num = 7u, lastHeard = Date(now.time - 60_000)).isStaleHeard(now = now))
        // Пользовательское окно
        assertFalse(MeshNode(num = 7u, lastHeard = Date(now.time - 90_000))
            .isStaleHeard(windowSeconds = 300, now = now))
    }
}
