package org.meshtastic.meshclient

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.Date

/**
 * Персистентность истории (порт ChatStore.swift):
 * JSON-файл {direct, channels, reactions, unread, nodeFavorites,
 * nodeIgnored, nodeMuted, nodeNotes} в filesDir.
 * org.json — встроен в Android; в JVM-тестах — артефакт org.json:json.
 */
class ChatStore(private val file: File) {

    /** Бэкап chats.json (ROADMAP 1.5): пишется перед каждой записью; load()
        откатывается на него, если основной файл отсутствует/повреждён. */
    private val backupFile: File
        get() = File(file.absoluteFile.parentFile, file.name + ".bak")

    /** Корень основного файла или откат на .bak (ROADMAP 1.5): если основной
        файл отсутствует/повреждён (JSON не парсится) — берём .bak. Иначе
        повреждение означало бы потерю истории. */
    private fun readRoot(): JSONObject? {
        runCatching { file.readText() }.getOrNull()?.let { text ->
            runCatching { JSONObject(text) }.getOrNull()?.let { return it }
        }
        return runCatching { JSONObject(backupFile.readText()) }.getOrNull()
    }

    class Archive {
        val direct = mutableMapOf<UInt, MutableList<ChatMessage>>()
        val channels = mutableMapOf<Int, MutableList<ChatMessage>>()
        val reactions = mutableMapOf<String, MutableList<Reaction>>()
        /** Счётчики непрочитанных ("node:N"/"chan:N" → count) */
        val unread = mutableMapOf<String, Int>()
        /** Настройки нод: избранное / игнорируемые / заглушённые */
        val favorites = mutableSetOf<UInt>()
        val ignored = mutableSetOf<UInt>()
        val muted = mutableSetOf<UInt>()
        /** Заглушённые каналы (индексы): без уведомлений, сообщения
            остаются в истории (порт mutedChannels macOS) */
        val channelMuted = mutableSetOf<Int>()
        /** Настройки алертов нод (Настройки → Алерты): батарея ниже
            порога / нода не слышна N часов (порт macOS) */
        var alertsEnabled = true
        var alertsFavoritesOnly = true
        var batteryAlertThreshold = 20
        var notHeardAlertHours = 24
        /** Переключатели уведомлений «новая нода в сети» и «нода пропала
            (не слышна N часов)» (порт macOS) */
        var notifyAboutNewNodes = true
        var notHeardAlertEnabled = true
        /** Номера нод, замеченные за все сессии (дедупликация алерта
            «нода появилась»): при переподключении база льётся молча —
            шторма уведомлений нет (порт macOS) */
        val knownNodes = mutableSetOf<UInt>()
        /** Локальные заметки нод (номер → текст): метки «чья это нода» */
        val notes = mutableMapOf<UInt, String>()
        /** Ручная (фиксированная) позиция своей ноды: персистится, чтобы
            координаты из настроек переживали перезапуск приложения и
            переподключение (иначе «жёсткая фиксация» терялась) */
        var manualPosition: ManualPosition? = null
        /** Настройка «GPS телефона для своей ноды» (Настройки → Координаты):
            переживает перезапуск, сервис автостартит локатор при включении */
        var phoneGpsEnabled: Boolean = false
        /** Показ позиционных рассылок каналов как сообщений в чатах каналов
            (Настройки → Геопозиции в чатах); по умолчанию выключено */
        var showChannelPositions: Boolean = false
    }

