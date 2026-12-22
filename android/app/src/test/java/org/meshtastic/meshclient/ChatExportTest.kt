package org.meshtastic.meshclient

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Date
import java.util.TimeZone

/** Экспорт истории чатов (порт тестов «Экспорт истории чатов» MeshCTests):
    структура JSON, экранирование CSV/HTML, пустой ввод, own/входящие,
    geoposition и !hex-фолбэк имён нод. */
class ChatExportTest {

    // ---- Фикстуры ----

    private val myNode: UInt = 0x12345678u
    private val peerNode: UInt = 0xAABBCCDDu
    private val unknownNode: UInt = 0x11223344u
    // Фиксированная дата для детерминированного вывода (2023-11-14T22:13:20Z)
    private val testDate = Date(1_700_000_000_000L)

    private fun msg(
        from: UInt,
        text: String,
        isIncoming: Boolean = from != myNode,
        status: MessageStatus = MessageStatus.Delivered,
        channelIndex: Int = 0,
        replyID: UInt? = null,
        lat: Double? = null,
        lon: Double? = null,
        alt: Int? = null,
    ) = ChatMessage(
        packetID = 7u,
        fromNode = from,
        text = text,
        date = testDate,
        isIncoming = isIncoming,
        status = status,
        channelIndex = channelIndex,
        replyID = replyID,
        latitude = lat,
        longitude = lon,
        altitude = alt,
    )

    /** Снапшот: 2 личных чата (один с именем, один без — фолбэк !hex) и
        2 канала (один именованный, один — «Канал 2»); есть геопозиция и ответ */
    private fun snapshot() = ChatExport.Snapshot(
        direct = mapOf(
            peerNode to listOf(
                msg(peerNode, "Привет, \"mesh\"!"),
                msg(myNode, "Ответ, с запятой", replyID = 7u),
                msg(peerNode, "📍 55.75234, 37.61567 · 120 м", lat = 55.75234, lon = 37.61567, alt = 120),
            ),
            unknownNode to listOf(msg(unknownNode, "строка")),
        ),
        channels = mapOf(
            0 to listOf(msg(myNode, "канальный текст")),
            2 to listOf(msg(peerNode, "в канал 2", channelIndex = 2)),
        ),
        nodeNames = mapOf(myNode to "Я", peerNode to "Алиса"),
        channelNames = mapOf(0 to "LongFast"),
        myNodeNum = myNode,
    )

    // ---- Тесты ----

    @Test
    fun testNodeIDStringHexFallback() {
        // Короткий ID ноды вида !a1b2c3d4 (8 hex-цифр, с ведущими нулями)
        assertEquals("!11223344", ChatExport.nodeIDString(0x11223344u))
        assertEquals("!00000005", ChatExport.nodeIDString(5u))
        // Имя ноды из снапшота, фолбэк — !hex
        val snap = snapshot()
        assertEquals("Алиса", ChatExport.nodeName(snap, peerNode))
        assertEquals("!11223344", ChatExport.nodeName(snap, unknownNode))
    }

    @Test
    fun testOrderedChatsSortAndTitles() {
        val chats = ChatExport.orderedChats(snapshot())
        // Порядок: личные (по возрастанию номера узла) → каналы (по индексу)
        assertEquals(4, chats.size)
        // Личные: 0x11223344 < 0xAABBCCDD → unknownNode первым
        assertEquals(ChatExport.ChatKind.DIRECT, chats[0].kind)
        assertEquals(unknownNode.toLong(), chats[0].target)
        assertEquals("!11223344", chats[0].title) // фолбэк !hex для имени ноды
        assertEquals("Алиса", chats[1].title)
        // Каналы: именованный и «Канал N»
        assertEquals(ChatExport.ChatKind.CHANNEL, chats[2].kind)
        assertEquals("LongFast", chats[2].title)
        assertEquals("Канал 2", chats[3].title) // фолбэк «Канал N»
    }

