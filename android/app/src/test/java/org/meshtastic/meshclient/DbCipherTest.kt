package org.meshtastic.meshclient

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import javax.crypto.spec.SecretKeySpec

/**
 * Шифрование БД at rest (ROADMAP долг D2) — паритет с MeshCTests
 * (D2-тесты DbContainer/ChatStore): контейнер MCHDBE1 (magic(8) +
 * nonce(12) + AES-256-GCM), golden-вектор формата общий с macOS
 * TestDbCipher (побайтовый паритет). JVM-тесты: TestDbCipher
 * (javax.crypto) + JdbcSqlBackend; прод-AndroidKeyStoreDbCipher
 * верифицируется на устройстве (instrumented — AndroidKeyStore в JVM
 * недоступен).
 */
class DbCipherTest {

    @get:Rule
    val tempDir = TemporaryFolder()

    /** Golden-вектор формата (паритет с macOS): ключ 0x01×32,
        nonce 0x02×12, открытый текст "GoldenVector" */
    private val goldenHex =
        "4d43484442453102020202020202020202020240b9a52d2f399798b0b8d3ba061bc6cf6ffb07c3adf14c0d89d5338e"

    private fun hexToBytes(hex: String): ByteArray {
        val out = ByteArray(hex.length / 2)
        var i = 0
        while (i < hex.length) {
            out[i / 2] = hex.substring(i, i + 2).toInt(16).toByte()
            i += 2
        }
        return out
    }

    private fun msg(id: UInt, text: String) = ChatMessage(
        packetID = id, fromNode = 7u, text = text, isIncoming = true,
    )

    @Test
    fun testContainerRoundTrip() {
        val cipher = TestDbCipher()
        val plain = "MeshClient chats.db — тест контейнера".toByteArray()
        val container = cipher.encrypt(plain)
        assertTrue("D2: контейнер распознан по магии", DbContainer.isContainer(container))
        assertFalse("D2: контейнер — не открытый SQLite", DbContainer.isPlaintextSqlite(container))
        assertArrayEquals("D2: round-trip шифр→дешифр", plain, cipher.decrypt(container))
        // Чужой ключ — аутентификация не проходит
        try {
            TestDbCipher().decrypt(container)
            throw AssertionError("D2: чужой ключ должен отклоняться")
        } catch (e: DbCipherException) {
            // ожидалось
        }
        // Битый тег — отклоняется
        val broken = container.copyOf()
        broken[broken.size - 1] = (broken[broken.size - 1].toInt() xor 0xFF).toByte()
        try {
            cipher.decrypt(broken)
            throw AssertionError("D2: битый тег должен отклоняться")
        } catch (e: DbCipherException) {
            // ожидалось
        }
        // Не-контейнер — отклоняется
        try {
            cipher.decrypt("не контейнер".toByteArray())
            throw AssertionError("D2: не-контейнер должен отклоняться")
        } catch (e: DbCipherException) {
            // ожидалось
        }
    }

    @Test
    fun testGoldenVector() {
        // Побайтовый паритет с macOS: фиксированные ключ/nonce →
        // детерминированный контейнер (общий golden)
        val key = SecretKeySpec(ByteArray(32) { 0x01 }, "AES")
        val nonce = ByteArray(12) { 0x02 }
        val cipher = TestDbCipher(key, nonce)
        val plain = "GoldenVector".toByteArray()
        val expected = hexToBytes(goldenHex)
        assertArrayEquals("D2 golden: контейнер == эталон", expected, cipher.encrypt(plain))
        assertArrayEquals("D2 golden: эталон дешифруется", plain, cipher.decrypt(expected))
    }

    @Test
    fun testChatStoreEncryptedRoundTrip() {
        val file = File(tempDir.root, "chats.json")
        val dbFile = File(file.parentFile, "chats.db")
        val cipher = TestDbCipher()

        // Запись в зашифрованное хранилище
        val store = ChatStore(file, { JdbcSqlBackend.open(it) }, StoreEncryption.Cipher(cipher))
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(msg(21u, "зашифрованный текст"))
        archive.favorites.add(7u)
        store.save(archive)
        store.close()

        // На диске — контейнер (магия), открытый SQLite — в рабочем файле
        val diskData = dbFile.readBytes()
        assertTrue("D2 round-trip: chats.db — контейнер", DbContainer.isContainer(diskData))
        assertFalse("D2 round-trip: на диске нет открытого SQLite",
            DbContainer.isPlaintextSqlite(diskData))
        val workFile = File(dbFile.parentFile, dbFile.name + ".work")
        assertTrue("D2 round-trip: рабочий файл есть", workFile.exists())

        // Чтение свежим экземпляром (тот же шир) — данные целы
        val fresh = ChatStore(file, { JdbcSqlBackend.open(it) }, StoreEncryption.Cipher(cipher))
        val loaded = fresh.load()
        assertEquals(1, loaded.direct[7u]?.size)
        assertEquals("зашифрованный текст", loaded.direct[7u]?.get(0)?.text)
        assertTrue("D2 round-trip: настройки восстановлены", loaded.favorites.contains(7u))
        fresh.close()
        // Снимок ПОСЛЕ fresh.close(): закрытие пересинхронизирует контейнер
        // (новый случайный nonce — байты отличаются от первого снимка,
        // содержимое то же); «не тронут» проверяем относительно этого
        val diskDataNow = dbFile.readBytes()

        // Другой шир — данные не читаются (fail-closed: loadFailed, запись
        // пропускается — контейнер цел)
        val wrong = ChatStore(file, { JdbcSqlBackend.open(it) }, StoreEncryption.Cipher(TestDbCipher()))
        val empty = wrong.load()
        assertTrue("D2 round-trip: чужой шир — пустой архив", empty.direct.isEmpty())
        wrong.save(ChatStore.Archive().apply {
            direct[9u] = mutableListOf(msg(1u, "x"))
        })
        wrong.close()
        assertArrayEquals("D2 round-trip: после неудачной записи контейнер не тронут",
            diskDataNow, dbFile.readBytes())
    }

    @Test
    fun testChatStoreMigrateFromPlaintext() {
        val file = File(tempDir.root, "chats.json")
        val dbFile = File(file.parentFile, "chats.db")

        // Старое хранилище (до D2): открытый SQLite
        val legacy = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(msg(31u, "legacy"))
        archive.favorites.add(7u)
        legacy.save(archive)
        legacy.close()
        val legacyData = dbFile.readBytes()
        assertTrue("D2 миграция: до — открытый SQLite", DbContainer.isPlaintextSqlite(legacyData))

        // Тот же файл — зашифрованным хранилищем: миграция + данные целы
        val cipher = TestDbCipher()
        val migrated = ChatStore(file, { JdbcSqlBackend.open(it) }, StoreEncryption.Cipher(cipher))
        val loaded = migrated.load()
        assertEquals("D2 миграция: данные перенесены", "legacy", loaded.direct[7u]?.get(0)?.text)
        assertTrue("D2 миграция: настройки перенесены", loaded.favorites.contains(7u))
        migrated.close()
        val afterData = dbFile.readBytes()
        assertTrue("D2 миграция: chats.db — контейнер", DbContainer.isContainer(afterData))
        assertFalse("D2 миграция: открытого SQLite на диске нет",
            DbContainer.isPlaintextSqlite(afterData))

        // Повторное открытие (идемпотентность): данные те же
        val again = ChatStore(file, { JdbcSqlBackend.open(it) }, StoreEncryption.Cipher(cipher))
        assertEquals("D2 миграция: повторное открытие", "legacy",
            again.load().direct[7u]?.get(0)?.text)
        again.close()
    }
}