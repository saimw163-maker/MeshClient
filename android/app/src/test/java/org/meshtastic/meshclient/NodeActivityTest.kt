package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Векторы паритета NodeActivity (0.15.0 §2) — 1:1 с macOS MeshCTests
 * testNodeActivityParityVectors (NodeActivity.swift): почасовые корзины
 * окна + русская плюрализация счётчика событий.
 */
class NodeActivityTest {

    private val now = 1_700_000_000L

    private fun ev(ts: Long) =
        ChatStore.HeardEvent(nodeNum = 7u, tsSec = ts, rssi = null, snr = null)

    @Test
    fun testHourlyBuckets() {
        // Пусто — 24 нуля
        val empty = NodeActivity.hourlyBuckets(emptyList(), now)
        assertEquals(24, empty.size)
        assertTrue(empty.all { it == 0 })
        // Внутри окна: текущий час / 5 ч назад / граница окна (включительно)
        val buckets = NodeActivity.hourlyBuckets(
            listOf(ev(now - 3600), ev(now - 3600), ev(now - 5 * 3600), ev(now - 86400)),
            now,
        )
        assertEquals(24, buckets.size)
        assertEquals(2, buckets[23])
        assertEquals(1, buckets[19])
        assertEquals(1, buckets[0])
        assertEquals(4, buckets.sum())
        // Старше окна — не считается
        assertEquals(0, NodeActivity.hourlyBuckets(listOf(ev(now - 86400 - 1)), now).sum())
        // Параметр hours
        val two = NodeActivity.hourlyBuckets(
            listOf(ev(now - 3600), ev(now - 7200), ev(now - 7201)), now, hours = 2,
        )
        assertTrue(two.contentEquals(intArrayOf(1, 1)))
    }

    @Test
    fun testEventsPlural() {
        // Плюрализация (1 событие / 2 события / 5 событий; 11-14 — событий)
        assertEquals("событий", NodeActivity.eventsPlural(0))
        assertEquals("событие", NodeActivity.eventsPlural(1))
        assertEquals("события", NodeActivity.eventsPlural(2))
        assertEquals("событий", NodeActivity.eventsPlural(5))
        assertEquals("событий", NodeActivity.eventsPlural(11))
        assertEquals("событий", NodeActivity.eventsPlural(12))
        assertEquals("событие", NodeActivity.eventsPlural(21))
        assertEquals("события", NodeActivity.eventsPlural(22))
        assertEquals("событий", NodeActivity.eventsPlural(25))
        assertEquals("событий", NodeActivity.eventsPlural(100))
        assertEquals("событие", NodeActivity.eventsPlural(101))
        assertEquals("событий", NodeActivity.eventsPlural(111))
        // 112 = сто двенадцать СОБЫТИЙ (правило 11-14 смотрит на две последние
        // цифры: 12 — teen → genitive plural); 122 = сто двадцать два события
        assertEquals("событий", NodeActivity.eventsPlural(112))
        assertEquals("события", NodeActivity.eventsPlural(122))
    }
}