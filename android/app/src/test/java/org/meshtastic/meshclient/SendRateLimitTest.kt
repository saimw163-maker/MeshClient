package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Юнит-тесты rate-limitera исходящих (находка S9): SendRateGate — чистая
 * логика с инъектированными часами (детерминированно, без JNI/сессии);
 * routingErrorText — паритет с enum Routing.Error (mesh.proto) и macOS.
 * Пайплайн-сценарии очереди/отправки — в SessionPipelineTest (там JNI).
 */
class SendRateLimitTest {

    @Test
    fun testGateFreshStateAndUnknownPortnum() {
        val now = 1_000_000L
        val gate = SendRateGate(clock = { now })
        // Свежее состояние: все окна открыты
        assertEquals(0L, gate.remaining(1u))
        assertEquals(0L, gate.remaining(3u))
        assertEquals(0L, gate.remaining(70u))
        // Незнакомый portnum (admin/nodeinfo/...) — не троттлится
        assertEquals(0L, gate.remaining(6u))
    }

    @Test
    fun testGateTextWindow() {
        var now = 0L
        val gate = SendRateGate(clock = { now })
        gate.record(1u) // текст отправлен в t=0
        assertEquals(2_000L, gate.remaining(1u))
        now = 1_500L
        assertEquals(500L, gate.remaining(1u))
        now = 2_000L
        assertEquals(0L, gate.remaining(1u)) // окно прошло
        gate.record(1u)
        now = 2_500L
        assertEquals(1_500L, gate.remaining(1u))
    }

    @Test
    fun testGateWindowsIndependentPerPortnum() {
        var now = 0L
        val gate = SendRateGate(clock = { now })
        gate.record(1u) // текст в t=0 (окно 2 с)
        gate.record(3u) // позиция в t=0 (окно 10 с)
        assertEquals(2_000L, gate.remaining(1u))
        assertEquals(10_000L, gate.remaining(3u))
        now = 3_000L
        assertEquals(0L, gate.remaining(1u))    // текст: окно прошло
        assertEquals(7_000L, gate.remaining(3u)) // позиция: ещё троттлит
        now = 10_000L
        assertEquals(0L, gate.remaining(3u))
    }

    @Test
    fun testGateClampAtZero() {
        var now = 100_000L
        val gate = SendRateGate(clock = { now })
        gate.record(70u) // traceroute в t=100000 (окно 30 с)
        now = 200_000L   // спустя 100 с
        assertEquals(0L, gate.remaining(70u)) // без отрицательных значений
    }

    @Test
    fun testRoutingErrorTextParity() {
        val session = MeshSession(transport = MeshSession.Transport { })
        // Паритет с enum Routing.Error (mesh.proto) и таблицей macOS
        assertEquals("нет маршрута", session.routingErrorText(1))
        assertEquals("получен NAK", session.routingErrorText(2))
        assertEquals("таймаут", session.routingErrorText(3))
        assertEquals("нет интерфейса", session.routingErrorText(4))
        assertEquals("исчерпан лимит ретрансляций", session.routingErrorText(5))
        assertEquals("канал отключён", session.routingErrorText(6))
        assertEquals("пакет слишком большой", session.routingErrorText(7))
        assertEquals("нет ответа", session.routingErrorText(8))
        assertEquals("лимит duty cycle", session.routingErrorText(9))
        assertEquals("запрос отклонён прошивкой", session.routingErrorText(32))
        assertEquals("частая отправка — рация ограничивает", session.routingErrorText(38))
        assertTrue(session.routingErrorText(99).contains("99"))
    }
}