    fun load(): Archive {
        val archive = Archive()
        try {
            val root = readRoot() ?: return archive
            root.optJSONObject("direct")?.let { directObj ->
                for (key in directObj.keys()) {
                    val num = key.toUIntOrNull() ?: continue
                    archive.direct[num] = decodeMessages(directObj.getJSONArray(key))
                }
            }
            root.optJSONObject("channels")?.let { chanObj ->
                for (key in chanObj.keys()) {
                    val idx = key.toIntOrNull() ?: continue
                    archive.channels[idx] = decodeMessages(chanObj.getJSONArray(key))
                }
            }
            root.optJSONObject("reactions")?.let { reactObj ->
                for (key in reactObj.keys()) {
                    archive.reactions[key] = decodeReactions(reactObj.getJSONArray(key))
                }
            }
            root.optJSONObject("unread")?.let { unreadObj ->
                for (key in unreadObj.keys()) {
                    val count = unreadObj.optInt(key, 0)
                    if (count > 0) archive.unread[key] = count
                }
            }
            root.optJSONArray("nodeFavorites")?.let { arr ->
                for (i in 0 until arr.length()) {
                    arr.optLong(i).toString().toUIntOrNull()?.let { archive.favorites.add(it) }
                }
            }
            root.optJSONArray("nodeIgnored")?.let { arr ->
                for (i in 0 until arr.length()) {
                    arr.optLong(i).toString().toUIntOrNull()?.let { archive.ignored.add(it) }
                }
            }
            root.optJSONArray("nodeMuted")?.let { arr ->
                for (i in 0 until arr.length()) {
                    arr.optLong(i).toString().toUIntOrNull()?.let { archive.muted.add(it) }
                }
            }
            root.optJSONArray("channelMuted")?.let { arr ->
                for (i in 0 until arr.length()) {
                    archive.channelMuted.add(arr.optInt(i))
                }
            }
            archive.alertsEnabled = root.optBoolean("alertsEnabled", true)
            archive.alertsFavoritesOnly = root.optBoolean("alertsFavoritesOnly", true)
            archive.batteryAlertThreshold = root.optInt("batteryAlertThreshold", 20)
            archive.notHeardAlertHours = root.optInt("notHeardAlertHours", 24)
            archive.notifyAboutNewNodes = root.optBoolean("notifyAboutNewNodes", true)
            archive.notHeardAlertEnabled = root.optBoolean("notHeardAlertEnabled", true)
            root.optJSONArray("knownNodes")?.let { arr ->
                for (i in 0 until arr.length()) {
                    arr.optLong(i).toString().toUIntOrNull()?.let { archive.knownNodes.add(it) }
                }
            }
            root.optJSONObject("nodeNotes")?.let { notesObj ->
                for (key in notesObj.keys()) {
                    val num = key.toUIntOrNull() ?: continue
                    val text = notesObj.optString(key, "")
                    if (text.isNotEmpty()) archive.notes[num] = text
                }
            }
            root.optJSONObject("manualPosition")?.let { mp ->
                val lat = mp.optDouble("lat", Double.NaN)
                val lon = mp.optDouble("lon", Double.NaN)
                if (!lat.isNaN() && !lon.isNaN()) {
                    val alt = if (mp.has("alt")) mp.optInt("alt") else null
                    archive.manualPosition = ManualPosition(lat, lon, alt)
                }
            }
            archive.phoneGpsEnabled = root.optBoolean("phoneGpsEnabled", false)
            archive.showChannelPositions = root.optBoolean("showChannelPositions", false)
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: load error: ${e.message}")
        }
        return archive
    }

    fun save(archive: Archive) {
        try {
            val root = JSONObject()
            val directObj = JSONObject()
            for ((num, messages) in archive.direct) {
                directObj.put(num.toString(), encodeMessages(messages))
            }
            root.put("direct", directObj)
            val chanObj = JSONObject()
            for ((idx, messages) in archive.channels) {
                chanObj.put(idx.toString(), encodeMessages(messages))
            }
            root.put("channels", chanObj)
            val reactObj = JSONObject()
            for ((key, reactions) in archive.reactions) {
                reactObj.put(key, encodeReactions(reactions))
            }
            root.put("reactions", reactObj)
            if (archive.unread.isNotEmpty()) {
                val unreadObj = JSONObject()
                for ((key, count) in archive.unread) {
                    unreadObj.put(key, count)
                }
                root.put("unread", unreadObj)
            }
            root.put("nodeFavorites", JSONArray(archive.favorites.map { it.toLong() }))
            root.put("nodeIgnored", JSONArray(archive.ignored.map { it.toLong() }))
            root.put("nodeMuted", JSONArray(archive.muted.map { it.toLong() }))
            root.put("channelMuted", JSONArray(archive.channelMuted.map { it.toLong() }))
            root.put("alertsEnabled", archive.alertsEnabled)
            root.put("alertsFavoritesOnly", archive.alertsFavoritesOnly)
            root.put("batteryAlertThreshold", archive.batteryAlertThreshold)
            root.put("notHeardAlertHours", archive.notHeardAlertHours)
            root.put("notifyAboutNewNodes", archive.notifyAboutNewNodes)
            root.put("notHeardAlertEnabled", archive.notHeardAlertEnabled)
            root.put("knownNodes", JSONArray(archive.knownNodes.map { it.toLong() }))
            if (archive.notes.isNotEmpty()) {
                val notesObj = JSONObject()
                for ((num, text) in archive.notes) {
                    notesObj.put(num.toString(), text)
                }
                root.put("nodeNotes", notesObj)
            }
            archive.manualPosition?.let { mp ->
                val mpObj = JSONObject()
                mpObj.put("lat", mp.latitude)
                mpObj.put("lon", mp.longitude)
                mp.altitude?.let { mpObj.put("alt", it) }
                root.put("manualPosition", mpObj)
            }
            if (archive.phoneGpsEnabled) root.put("phoneGpsEnabled", true)
            if (archive.showChannelPositions) root.put("showChannelPositions", true)
            file.parentFile?.mkdirs()
            val json = root.toString()
            // .bak перед записью (ROADMAP 1.5): бэкап предыдущей версии
            if (file.exists()) {
                runCatching { file.copyTo(backupFile, overwrite = true) }
            }
            // Атомарная запись (ROADMAP 1.5): во временный файл, затем замена
            // основного — crash во время записи не повредит chats.json
            // (rename атомарен в пределах одной ФС)
            val tmp = File(file.absoluteFile.parentFile, file.name + ".tmp")
            tmp.writeText(json)
            if (!tmp.renameTo(file)) {
                file.writeText(json)  // фолбэк, если rename недоступен
                tmp.delete()
            }
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: save error: ${e.message}")
        }
    }

