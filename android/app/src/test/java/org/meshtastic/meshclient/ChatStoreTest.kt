package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * ChatStore: атомарная запись + бэкап .bak и откат на него при повреждении
 * основного файла (ROADMAP 1.5, фикс «атомарная запись chats.json + .bak»).
 * История чатов — критичные данные; crash во время записи или повреждение
 * файла не должны приводить к её потере.
 */
class ChatStoreTest {

    @get:Rule
    val tempDir = TemporaryFolder()

    private fun message(id: UInt, text: String) = ChatMessage(
        packetID = id, fromNode = 7u, text = text, isIncoming = false,
    )

    @Test
    fun testSaveLoadRoundTrip() {
        val file = File(tempDir.root, "chats.json")
        val store = ChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "привет"), message(2u, "mesh"))
        store.save(archive)

        val loaded = ChatStore(file).load()
        assertEquals(2, loaded.direct[7u]?.size)
        assertEquals("привет", loaded.direct[7u]?.get(0)?.text)
        assertEquals("mesh", loaded.direct[7u]?.get(1)?.text)
    }

    @Test
    fun testLoadFallsBackToBackupOnCorruption() {
        val file = File(tempDir.root, "chats.json")
        val backup = File(tempDir.root, "chats.json.bak")
        val store = ChatStore(file)

        // 1-я запись: .bak ещё нет (файла не было)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "важное сообщение"))
        store.save(archive)

        // 2-я запись: .bak = состояние до этой записи (1 сообщение)
        archive.direct[7u]?.add(message(2u, "второе"))
        store.save(archive)
        assertEquals(true, backup.exists()) // .bak создан

        // Повреждаем основной файл (crash во время записи / повреждение)
        file.writeText("{ это не JSON !!!")

        // load() откатывается на .bak — история не потеряна
        val loaded = ChatStore(file).load()
        val msgs = loaded.direct[7u]
        assertNotNull("восстановление из .bak", msgs)
        // .bak — состояние предыдущей записи (1 сообщение); последнее не потеряно,
        // но и не «мутит» — это стандартное поведение бэкапа предыдущей версии
        assertEquals(1, msgs?.size)
        assertEquals("важное сообщение", msgs?.get(0)?.text)
    }

    @Test
    fun testAtomicWriteLeavesNoTmpFile() {
        val file = File(tempDir.root, "chats.json")
        val store = ChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "тест"))
        store.save(archive)

        // После атомарной записи временный файл заменён основным — осколков нет
        assertNull(File(tempDir.root, "chats.json.tmp").let { if (it.exists()) it else null })
        assertEquals(true, file.exists())
    }

    @Test
    fun testLoadMissingFileReturnsEmpty() {
        val file = File(tempDir.root, "chats.json") // не существует, .bak тоже нет
        val loaded = ChatStore(file).load()
        assertEquals(0, loaded.direct.size)
    }
}