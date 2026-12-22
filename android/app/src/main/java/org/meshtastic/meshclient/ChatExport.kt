package org.meshtastic.meshclient

import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * Экспорт истории чатов (фича 0.10.0, порт ChatExport.swift): построители
 * трёх форматов (JSON / CSV / HTML) из снапшота переписки.
 *
 * Слой намеренно «чистый»: без UI/Context — логику легко покрыть
 * юнит-тестами и держать паритет с macOS (ChatExport.swift). UI
 * (ChatScreen/SettingsScreen) собирает [Snapshot] из состояния сессии
 * и вызывает построители.
 *
 * Осознанное решение: tapback-реакции НЕ экспортируются. Реакции — это
 * отдельная сущность (свой packetID, своя доставка/статус), завязанная на
 * конкретное сообщение; в выгружаемых форматах они не несут смысла и
 * только усложнили бы схему. Если понадобится — добавим отдельным полем.
 */
object ChatExport {

    /** Имя приложения в шапке экспорта (паритет с macOS) */
    const val APP_NAME = "MeshClient"

    /** Тип чата в экспорте: личный (по номеру узла) или групповой (канал) */
    enum class ChatKind(val raw: String) {
        DIRECT("direct"),
        CHANNEL("channel"),
    }

    /** Формат выгрузки (паритет с macOS ChatExport.Format) */
    enum class Format(val fileExtension: String) {
        JSON("json"),
        CSV("csv"),
        HTML("html"),
    }

    /**
     * Один чат в выгрузке: тип, цель (номер узла / индекс канала),
     * заголовок и сообщения в хронологическом порядке.
     */
    data class Chat(
        val kind: ChatKind,
        val target: Long,
        val title: String,
        val messages: List<ChatMessage>,
    )

    /**
     * Снапшот данных для экспорта. Собирается из состояния сессии;
     * все словари — плоские отображения «ключ → значение».
     */
    data class Snapshot(
        /** Личные чаты: номер узла → сообщения */
        val direct: Map<UInt, List<ChatMessage>> = emptyMap(),
        /** Групповые чаты: индекс канала → сообщения */
        val channels: Map<Int, List<ChatMessage>> = emptyMap(),
        /** Имена нод: номер → displayName (или !hex, если имени нет) */
        val nodeNames: Map<UInt, String> = emptyMap(),
        /** Имена каналов: индекс → имя (или «Канал N», если имени нет) */
        val channelNames: Map<Int, String> = emptyMap(),
        /** Номер своей ноды (для флага `own`) */
        val myNodeNum: UInt = 0u,
    )

    /** Короткий ID ноды вида !a1b2c3d4 (зеркало MeshNode.nodeIDString) */
    fun nodeIDString(num: UInt): String = "!%08x".format(num.toLong())

    /** Имя ноды для экспорта: из снапшота, фолбэк — !hex */
    fun nodeName(snapshot: Snapshot, num: UInt): String =
        snapshot.nodeNames[num] ?: nodeIDString(num)

    /**
     * Развернуть снапшот в упорядоченный список чатов (личные → каналы).
     * Порядок детерминирован: личные по возрастанию номера узла,
     * каналы — по возрастанию индекса (паритет с macOS).
     */
    fun orderedChats(snapshot: Snapshot): List<Chat> {
        val chats = mutableListOf<Chat>()
        for (num in snapshot.direct.keys.sorted()) {
            chats.add(
                Chat(
                    kind = ChatKind.DIRECT,
                    target = num.toLong(),
                    title = nodeName(snapshot, num),
                    messages = snapshot.direct[num] ?: emptyList(),
                )
            )
        }
        for (index in snapshot.channels.keys.sorted()) {
            chats.add(
                Chat(
                    kind = ChatKind.CHANNEL,
                    target = index.toLong(),
                    title = snapshot.channelNames[index] ?: "Канал $index",
                    messages = snapshot.channels[index] ?: emptyList(),
                )
            )
        }
        return chats
    }

    // ---- Форматтеры даты ----