    // ---- Кодирование/декодирование ----

    private fun encodeMessages(messages: List<ChatMessage>): JSONArray {
        val arr = JSONArray()
        for (m in messages) {
            val o = JSONObject()
            o.put("packetID", m.packetID.toLong())
            o.put("fromNode", m.fromNode.toLong())
            o.put("text", m.text)
            o.put("date", m.date.time)
            o.put("isIncoming", m.isIncoming)
            o.put("status", m.status.ordinal)
            o.put("channelIndex", m.channelIndex)
            if (m.replyID != null) o.put("replyID", m.replyID!!.toLong())
            // Геопозиция (POSITION_APP): координаты и высота; у обычных
            // сообщений поля отсутствуют — старые файлы читаются как есть
            m.latitude?.let { o.put("lat", it) }
            m.longitude?.let { o.put("lon", it) }
            m.altitude?.let { o.put("alt", it) }
            arr.put(o)
        }
        return arr
    }

    private fun decodeMessages(arr: JSONArray): MutableList<ChatMessage> {
        val list = mutableListOf<ChatMessage>()
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            list.add(
                ChatMessage(
                    packetID = o.getLong("packetID").toUInt(),
                    fromNode = o.getLong("fromNode").toUInt(),
                    text = o.optString("text", ""),
                    date = Date(o.optLong("date", System.currentTimeMillis())),
                    isIncoming = o.optBoolean("isIncoming", true),
                    status = MessageStatus.entries.getOrElse(o.optInt("status", 1)) { MessageStatus.Delivered },
                    channelIndex = o.optInt("channelIndex", 0),
                    replyID = if (o.has("replyID")) o.getLong("replyID").toUInt() else null,
                    latitude = if (o.has("lat")) o.getDouble("lat") else null,
                    longitude = if (o.has("lon")) o.getDouble("lon") else null,
                    altitude = if (o.has("alt")) o.getInt("alt") else null,
                )
            )
        }
        return list
    }

    private fun encodeReactions(reactions: List<Reaction>): JSONArray {
        val arr = JSONArray()
        for (r in reactions) {
            val o = JSONObject()
            o.put("emoji", r.emoji)
            o.put("fromNode", r.fromNode.toLong())
            o.put("packetID", r.packetID.toLong())
            o.put("date", r.date.time)
            o.put("status", r.status.ordinal)
            arr.put(o)
        }
        return arr
    }

    private fun decodeReactions(arr: JSONArray): MutableList<Reaction> {
        val list = mutableListOf<Reaction>()
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            list.add(
                Reaction(
                    emoji = o.optString("emoji", ""),
                    fromNode = o.getLong("fromNode").toUInt(),
                    packetID = o.getLong("packetID").toUInt(),
                    date = Date(o.optLong("date", System.currentTimeMillis())),
                    status = MessageStatus.entries.getOrElse(o.optInt("status", 1)) { MessageStatus.Delivered },
                )
            )
        }
        return list
    }
}