    @Test
    fun testJsonStructure() {
        val json = JSONObject(ChatExport.toJson(snapshot(), "0.10.0", testDate))
        assertEquals("MeshClient", json.getString("app"))
        assertEquals("0.10.0", json.getString("version"))
        assertEquals("2023-11-14T22:13:20Z", json.getString("exportedAt"))

        val chats = json.getJSONArray("chats")
        assertEquals(4, chats.length())

        // chats[0] — нода без имени: title/fromName → !hex, входящее own=false
        val c0 = chats.getJSONObject(0)
        assertEquals("direct", c0.getString("kind"))
        assertEquals(unknownNode.toLong(), c0.getLong("target"))
        assertEquals("!11223344", c0.getString("title"))
        val m0 = c0.getJSONArray("messages").getJSONObject(0)
        assertEquals("!11223344", m0.getString("fromName"))
        assertFalse(m0.getBoolean("own"))
        assertEquals("delivered", m0.getString("status"))
        assertFalse("у обычного сообщения нет replyTo", m0.has("replyTo"))

        // chats[1] — «Алиса»: своё сообщение с ответом + геопозиция
        val c1 = chats.getJSONObject(1)
        assertEquals("Алиса", c1.getString("title"))
        val msgs = c1.getJSONArray("messages")
        assertEquals(3, msgs.length())
        assertFalse(msgs.getJSONObject(0).getBoolean("own")) // сообщение Алисы
        val own = msgs.getJSONObject(1)
        assertTrue(own.getBoolean("own"))
        assertEquals("Я", own.getString("fromName"))
        assertEquals(7L, own.getLong("replyTo"))
        // Геопозиция (POSITION_APP): lat/lon/alt присутствуют
        val geo = msgs.getJSONObject(2)
        assertEquals(55.75234, geo.getDouble("lat"), 1e-9)
        assertEquals(37.61567, geo.getDouble("lon"), 1e-9)
        assertEquals(120, geo.getInt("alt"))
    }

    @Test
    fun testCsvEscaping() {
        val snap = ChatExport.Snapshot(
            direct = mapOf(
                peerNode to listOf(
                    msg(peerNode, "он сказал \"да\", и\nперенос строки"),
                    msg(myNode, "Простой"),
                ),
            ),
            nodeNames = mapOf(peerNode to "Алиса", myNode to "Я"),
            myNodeNum = myNode,
        )
        val csv = ChatExport.toCsv(snap, "t", testDate)
        val lines = csv.split("\r\n")
        // Заголовок (RFC 4180)
        assertEquals("chat,kind,target,date,from,from_name,own,text", lines[0])
        // Поле с кавычками/запятыми/переводом строки — в кавычках, кавычки удвоены
        assertTrue(
            "CSV: экранирование кавычек/запятых/newline",
            csv.contains("\"он сказал \"\"да\"\", и\nперенос строки\""),
        )
        // Обычные поля — без кавычек; own = true/false
        assertTrue(csv.contains(",Алиса,false,"))
        assertTrue(csv.contains(",Я,true,Простой"))
        // Прямая проверка csvEscape
        assertEquals("\"a,b\"", ChatExport.csvEscape("a,b"))
        assertEquals("\"a\"\"b\"", ChatExport.csvEscape("a\"b"))
        assertEquals("\"a\nb\"", ChatExport.csvEscape("a\nb"))
        assertEquals("простой", ChatExport.csvEscape("простой"))
    }

    @Test
    fun testHtmlEscaping() {
        val snap = ChatExport.Snapshot(
            direct = mapOf(peerNode to listOf(msg(peerNode, "<script>alert(\"x\")</script> & 'кавычка'"))),
            nodeNames = mapOf(peerNode to "Алиса"),
            myNodeNum = myNode,
        )
        val html = ChatExport.toHtml(snap, "0.10.0", testDate)
        // HTML-спецсимволы экранированы — сырых <script> в выводе нет
        assertFalse(html.contains("<script>"))
        assertTrue(html.contains("&lt;script&gt;"))
        assertTrue(html.contains("&amp;"))
        assertTrue(html.contains("&quot;"))
        assertTrue(html.contains("&#39;"))
        // Заголовок чата и шапка экспорта присутствуют
        assertTrue(html.contains("Алиса"))
        assertTrue(html.contains("Экспортировано:"))
        assertTrue(html.contains("0.10.0"))
    }

    @Test
    fun testEmptyHistory() {
        val empty = ChatExport.Snapshot()
        // JSON: chats — пустой массив
        val json = JSONObject(ChatExport.toJson(empty, "t", testDate))
        assertEquals(0, json.getJSONArray("chats").length())
        // CSV: только заголовок
        val csv = ChatExport.toCsv(empty, "t", testDate)
        assertEquals("chat,kind,target,date,from,from_name,own,text\r\n", csv)
        // HTML: пометка о пустой истории
        val html = ChatExport.toHtml(empty, "t", testDate)
        assertTrue(html.contains("История пуста"))
    }

    @Test
    fun testSuggestedFilename() {
        // «MeshClient-<чат>-YYYY-MM-DD.<ext>»; дата — локальная, но формат фиксирован
        val name = ChatExport.suggestedFilename("Алиса", ChatExport.Format.JSON, testDate)
        assertTrue(name.startsWith("MeshClient-Алиса-"))
        assertTrue(name.endsWith(".json"))
        // Разделители путей и запрещённые символы санитизируются
        val bad = ChatExport.suggestedFilename("a/b\\c:d", ChatExport.Format.CSV, testDate)
        assertFalse(bad.contains("/"))
        assertFalse(bad.contains("\\"))
        assertFalse(bad.contains(":"))
        assertTrue(bad.endsWith(".csv"))
    }
}