    /** ISO8601 (UTC, с секундами): «2026-12-22T04:31:02Z» — для JSON/CSV
        (паритет с ISO8601DateFormatter Swift) */
    private fun isoFormatter(): SimpleDateFormat =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }

    /** Читаемая дата для HTML-шапки */
    private fun htmlDateFormatter(): SimpleDateFormat =
        SimpleDateFormat("yyyy-MM-dd HH:mm 'UTC'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }

    // ---- Единая точка вызова ----

    /** Собрать байты экспорта в выбранном формате (UTF-8) */
    fun bytes(snapshot: Snapshot, format: Format, version: String, exportedAt: Date): ByteArray =
        when (format) {
            Format.JSON -> toJson(snapshot, version, exportedAt).toByteArray(Charsets.UTF_8)
            Format.CSV -> toCsv(snapshot, version, exportedAt).toByteArray(Charsets.UTF_8)
            Format.HTML -> toHtml(snapshot, version, exportedAt).toByteArray(Charsets.UTF_8)
        }

    // ---- JSON ----

    /** Собрать JSON-экспорт (структура — паритет с macOS ChatExport.json) */
    fun toJson(snapshot: Snapshot, version: String, exportedAt: Date): String {
        val iso = isoFormatter()
        val chatsArray = JSONArray()
        for (chat in orderedChats(snapshot)) {
            val messages = JSONArray()
            for (m in chat.messages) {
                messages.put(jsonObject(m, snapshot, iso))
            }
            val chatObj = JSONObject()
            chatObj.put("kind", chat.kind.raw)
            chatObj.put("target", chat.target)
            chatObj.put("title", chat.title)
            chatObj.put("messages", messages)
            chatsArray.put(chatObj)
        }
        val root = JSONObject()
        root.put("exportedAt", iso.format(exportedAt))
        root.put("app", APP_NAME)
        root.put("version", version)
        root.put("chats", chatsArray)
        return root.toString()
    }

    /** Объект одного сообщения для JSON (опциональные поля добавляются
        только когда они есть) */
    private fun jsonObject(m: ChatMessage, snapshot: Snapshot, iso: SimpleDateFormat): JSONObject {
        val obj = JSONObject()
        obj.put("date", iso.format(m.date))
        obj.put("from", m.fromNode.toLong())
        obj.put("fromName", nodeName(snapshot, m.fromNode))
        obj.put("own", m.fromNode == snapshot.myNodeNum)
        obj.put("text", m.text)
        // Статус — как в macOS (MessageStatus.rawValue: lowercase)
        obj.put("status", m.status.name.lowercase(Locale.US))
        obj.put("channel", m.channelIndex)
        if (m.replyID != null) {
            obj.put("replyTo", m.replyID!!.toLong())
        }
        if (m.latitude != null) {
            obj.put("lat", m.latitude!!)
        }
        if (m.longitude != null) {
            obj.put("lon", m.longitude!!)
        }
        if (m.altitude != null) {
            obj.put("alt", m.altitude!!)
        }
        return obj
    }

    // ---- CSV ----

    /** Собрать CSV-экспорт (RFC 4180): заголовок
     *  `chat,kind,target,date,from,from_name,own,text`, по строке на
     *  сообщение. Разделитель строк — CRLF (RFC 4180) */
    fun toCsv(snapshot: Snapshot, version: String, exportedAt: Date): String {
        val iso = isoFormatter()
        val sb = StringBuilder()
        sb.append("chat,kind,target,date,from,from_name,own,text\r\n")
        for (chat in orderedChats(snapshot)) {
            for (m in chat.messages) {
                val row = listOf(
                    chat.title,
                    chat.kind.raw,
                    chat.target.toString(),
                    iso.format(m.date),
                    m.fromNode.toString(),
                    nodeName(snapshot, m.fromNode),
                    if (m.fromNode == snapshot.myNodeNum) "true" else "false",
                    m.text,
                ).joinToString(",") { csvEscape(it) }
                sb.append(row).append("\r\n")
            }
        }
        return sb.toString()
    }

    /** Экранирование поля CSV по RFC 4180: поле берётся в кавычки, если
        содержит кавычку, запятую или перевод строки; кавычки удваиваются */
    fun csvEscape(field: String): String {
        if (field.contains('"') || field.contains(',') ||
            field.contains('\n') || field.contains('\r')
        ) {
            return "\"" + field.replace("\"", "\"\"") + "\""
        }
        return field
    }

    // ---- HTML ----

    /** Собрать самодостаточную HTML-страницу (inline CSS, без JS): шапка с
     *  датой экспорта, секция на каждый чат, сообщения «пузырями». Все
     *  пользовательские данные экранируются (паритет с macOS) */
    fun toHtml(snapshot: Snapshot, version: String, exportedAt: Date): String {
        val iso = isoFormatter()
        val chats = orderedChats(snapshot)
        val sb = StringBuilder()
        sb.append("<header>\n")
        sb.append("<h1>").append(escape(APP_NAME)).append(" — экспорт истории чатов</h1>\n")
        sb.append("<p class=\"meta\">Экспортировано: ")
            .append(escape(htmlDateFormatter().format(exportedAt)))
            .append(" · версия ").append(escape(version)).append("</p>\n")
        sb.append("</header>\n")

        if (chats.isEmpty()) {
            sb.append("<p class=\"empty\">История пуста — экспортировать нечего.</p>\n")
        }

        for (chat in chats) {
            val kindLabel = if (chat.kind == ChatKind.DIRECT) "личный чат" else "групповой чат"
            sb.append("<section class=\"chat\">\n")
            sb.append("<h2>").append(escape(chat.title))
                .append(" <span class=\"kind\">").append(escape(kindLabel)).append("</span></h2>\n")
            if (chat.messages.isEmpty()) {
                sb.append("<p class=\"empty\">Сообщений нет.</p>\n")
            }
            for (m in chat.messages) {
                val own = m.fromNode == snapshot.myNodeNum
                val bubbleClass = if (own) "msg own" else "msg incoming"
                val fromName = nodeName(snapshot, m.fromNode)
                sb.append("<div class=\"").append(bubbleClass).append("\">\n")
                sb.append("<div class=\"author\">").append(escape(if (own) "Вы" else fromName))
                sb.append(" <span class=\"date\">").append(escape(iso.format(m.date))).append("</span></div>\n")
                sb.append("<div class=\"text\">").append(escape(m.text)).append("</div>\n")
                sb.append("</div>\n")
            }
            sb.append("</section>\n")
        }

        return buildString {
            append("<!DOCTYPE html>\n")
            append("<html lang=\"ru\">\n")
            append("<head>\n")
            append("<meta charset=\"utf-8\">\n")
            append("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n")
            append("<title>").append(escape(APP_NAME)).append(" — экспорт истории чатов</title>\n")
            append("<style>\n")
            append(CSS)
            append("</style>\n")
            append("</head>\n")
            append("<body>\n")
            append(sb)
            append("</body>\n")
            append("</html>\n")
        }
    }

    /** Inline-CSS страницы (паритет с macOS ChatExport.html) */
    private const val CSS = ":root { color-scheme: light dark; }\n" +
        "body { font-family: -apple-system, system-ui, sans-serif; margin: 0; padding: 24px;\n" +
        "       background: #f2f5f7; color: #1c2b3a; }\n" +
        "header h1 { font-size: 22px; margin: 0 0 4px; }\n" +
        ".meta { color: #6b7c8a; font-size: 13px; margin: 0 0 20px; }\n" +
        ".chat { background: #ffffff; border-radius: 12px; padding: 16px 18px; margin-bottom: 18px;\n" +
        "        box-shadow: 0 1px 3px rgba(0,0,0,0.08); }\n" +
        ".chat h2 { font-size: 17px; margin: 0 0 12px; }\n" +
        ".kind { font-size: 12px; font-weight: normal; color: #6b7c8a; margin-left: 8px; }\n" +
        ".msg { border-radius: 10px; padding: 8px 12px; margin: 6px 0; max-width: 78%; }\n" +
        ".msg.incoming { background: #eef2f5; }\n" +
        ".msg.own { background: #d9fdd3; margin-left: auto; }\n" +
        ".author { font-size: 12px; font-weight: 600; margin-bottom: 2px; }\n" +
        ".date { font-weight: normal; color: #6b7c8a; margin-left: 6px; }\n" +
        ".text { font-size: 14px; white-space: pre-wrap; word-break: break-word; }\n" +
        ".empty { color: #6b7c8a; font-size: 14px; }\n" +
        "@media (prefers-color-scheme: dark) {\n" +
        "  body { background: #0f1923; color: #e6edf3; }\n" +
        "  .chat { background: #16202b; }\n" +
        "  .msg.incoming { background: #22303d; }\n" +
        "  .msg.own { background: #0b4a2f; }\n" +
        "}\n"

    /** Экранирование HTML-спецсимволов (защита от XSS/поломки разметки) */
    fun escape(s: String): String = s
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace("\"", "&quot;")
        .replace("'", "&#39;")

    /** «MeshClient-<чат>-YYYY-MM-DD.<ext>» (дата — локальная); заголовок
        санитизируется от разделителей путей и запрещённых символов */
    fun suggestedFilename(chatTitle: String, format: Format, date: Date = Date()): String {
        val df = SimpleDateFormat("yyyy-MM-dd", Locale.US)
        val safe = chatTitle.replace(Regex("""[/\\:*?"<>|\r\n\t]"""), "_").trim()
        val title = safe.ifEmpty { "чат" }
        return "MeshClient-$title-${df.format(date)}.${format.fileExtension}"
    }
}
