package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * PSK-аудит канала (0.13.0 §1) — векторы паритета с MeshCTests
 * testPskAudit (контракт: Tests/Scenarios/README.md «Аудит PSK»):
 * классификация и тексты предупреждений должны совпадать побайтово
 * с macOS PskAudit.audit/warning.
 */
class PskAuditTest {

    private fun assertVector(psk: ByteArray, expected: PskAudit,
                             expectWarning: Boolean, what: String) {
        assertEquals(what, expected, PskAuditCheck.audit(psk))
        val w = PskAuditCheck.warning(psk)
        if (expectWarning) assertNotNull("$what: предупреждение есть", w)
        else assertNull("$what: предупреждения нет", w)
    }

    @Test
    fun testPskAuditVectors() {
        assertVector(byteArrayOf(), PskAudit.NONE, true, "пустой — без шифрования")
        assertVector(byteArrayOf(0x01), PskAudit.DEFAULT_KEY, true, "0x01 — дефолтный публичный")
        assertVector(byteArrayOf(0x02), PskAudit.WEAK, true, "0x02 — слабый (1 байт)")
        assertVector(byteArrayOf(0x00, 0x00), PskAudit.WEAK, true, "нули — слабый")
        assertVector(byteArrayOf(0x01, 0x02), PskAudit.OK, false, "свой 2 байта — ok")
        assertVector(ByteArray(16) { 0x01 }, PskAudit.OK, false, "16×0x01 — свой")
        assertVector(ByteArray(32), PskAudit.WEAK, true, "32 нуля — слабый")
        assertVector(byteArrayOf(0x01, 0x00), PskAudit.OK, false, "0x01+0x00 — свой")
    }

    @Test
    fun testWarningTextsParity() {
        // Тексты паритета (побайтово с macOS PskAudit.warning)
        assertEquals(
            "Канал без шифрования — любой в сети прочтёт трафик. Задайте PSK.",
            PskAuditCheck.warning(byteArrayOf()),
        )
        assertEquals(
            "Публичный дефолтный ключ (AQ==) — любой может читать и писать в канал. Задайте свой PSK (16 или 32 байта).",
            PskAuditCheck.warning(byteArrayOf(0x01)),
        )
        assertEquals(
            "Слабый ключ (1 байт или нули) — задайте случайный PSK 16 или 32 байта.",
            PskAuditCheck.warning(byteArrayOf(0x02)),
        )
        assertNull(PskAuditCheck.warning(ByteArray(16) { (it + 1).toByte() }))
    }
}