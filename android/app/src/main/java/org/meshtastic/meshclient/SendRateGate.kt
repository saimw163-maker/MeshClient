package org.meshtastic.meshclient

/**
 * Клиентский учёт rate-limit прошивки для исходящих ToRadio-пакетов с
 * телефона (находка S9). Прошивка троттлит per portnum (PhoneAPI.cpp
 * handleToRadio: TEXT_MESSAGE 2 с, POSITION/WAYPOINT/ALERT/TELEMETRY 10 с,
 * TRACEROUTE 30 с; при превышении — NAK
 * Routing.Error.RATE_LIMIT_EXCEEDED=38). Сессия фиксирует факт отправки
 * per portnum (record) и спрашивает остаток окна (remaining). Окна —
 * compile-time константы прошивки (запросить их у рации нельзя; сверено по
 * исходникам 2.7.x/2.8.3 — Issue #6700: могут измениться в будущих
 * сборках). Чистый класс — юнит-тестируема без сессии (часы инъектируются
 * для детерминированных тестов). Порт SendRateGate (Models.swift, macOS).
 */
class SendRateGate(private val clock: () -> Long = { System.currentTimeMillis() }) {

    companion object {
        /** portnum → окно троттлинга, мс (firmware PhoneAPI.cpp). Клиент
            отправляет только эти три portnum; прошивка также троттлит
            WAYPOINT/ALERT/TELEMETRY (10 с) — клиент их не отправляет. */
        val WINDOWS_MS: Map<UInt, Long> = mapOf(
            1u to 2_000L,   // TEXT_MESSAGE_APP (текст + tapback-реакции)
            3u to 10_000L,  // POSITION_APP (📍, ping уровня приёма)
            70u to 30_000L, // TRACEROUTE_APP
        )
    }

    private val lastSent = mutableMapOf<UInt, Long>()

    /** Зафиксировать отправку пакета данного portnum (в момент записи в рацию). */
    fun record(portnum: UInt) {
        lastSent[portnum] = clock()
    }

    /** Остаток окна троттлинга, мс; 0 — можно отправлять сейчас. */
    fun remaining(portnum: UInt): Long {
        val window = WINDOWS_MS[portnum] ?: return 0
        val last = lastSent[portnum] ?: return 0
        return (window - (clock() - last)).coerceAtLeast(0)
    }
}