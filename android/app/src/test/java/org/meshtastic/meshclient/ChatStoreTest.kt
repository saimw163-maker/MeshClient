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

    private fun message(id: UInt, text: String, date: Date = Date()) = ChatMessage(
        packetID = id, fromNode = 7u, text = text, date = date, isIncoming = false,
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
        // Вторая запись заменяет первую (без накопления/дублей). 0.16.0 §1:
        // запись инкрементальная (INSERT OR REPLACE по msg_key) — фиксированная
        // дата даёт обоим снимкам один ключ сообщения (новая дата — другой
        // msg_key, и OR REPLACE не схлопнул бы строки)
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val date = Date(1700000000_000L)
        val a1 = ChatStore.Archive()
        a1.direct[7u] = mutableListOf(message(1u, "one", date))
        store.save(a1)
        val a2 = ChatStore.Archive()
        a2.direct[7u] = mutableListOf(message(1u, "one", date), message(2u, "two", date))
        store.save(a2)

        val loaded = jdbcChatStore(file).load()
        assertEquals(2, loaded.direct[7u]?.size)   // ровно 2, а не 3 (OR REPLACE)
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
        // Те же экземпляры сообщений (хелпер message() использует Date() —
        // новый экземпляр дал бы другой msg_key)
        val m1 = message(1u, "привет mesh-сеть")
        val m2 = message(2u, "другой")
        val archive = ChatStore.Archive()
        archive.direct[7u] = mutableListOf(m1, m2)
        store.save(archive)
        // Префиксное сопоставление: "mesh" находит "mesh-сообщение"-подобные токены
        assertTrue(store.search("mesh").any { it.text.contains("mesh-сеть") })
        // Удаление сообщения (0.16.0 §1: инкрементальная запись — явное
        // удаление строк) — FTS синхронизируется триггером
        store.deleteMessageRow("node:7", m1)
        assertTrue(store.search("mesh-сеть").isEmpty())
    }

    /// FTS-синхронность после INSERT OR REPLACE (ревью 30.12, P3-покрытие):
    /// REPLACE = delete+insert → ad/ai-триггеры держат external-content
    /// консистентным; поиск находит сообщение после обновления статуса,
    /// дублей нет (зеркало macOS testChatStoreFtsAfterReplace).
    @Test
    fun testFtsAfterReplace() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val date = Date(1700000000_000L)
        var m = ChatMessage(packetID = 301u, fromNode = 6u, text = "mesh-status-update",
            date = date, isIncoming = false, status = MessageStatus.Sending)
        val archive = ChatStore.Archive()
        archive.direct[6u] = mutableListOf(m)
        store.save(archive)
        assertTrue("FTS REPLACE: найдено до обновления статуса",
            store.search("mesh-status-update").any { it.packetID == 301u })

        // Обновление статуса: тот же msg_key → OR REPLACE (delete+insert)
        m = m.copy(status = MessageStatus.Delivered)
        archive.direct[6u] = mutableListOf(m)
        store.save(archive)
        assertTrue("FTS REPLACE: найдено после обновления статуса (триггеры синхронны)",
            store.search("mesh-status-update").any { it.packetID == 301u })
        val reloaded = store.load()
        assertEquals(1, reloaded.direct[6u]?.size)
        assertEquals(MessageStatus.Delivered, reloaded.direct[6u]?.first()?.status)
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

    // ---- Пагинация истории (0.16.0 §1, схема v7) ----
    // Окно load() (historyPageSize на чат), курсорные страницы messagesPage,
    // полная выборка allMessages (экспорт), явные удаления
    // (deleteMessageRow/deleteConversationRows — запись стала инкрементальной:
    // INSERT OR REPLACE по msg_key). Зеркало macOS testChatStoreHistoryPagination.

    @Test
    fun testHistoryPagination() {
        val file = File(tempDir.root, "chats.json")
        val store = jdbcChatStore(file)
        val base = Date(1700000000_000L)
        val pageSize = ChatStore.historyPageSize

        // 125 сообщений в личном чате (больше окна)
        val total = 125
        val msgs = (0 until total).map { i ->
            ChatMessage(packetID = (1000 + i).toUInt(), fromNode = 5u,
                text = "msg-$i", date = Date(base.time + i * 1000L),
                isIncoming = true)
        }
        val archive = ChatStore.Archive()
        archive.direct[5u] = msgs.toMutableList()
        store.save(archive)

        // load(): окно из последних pageSize сообщений + курсор (rowid старой
        // загруженной строки)
        val loaded = store.load()
        val window = loaded.direct[5u] ?: emptyList()
        assertEquals(pageSize, window.size)
        assertEquals("msg-${total - pageSize}", window.first().text)
        assertEquals("msg-${total - 1}", window.last().text)
        assertNotNull("пагинация: курсор есть", loaded.messageCursors["node:5"])

        // Полная выборка (экспорт): не зависит от окна — вся история по
        // возрастанию (0.16.0 §1)
        val all = store.allMessages("node:5")
        assertEquals(total, all.size)
        assertEquals("msg-0", all.first().text)
        assertEquals("msg-${total - 1}", all.last().text)

        // Страницы мозаикой всю историю без дублей и пропусков: страница 1 =
        // msg-25..msg-74 (pageSize шт., hasMore), страница 2 = msg-0..msg-24
        // (остаток, без hasMore), дальше — пусто
        val cursor = loaded.messageCursors["node:5"]!!
        val page1 = store.messagesPage("node:5", cursor)
        assertEquals(pageSize, page1.messages.size)
        assertTrue("пагинация: страница 1 — hasMore", page1.hasMore)
        assertEquals("msg-${total - 2 * pageSize}", page1.messages.first().text)
        assertEquals("msg-${total - pageSize - 1}", page1.messages.last().text)
        val page2 = store.messagesPage("node:5", page1.oldestLoadedID)
        assertEquals(total - 2 * pageSize, page2.messages.size)
        assertFalse("пагинация: последняя страница — без hasMore", page2.hasMore)
        assertEquals("msg-0", page2.messages.first().text)
        val page3 = store.messagesPage("node:5", page2.oldestLoadedID)
        assertTrue("пагинация: за началом — пустая страница", page3.messages.isEmpty())
        assertFalse(page3.hasMore)

        // hasMoreMessages: курсор nil — нет; за началом — нет
        assertTrue("пагинация: hasMoreMessages — есть",
                   store.hasMoreMessages("node:5", cursor))
        assertFalse("пагинация: hasMoreMessages — за началом",
                    store.hasMoreMessages("node:5", page2.oldestLoadedID))
        assertFalse("пагинация: hasMoreMessages — курсор nil",
                    store.hasMoreMessages("node:5", null))

        // INSERT OR REPLACE: обновление статуса — одна строка, без дублей
        val mStatus = ChatMessage(packetID = 555u, fromNode = 8u, text = "статус",
            date = base, isIncoming = false, status = MessageStatus.Sending)
        val aStatus = ChatStore.Archive()
        aStatus.direct[8u] = mutableListOf(mStatus)
        store.save(aStatus)
        mStatus.status = MessageStatus.Delivered
        store.save(aStatus)
        val afterStatus = jdbcChatStore(file).load()
        assertEquals("пагинация: OR REPLACE — без дублей при обновлении статуса",
                     1, afterStatus.direct[8u]?.size)
        assertEquals(MessageStatus.Delivered, afterStatus.direct[8u]?.first()?.status)

        // deleteMessageRow: строка удалена, остальная история цела
        val mDel = ChatMessage(packetID = 999u, fromNode = 7u, text = "удалить",
            date = base, isIncoming = true)
        val aDel = ChatStore.Archive()
        aDel.direct[7u] = mutableListOf(mDel)
        store.save(aDel)
        store.deleteMessageRow("node:7", mDel)
        val afterDelete = jdbcChatStore(file).load()
        assertNull("пагинация: deleteMessageRow — строка удалена", afterDelete.direct[7u])
        assertEquals("пагинация: deleteMessageRow — другие чаты целы",
                     pageSize, afterDelete.direct[5u]?.size)

        // deleteConversationRows: чат целиком, включая сообщения вне окна
        store.deleteConversationRows("node:5")
        val afterClear = jdbcChatStore(file).load()
        assertNull("пагинация: deleteConversationRows — чат исчез (включая вне окна)",
                   afterClear.direct[5u])
        assertEquals("пагинация: deleteConversationRows — другие чаты целы",
                     1, afterClear.direct[8u]?.size)
    }

    /// Миграция v6→v7 на существующей БД: бэкфилл msg_key (формула
    /// «<ключ чата>-fromNode-packetID-dateISO» — та же, что Kotlin msgKey) +
    /// UNIQUE-индекс + схлопывание точных дублей ключа; deleteMessageRow
    /// работает по бэкфилленному ключу. Зеркало macOS
    /// testChatStoreHistoryPaginationMigrationV6toV7.
    @Test
    fun testHistoryPaginationMigrationV6toV7() {
        val file = File(tempDir.root, "chats.json")
        val dbFile = File(file.absoluteFile.parentFile, file.nameWithoutExtension + ".db")

        // БД старой схемы (v6: полная схема до v6 включительно — в messages
        // нет msg_key; есть точный дубль ключа — одна доставка пакета дважды
        // в ту же секунду). Полный DDL (не только messages): Android-шов
        // бросает исключение на отсутствующей таблице (в отличие от macOS —
        // там dbRun глотает ошибку молча), а ретенция heard-events и
        // readArchive обращаются ко всем таблицам v6.
        val raw = JdbcSqlBackend.open(dbFile)
        raw.exec(
            "CREATE TABLE messages (" +
                "id INTEGER PRIMARY KEY AUTOINCREMENT, conv_key TEXT NOT NULL, " +
                "packet_id INTEGER NOT NULL, from_node INTEGER NOT NULL, " +
                "text TEXT NOT NULL, date TEXT NOT NULL, is_incoming INTEGER NOT NULL, " +
                "status TEXT NOT NULL, channel_index INTEGER NOT NULL DEFAULT 0, " +
                "reply_id INTEGER, lat REAL, lon REAL, alt INTEGER)")
        raw.exec("CREATE INDEX idx_messages_conv ON messages(conv_key, id)")
        raw.exec(
            "CREATE TABLE reactions (" +
                "id INTEGER PRIMARY KEY AUTOINCREMENT, conv_key TEXT NOT NULL, " +
                "emoji TEXT NOT NULL, from_node INTEGER NOT NULL, " +
                "packet_id INTEGER NOT NULL, date TEXT NOT NULL, status TEXT NOT NULL)")
        raw.exec("CREATE INDEX idx_reactions_conv ON reactions(conv_key, id)")
        raw.exec("CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        raw.exec(
            "CREATE TABLE node_sets (" +
                "set_name TEXT NOT NULL, node_num INTEGER NOT NULL, " +
                "PRIMARY KEY (set_name, node_num))")
        raw.exec("CREATE TABLE node_notes (node_num INTEGER PRIMARY KEY, note TEXT NOT NULL)")
        raw.exec(
            "CREATE TABLE nodes (" +
                "node_num INTEGER PRIMARY KEY, long_name TEXT NOT NULL DEFAULT '', " +
                "short_name TEXT NOT NULL DEFAULT '', latitude REAL, longitude REAL, " +
                "alt INTEGER, last_heard TEXT)")
        raw.exec(
            "CREATE TABLE telemetry_samples (" +
                "id INTEGER PRIMARY KEY AUTOINCREMENT, node_num INTEGER NOT NULL, " +
                "ts INTEGER NOT NULL, kind INTEGER NOT NULL, battery INTEGER, " +
                "voltage REAL, env_voltage REAL, channel_utilization REAL, " +
                "air_util_tx REAL, uptime_seconds INTEGER, temperature REAL, " +
                "humidity REAL, pressure REAL, gas_resistance REAL, current REAL, " +
                "iaq INTEGER, ch1_voltage REAL, ch1_current REAL, ch2_voltage REAL, " +
                "ch2_current REAL, ch3_voltage REAL, ch3_current REAL)")
        raw.exec("CREATE INDEX idx_telemetry_node ON telemetry_samples(node_num, ts)")
        raw.exec(
            "CREATE TABLE channels (" +
                "idx INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT '', " +
                "role INTEGER NOT NULL DEFAULT 0, uplink INTEGER NOT NULL DEFAULT 1)")
        raw.exec(
            "CREATE TABLE node_heard_events (" +
                "node_num INTEGER NOT NULL, ts INTEGER NOT NULL, " +
                "rssi INTEGER, snr REAL, PRIMARY KEY (node_num, ts))")
        raw.exec("CREATE INDEX idx_heard_ts ON node_heard_events(ts)")
        raw.exec(
            "CREATE TABLE offline_sends (" +
                "id INTEGER PRIMARY KEY AUTOINCREMENT, packet_id INTEGER NOT NULL, " +
                "conv_kind TEXT NOT NULL, conv_id INTEGER NOT NULL, " +
                "needs_ack INTEGER NOT NULL, portnum INTEGER NOT NULL, " +
                "data BLOB NOT NULL, queue_note TEXT NOT NULL DEFAULT '', " +
                "ts INTEGER NOT NULL)")
        raw.exec(
            "INSERT INTO messages (conv_key, packet_id, from_node, text, date, " +
                "is_incoming, status, channel_index) VALUES " +
                "('node:5', 101, 5, 'old-1', '2023-11-14T22:13:20Z', 1, 'delivered', 0), " +
                "('node:5', 102, 5, 'old-2', '2023-11-14T22:13:21Z', 1, 'delivered', 0), " +
                "('node:5', 101, 5, 'old-1-dup', '2023-11-14T22:13:20Z', 1, 'delivered', 0)")
        raw.exec("PRAGMA user_version = 6")
        raw.close()

        // load() мигрирует v6→v7: дубль схлопнут (осталась ранняя строка),
        // msg_key заполнен формулой Kotlin-слоя
        val loaded = jdbcChatStore(file).load()
        assertEquals("миграция v7: дубль ключа схлопнут",
                     2, loaded.direct[5u]?.size)
        assertEquals("миграция v7: осталась ранняя строка дубля",
                     "old-1", loaded.direct[5u]?.get(0)?.text)
        assertNotNull("миграция v7: курсор окна", loaded.messageCursors["node:5"])

        // deleteMessageRow по бэкфилленному ключу (формула совпала)
        val m1 = ChatMessage(packetID = 101u, fromNode = 5u, text = "old-1",
            date = Date(1700000000_000L), isIncoming = true)
        val store = jdbcChatStore(file)
        store.deleteMessageRow("node:5", m1)
        val after = jdbcChatStore(file).load()
        assertEquals("миграция v7: deleteMessageRow по бэкфилленному ключу",
                     1, after.direct[5u]?.size)
        assertEquals("old-2", after.direct[5u]?.get(0)?.text)
    }
}
