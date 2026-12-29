package org.meshtastic.meshclient

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.Date

/**
 * ChatStore на SQLite (Тир 3 / A3, инкремент 2 — Android): round-trip, полная
 * замена, миграция chats.json → SQLite (полный формат + откат на .bak). Бэкенд
 * в JVM-тестах — sqlite-jdbc (jdbcChatStore); в проде — framework SQLite
 * (SqlBackend). История — критичные данные: миграция должна быть Lossless,
 * save — полной заменой (без накопления дублей).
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
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "привет"), message(2u, "mesh"))
        store.save(archive)

        val loaded = jdbcChatStore(file).load()
        assertEquals(2, loaded.direct[7u]?.size)
        assertEquals("привет", loaded.direct[7u]?.get(0)?.text)
        assertEquals("mesh", loaded.direct[7u]?.get(1)?.text)
    }

    // ---- Дебаунс записи (ROADMAP техдолг, ревью 0.11.0 finding 4; паритет
    // с macOS serial-очередь + 0.6 с): scheduleSave/flushPending/close ----

    @Test
    fun testSchemaDocsCoverAllTablesAndColumns() {
        // Все таблицы БД (sqlite_master) и их колонки (pragma table_info)
        // имеют русское описание в schema_docs — ревью 28.12 (пробел
        // telemetry_samples/channels/messages_fts/schema_docs закрыт);
        // тест — защита от повторения при добавлении новых таблиц
        val file = File.createTempFile("meshclient-docs-test", ".json")
        file.deleteOnExit()
        val store = jdbcChatStore(file)
        store.save(ChatStore.Archive()) // инициализация схемы + schema_docs

        val dbFile = File(file.absoluteFile.parentFile, file.nameWithoutExtension + ".db")
        val backend = JdbcSqlBackend.open(dbFile)
        try {
            val docs = mutableSetOf<Pair<String, String>>()
            backend.query("SELECT object_name, field_name FROM schema_docs", emptyList()) { row ->
                docs += (row[0] as String) to (row[1] as String)
            }
            val tables = mutableListOf<String>()
            backend.query(
                "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
                emptyList(),
            ) { row ->
                tables += row[0] as String
            }
            assertTrue("schema пуста — тесту нечего проверять", tables.isNotEmpty())
            // FTS5 создаёт служебные теневые таблицы <имя>_data/_idx/_docsize/
            // _config (внутреннее устройство виртуальной таблицы) — не схема
            // пользователя; исключаем из проверки покрытия
            val ftsTables = mutableListOf<String>()
            backend.query("SELECT name FROM sqlite_master WHERE sql LIKE '%USING fts5%'",
                          emptyList()) { row ->
                ftsTables += row[0] as String
            }
            fun isFtsShadow(name: String) = ftsTables.any { name.startsWith("${it}_") }
            val missing = mutableListOf<String>()
            for (t in tables) {
                if (isFtsShadow(t)) continue
                if ((t to "") !in docs) missing += "$t (таблица)"
                val cols = mutableListOf<String>()
                backend.query("PRAGMA table_info($t)", emptyList()) { row ->
                    cols += row[1] as String
                }
                for (c in cols) {
                    if ((t to c) !in docs) missing += "$t.$c"
                }
            }
            assertTrue("нет русскоязычных описаний: $missing", missing.isEmpty())
        } finally {
            backend.close()
        }
    }

    @Test
    fun testHeardEventsAddQueryDedup() {
        // heard-events (v5): запись, выборка, дедупликация PK (node_num, ts)
        val file = File.createTempFile("meshclient-heard-test", ".json")
        file.deleteOnExit()
        val store = jdbcChatStore(file)
        val now = System.currentTimeMillis() / 1000
        store.addHeardEvent(42u, now)
        store.addHeardEvent(42u, now) // точный дубликат — PK (node_num, ts)
        store.addHeardEvent(43u, now - 60)
        val all = store.heardEvents(limit = 10)
        assertEquals("дедупликация: та же нода+ts → одна строка", 2, all.size)
        val byNode = store.heardEvents(nodeNum = 42u)
        assertEquals(1, byNode.size)
        assertEquals(42u, byNode[0].nodeNum)
        assertEquals(now, byNode[0].tsSec)
        // свежие первыми
        val ordered = store.heardEvents(limit = 10)
        assertTrue(ordered[0].tsSec >= ordered.last().tsSec)
    }

    @Test
    fun testHeardEventsRetention() {
        // ретенция 30 дней: старое событие удаляется при инициализации
        // схемы нового экземпляра (ensureSchema → DELETE ts < cutoff)
        val file = File.createTempFile("meshclient-heard-ret-test", ".json")
        file.deleteOnExit()
        val dbFile = File(file.absoluteFile.parentFile, file.nameWithoutExtension + ".db")
        val store = jdbcChatStore(file)
        store.save(ChatStore.Archive()) // ensureSchema (таблица пуста — очистка no-op)
        // старое событие (древнее 30 дней) — прямой вставкой в БД
        val raw = JdbcSqlBackend.open(dbFile)
        val oldTs = System.currentTimeMillis() / 1000 - HEARD_RETENTION_SEC - 3600
        raw.run(
            "INSERT OR IGNORE INTO node_heard_events (node_num, ts, rssi, snr) VALUES (?,?,?,?)",
            listOf(42L, oldTs, null, null))
        raw.close()
        // новый экземпляр — ensureSchema должен удалить старое событие
        val store2 = jdbcChatStore(file)
        val events = store2.heardEvents(nodeNum = 42u)
        assertTrue("retention: старое событие должно быть удалено",
                   events.none { it.tsSec == oldTs })
    }

    @Test
    fun testScheduleSaveFlushPending() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "debounce"))
        store.scheduleSave(archive)
        store.flushPending() // сброс отложенной записи — как перед close()
        val loaded = jdbcChatStore(file).load()
        assertEquals(1, loaded.direct[7u]?.size)
        assertEquals("debounce", loaded.direct[7u]?.get(0)?.text)
    }

    @Test
    fun testScheduleSaveCoalescesToLatest() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val first = ChatStore.Archive()
        first.direct[7u] = mutableListOf(message(1u, "first"))
        val last = ChatStore.Archive()
        last.direct[7u] = mutableListOf(message(2u, "last"))
        store.scheduleSave(first)
        store.scheduleSave(last) // всплеск: последний снимок заменяет прежний
        store.flushPending()
        val loaded = jdbcChatStore(file).load()
        assertEquals("last", loaded.direct[7u]?.get(0)?.text)
    }

    @Test
    fun testCloseFlushesPendingAndRejectsFurtherSaves() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "on destroy"))
        store.scheduleSave(archive)
        store.close() // flush + закрытие БД (MeshtasticService.onDestroy)
        store.scheduleSave(archive) // после close — молча отбрасывается, без краша
        store.close() // идемпотентно
        val loaded = jdbcChatStore(file).load()
        assertEquals(1, loaded.direct[7u]?.size)
        assertEquals("on destroy", loaded.direct[7u]?.get(0)?.text)
    }

    @Test
    fun testSaveReplacesNotAccumulates() {
        // Полная замена: вторая запись заменяет первую (без накопления/дублей)
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val a1 = ChatStore.Archive()
        a1.direct[7u] = mutableListOf(message(1u, "one"))
        store.save(a1)
        val a2 = ChatStore.Archive()
        a2.direct[7u] = mutableListOf(message(1u, "one"), message(2u, "two"))
        store.save(a2)

        val loaded = jdbcChatStore(file).load()
        assertEquals(2, loaded.direct[7u]?.size)   // ровно 2, а не 3
        assertEquals("two", loaded.direct[7u]?.get(1)?.text)
    }

    @Test
    fun testLoadMissingFileReturnsEmpty() {
        val file = File(tempDir.root, "chats.json") // не существует, .bak тоже нет
        val loaded = jdbcChatStore(file).load()
        assertEquals(0, loaded.direct.size)
    }

    @Test
    fun testMigrationFromJson() {
        // Старый chats.json (формат Android: дата — epoch millis, статус —
        // ordinal, гео — lat/lon/alt). load() → миграция → SQLite + переименование
        // в .migrated (резерв сохранён).
        val file = File(tempDir.root, "chats.json")
        // 2023-11-14T22:13:20Z, millis=000 — ISO8601-круг (секундная точность) точен
        val dateMillis = 1700000000_000L
        val json = """
            {
              "direct": {
                "7": [
                  {"packetID": 1, "fromNode": 7, "text": "privet", "date": $dateMillis, "isIncoming": true, "status": 1, "channelIndex": 0},
                  {"packetID": 2, "fromNode": 0, "text": "otvet", "date": $dateMillis, "isIncoming": false, "status": 0, "channelIndex": 0, "replyID": 1}
                ]
              },
              "channels": {
                "0": [
                  {"packetID": 3, "fromNode": 9, "text": "kanal", "date": $dateMillis, "isIncoming": true, "status": 1, "channelIndex": 0, "lat": 55.75, "lon": 37.61, "alt": 200}
                ]
              },
              "reactions": {
                "node:7": [
                  {"emoji": "👍", "fromNode": 8, "packetID": 4, "date": $dateMillis, "status": 1}
                ]
              },
              "unread": {"node:7": 3},
              "nodeFavorites": ["7"],
              "knownNodes": [7, 8, 9],
              "nodeNotes": {"7": "sosed"},
              "manualPosition": {"lat": 55.7558, "lon": 37.6173, "alt": 200},
              "alertsEnabled": false,
              "batteryAlertThreshold": 30,
              "phoneGpsEnabled": true,
              "showChannelPositions": true
            }
        """.trimIndent()
        file.writeText(json)

        val loaded = jdbcChatStore(file).load()
        assertEquals(2, loaded.direct[7u]?.size)
        assertEquals("privet", loaded.direct[7u]?.get(0)?.text)
        assertEquals(1L, loaded.direct[7u]?.get(0)?.packetID?.toLong())
        assertEquals(Date(dateMillis), loaded.direct[7u]?.get(0)?.date)
        // ordinal 1 = Delivered, ordinal 0 = Sending (enum MessageStatus)
        assertEquals(MessageStatus.Delivered, loaded.direct[7u]?.get(0)?.status)
        assertEquals(MessageStatus.Sending, loaded.direct[7u]?.get(1)?.status)
        assertEquals(1L, loaded.direct[7u]?.get(1)?.replyID?.toLong())
        assertEquals(1, loaded.channels[0]?.size)
        assertEquals("kanal", loaded.channels[0]?.get(0)?.text)
        assertEquals(55.75, loaded.channels[0]?.get(0)?.latitude)
        assertEquals(200, loaded.channels[0]?.get(0)?.altitude)
        assertEquals(1, loaded.reactions["node:7"]?.size)
        assertEquals("👍", loaded.reactions["node:7"]?.get(0)?.emoji)
        assertEquals(3, loaded.unread["node:7"])
        assertEquals(setOf(7u), loaded.favorites)
        assertEquals(setOf(7u, 8u, 9u), loaded.knownNodes)
        assertEquals("sosed", loaded.notes[7u])
        assertEquals(55.7558, loaded.manualPosition?.latitude)
        assertFalse(loaded.alertsEnabled)
        assertEquals(30, loaded.batteryAlertThreshold)
        assertTrue(loaded.phoneGpsEnabled)
        assertTrue(loaded.showChannelPositions)

        // JSON переименован в .migrated (резерв сохранён, не удалён)
        val migrated = File(tempDir.root, "chats.json.migrated")
        assertTrue("JSON → .migrated", migrated.exists())
        assertFalse("исходный JSON исчез", file.exists())

        // «Рестарт»: новый стор читает из SQLite (миграция не повторяется)
        val reloaded = jdbcChatStore(file).load()
        assertEquals(2, reloaded.direct[7u]?.size)
        assertEquals(3, reloaded.unread["node:7"])
        assertTrue(".migrated-резерв на месте", migrated.exists())
    }

    @Test
    fun testNodesRoundTrip() {
        // Таблица nodes (порт macOS testChatStoreNodesPersistence): round-trip
        // (имена/позиция/lastHeard + NULL-ы) и «save() без нод таблицу не трогает»
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val date = Date(1700000000_000L) // ISO8601-круг (секундная точность) точен
        val withGeo = MeshNode(num = 100u, longName = "Сосед", shortName = "SOC1",
                               userID = "!00000064", lastHeard = date).apply {
            latitude = 55.75
            longitude = 37.61
            altitude = 200
        }
        val noGeo = MeshNode(num = 200u)
        val archive = ChatStore.Archive()
        archive.nodes = mapOf(100u to withGeo, 200u to noGeo)
        store.save(archive)

        val loaded = jdbcChatStore(file).load()
        assertEquals(2, loaded.nodes?.size)
        assertEquals("Сосед", loaded.nodes?.get(100u)?.longName)
        assertEquals("SOC1", loaded.nodes?.get(100u)?.shortName)
        assertEquals(55.75, loaded.nodes?.get(100u)?.latitude)
        assertEquals(37.61, loaded.nodes?.get(100u)?.longitude)
        assertEquals(200, loaded.nodes?.get(100u)?.altitude)
        assertEquals(date, loaded.nodes?.get(100u)?.lastHeard)
        assertEquals("!00000064", loaded.nodes?.get(100u)?.userID)
        assertNull("NULL-позиция", loaded.nodes?.get(200u)?.latitude)
        assertNull("NULL-lastHeard", loaded.nodes?.get(200u)?.lastHeard)

        // save() без nodes — таблицу не трогает
        val a2 = ChatStore.Archive()
        a2.direct[5u] = mutableListOf(message(1u, "x"))
        store.save(a2)
        val loaded2 = jdbcChatStore(file).load()
        assertEquals(2, loaded2.nodes?.size)
        assertEquals(1, loaded2.direct[5u]?.size)
    }

    @Test
    fun testMigrationFallsBackToBackupOnCorruption() {
        // Повреждённый chats.json + валидный .bak → миграция берёт данные из .bak
        val file = File(tempDir.root, "chats.json")
        val backup = File(tempDir.root, "chats.json.bak")
        val dateMillis = 1700000000_000L
        backup.writeText(
            """{"direct": {"7": [{"packetID": 1, "fromNode": 7, "text": "iz .bak", "date": $dateMillis, "isIncoming": true, "status": 1, "channelIndex": 0}]}}"""
        )
        file.writeText("{ это не JSON !!!")

        val loaded = jdbcChatStore(file).load()
        val msgs = loaded.direct[7u]
        assertNotNull("восстановление из .bak", msgs)
        assertEquals(1, msgs?.size)
        assertEquals("iz .bak", msgs?.get(0)?.text)
    }

    @Test
    fun testMigrationSkippedOnBrokenJsonWithoutBackup() {
        // Битый chats.json БЕЗ .bak → миграция не выполняется (мигрировать не
        //чего): флаг не ставится, JSON не переименован (оставлен для ручного
        // восстановления), архив пуст, БД создана. В следующий запуск
        // миграция повторится.
        val file = File(tempDir.root, "chats.json")
        file.writeText("{ broken")

        val loaded = jdbcChatStore(file).load()
        assertEquals(0, loaded.direct.values.sumOf { it.size })
        assertTrue("chats.json сохранён", file.exists())
        assertFalse(".migrated не создан", File(tempDir.root, "chats.json.migrated").exists())
    }

    @Test
    fun testMigrationWithEmptyJsonObject() {
        // Пустой {} JSON → миграция «успешна» (мигрировать нечего): флаг
        // ставится, JSON переименован в .migrated, архив пуст. При рестарте
        // миграция не повторяется (флаг).
        val file = File(tempDir.root, "chats.json")
        file.writeText("{}")

        val loaded = jdbcChatStore(file).load()
        assertEquals(0, loaded.direct.values.sumOf { it.size })
        assertTrue("chats.json переименован в .migrated", File(tempDir.root, "chats.json.migrated").exists())
        assertFalse("оригинал не оставлен", file.exists())

        val again = jdbcChatStore(file).load()
        assertEquals(0, again.direct.values.sumOf { it.size })
    }

    // ---- Глобальный поиск (0.13.0 §4): FTS5 (sqlite-jdbc 3.47 — FTS5 есть) ----

    @Test
    fun testFtsSearchFindsMessages() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(
            message(1u, "привет mesh"), message(2u, "совсем другой текст"))
        archive.channels[0] = mutableListOf(
            ChatMessage(packetID = 3u, fromNode = 9u, text = "канал mesh-сообщение",
                isIncoming = true))
        store.save(archive)

        val hits = store.search("mesh")
        assertTrue(hits.any { it.convKey == "node:7" && it.packetID == 1u })
        assertTrue(hits.any { it.convKey == "chan:0" && it.packetID == 3u })
        assertTrue(store.search("xyzнет").isEmpty())
        // Спецсимволы FTS5 экранируются кавычками — не бросают исключение
        store.search("\"- OR (")
    }

    @Test
    fun testFtsSearchPrefixAndDeleteSync() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(
            message(1u, "привет mesh"), message(2u, "другой"))
        store.save(archive)
        // Префиксное сопоставление: "mesh" находит "mesh-сообщение"-подобные токены
        val archive2 = ChatStore.Archive()
        archive2.direct[7u] = mutableListOf(
            message(1u, "привет mesh-сеть"), message(2u, "другой"))
        store.save(archive2)
        assertTrue(store.search("mesh").any { it.text.contains("mesh-сеть") })
        // Удаление сообщения (полная замена) — FTS синхронизируется триггером
        val archive3 = ChatStore.Archive()
        archive3.direct[7u] = mutableListOf(message(2u, "другой"))
        store.save(archive3)
        assertTrue(store.search("mesh-сеть").isEmpty())
    }

    // ---- Персист телеметрии (0.13.0 §5) ----

    @Test
    fun testTelemetryPersistenceAndRetention() {
        val store = jdbcChatStore(File(tempDir.root, "chats.json"))
        store.addTelemetrySample(ChatStore.TelemetrySample(
            nodeNum = 7u, ts = 1000u, kind = 1, battery = 87u,
            voltage = 4.05, temperature = 21.5, ch1Voltage = 4.1))
        val samples = store.telemetrySamples(7u)
        assertEquals(1, samples.size)
        assertEquals(87u, samples[0].battery)
        assertEquals(4.05, samples[0].voltage!!, 1e-9)
        assertEquals(21.5, samples[0].temperature!!, 1e-9)
        assertEquals(4.1, samples[0].ch1Voltage!!, 1e-9)
        // Ретенция per-node: 600 образцов → свежие 500
        repeat(600) { i ->
            store.addTelemetrySample(ChatStore.TelemetrySample(
                nodeNum = 7u, ts = (2000 + i).toUInt(), kind = 1,
                battery = (i % 100).toUInt()))
        }
        val kept = store.telemetrySamples(7u)
        assertEquals(500, kept.size)
        assertEquals(2599u, kept[0].ts) // свежие первыми
        // Другие ноды не затронуты
        store.addTelemetrySample(ChatStore.TelemetrySample(nodeNum = 8u, ts = 1u, kind = 1))
        assertEquals(1, store.telemetrySamples(8u).size)
    }

    // ---- Конфигурация каналов (0.13.1): имена/роли без PSK ----

    @Test
    fun testChannelInfosRoundTrip() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(message(1u, "привет"))
        archive.channelInfos = mapOf(
            0 to ChannelInfo(index = 0, name = "LongFast", roleRaw = 1),
            1 to ChannelInfo(index = 1, name = "Samara", roleRaw = 2,
                pskSize = 1, psk = byteArrayOf(1)),
        )
        store.save(archive)

        val loaded = jdbcChatStore(file).load()
        val infos = loaded.channelInfos ?: emptyMap()
        assertEquals(2, infos.size)
        assertEquals("LongFast", infos[0]?.name)
        assertEquals(1, infos[0]?.roleRaw)
        assertEquals("Samara", infos[1]?.name)
        // PSK не персистится (0.13.1): пусто + pskKnown=false
        assertEquals(0, infos[1]?.psk?.size)
        assertFalse(infos[1]?.pskKnown ?: true)
        // Для канала с неизвестным PSK предупреждение молчит (без ложного
        // «без шифрования»)
        assertNull(infos[1]?.pskWarning())
    }

    @Test
    fun testChannelInfosNullDoesNotEraseTable() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.channelInfos = mapOf(
            0 to ChannelInfo(index = 0, name = "Samara", roleRaw = 1))
        store.save(archive)
        // save с channelInfos=null (во время дампа/после обрыва) не стирает
        // таблицу — сохранённые записи переживают переподключение
        val archive2 = ChatStore.Archive()
        archive2.direct[7u] = mutableListOf(message(2u, "текст"))
        store.save(archive2)
        val loaded = jdbcChatStore(file).load()
        assertEquals("Samara", loaded.channelInfos?.get(0)?.name)
    }

    @Test
    fun testOfflineSendsPersistence() {
        // 0.15.0 §3: персист офлайн-очереди (схема v6) — round-trip
        // addOfflineSend → load → removeOfflineSends; BLOB (закодированный
        // ToRadio) — побайтовый round-trip (паритет с macOS
        // testChatStoreOfflineSendsPersistence)
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val data1 = byteArrayOf(0x0a, 0x05, 0x08, 0x01, 0x10, 0x02)
        store.addOfflineSend(ChatStore.OfflineSendRecord(
            packetID = 111u, convKind = "node", convID = 12345L, needsAck = true,
            portnum = 1u, data = data1, queueNote = "заметка 1", ts = 1000L))
        store.addOfflineSend(ChatStore.OfflineSendRecord(
            packetID = 222u, convKind = "chan", convID = 2L, needsAck = false,
            portnum = 1u, data = byteArrayOf(0x0a, 0x03, 0x08, 0x02),
            queueNote = "заметка 2", ts = 1001L))
        val loaded = store.load()
        assertEquals(2, loaded.offlineSends.size)
        assertEquals(111u, loaded.offlineSends[0].packetID)
        assertEquals("node", loaded.offlineSends[0].convKind)
        assertEquals(12345L, loaded.offlineSends[0].convID)
        assertTrue(loaded.offlineSends[0].needsAck)
        assertArrayEquals(data1, loaded.offlineSends[0].data)
        assertEquals("заметка 1", loaded.offlineSends[0].queueNote)
        assertEquals("chan", loaded.offlineSends[1].convKind)
        // Удаление сброшенных записей (flushOfflineQueue)
        store.removeOfflineSends(listOf(111u))
        val after = store.load()
        assertEquals(1, after.offlineSends.size)
        assertEquals(222u, after.offlineSends[0].packetID)
    }
}
