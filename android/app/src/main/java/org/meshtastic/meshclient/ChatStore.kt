package org.meshtastic.meshclient

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Даунсемплинг heard-events: ≤1 события на ноду за интервал (сек). Общая
 * константа ChatStore (справочник/ретенция) и MeshSession (кэш даунсемплинга
 * recordHeardEvent) — паритет с macOS ChatStore.heardEventIntervalSec.
 */
internal const val HEARD_EVENT_INTERVAL_SEC = 600

/** Ретенция heard-events (30 дней) — очистка в ensureSchema (раз на
 *  экземпляр); используется и тестами. */
internal const val HEARD_RETENTION_SEC = 30 * 86400

/**
 * Персистентность истории чатов (порт ChatStore.swift) — бэкенд SQLite
 * (ROADMAP 1.0.0 п.2, этап A3, инкремент 2 — Android).
 *
 * Замена chats.json: crash-safe транзакционные записи (SqlBackend.transaction),
 * индексированная выборка (схема под пагинацию истории), одноразовая миграция
 * chats.json → SQLite (chats.db рядом с chats.json; успех → JSON переименовывается
 * в .migrated — резерв сохранён, не удалён).
 *
 * Публичный API сохранён (ChatStore(file) / load() / save(archive)) —
 * MeshtasticService и тесты не замечают смены бэкенда. SQL-логика написана
 * против шва SqlBackend: в проде — Android framework SQLite
 * (openAndroidSqlBackend), в JVM-юнит-тестах — sqlite-jdbc (JdbcSqlBackend,
 * test source set). Схема / conv_key / миграция — зеркало macOS ChatStore 1:1.
 */
class ChatStore(
    file: File,
    backendFactory: ((File) -> SqlBackend)? = null,
    encryption: StoreEncryption = defaultEncryption,
) {

    private val file: File = file
    private val dbFile: File =
        File(file.absoluteFile.parentFile, file.nameWithoutExtension + ".db")

    /** Бэкенд открывается при первом обращении (ленивое открытие):
        конструктор ChatStore в onCreate сервиса не должен делать файловый
        I/O в main-потоке — старт сервиса (открытие + схема + миграции +
        load) вынесен на отдельный поток (ROADMAP техдолг: «load() при
        старте вне main-потока»). Тесты передают фабрику JdbcSqlBackend —
        она открывается на ПОДГОТОВЛЕННОМ пути (после prepareDbFile:
        рабочий файл в режимах шифрования), для них I/O при конструировании
        не было и нет. */
    private val injectedFactory: ((File) -> SqlBackend)? = backendFactory
    @Volatile
    private var backendRef: SqlBackend? = null

    /** Путь открытого SQLite: в режимах шифрования — рабочий файл
        (dbFile.work, открытый на время работы приложения), в None — сам
        dbFile (поведение как до D2). Устанавливает prepareDbFile. */
    @Volatile
    private var dbPath: File? = null
    private val backend: SqlBackend
        get() = backendRef ?: synchronized(this) {
            backendRef ?: run {
                val path = dbPath ?: dbFile
                (injectedFactory?.invoke(path) ?: openAndroidSqlBackend(path))
                    .also { backendRef = it }
            }
        }

    /** Режим шифрования at rest (долг D2; дефолт — companion) */
    private val storeEncryption: StoreEncryption = encryption
    /** Активный шир (None/fail-open — null; синхронизации no-op) */
    private var activeCipher: DbCipher? = null
    /** Шифрование активно: синхронизации контейнера разрешены */
    private var encryptionActive = false
    /** Новая БД: контейнер синхронизировать после установки схемы */
    private var pendingFirstSync = false

    /** Рабочий открытый SQLite (chats.db.work) — в режимах шифрования */
    private val workFile: File
        get() = File(dbFile.absoluteFile.parentFile, dbFile.name + ".work")

    // ---- Дебаунс записи (ROADMAP техдолг, ревью 0.11.0 finding 4; паритет
    // с macOS ChatStore: serial-очередь + debounce 0.6 с) ----
    // Горячий путь (MeshSession.persist на каждое сообщение/ACK/реакцию)
    // строит полный снимок Archive и вызывает scheduleSave: записи пакетуются
    // в ОДИН демон-поток chatstore-write с ограниченным окном от первого
    // события всплеска (непрерывный поток сообщений не голодает записью);
    // main-поток разгружен от полной DELETE+re-истории на событие. Явный
    // save() остаётся синхронным (тесты, разовые операции).
    private val writeScheduler: ScheduledExecutorService =
        Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "chatstore-write").apply { isDaemon = true }
        }

    /** Последний снимок scheduleSave (заменяется каждым событием всплеска). */
    private var pendingArchive: Archive? = null
    private var pendingTask: ScheduledFuture<*>? = null

    /** close() вызван: scheduleSave молча отбрасывает (БД закрыта). */
    @Volatile
    private var closed = false

    /** chats.json — источник миграции (после миграции переименован в .migrated). */
    private val backupFile: File
        get() = File(file.absoluteFile.parentFile, file.name + ".bak")

    private val migratedFile: File
        get() = File(file.absoluteFile.parentFile, file.name + ".migrated")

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
        /** Заглушённые каналы (индексы) */
        val channelMuted = mutableSetOf<Int>()
        /** Настройки алертов нод (Настройки → Алерты) */
        var alertsEnabled = true
        var alertsFavoritesOnly = true
        var batteryAlertThreshold = 20
        var notHeardAlertHours = 24
        /** Переключатели уведомлений «новая нода» / «нода пропала» */
        var notifyAboutNewNodes = true
        var notHeardAlertEnabled = true
        /** Номера нод, замеченные за все сессии (дедупликация алерта) */
        val knownNodes = mutableSetOf<UInt>()
        /** Локальные заметки нод (номер → текст) */
        val notes = mutableMapOf<UInt, String>()
        /** Ручная (фиксированная) позиция своей ноды */
        var manualPosition: ManualPosition? = null
        /** Настройка «GPS телефона для своей ноды» (порт Android-only) */
        var phoneGpsEnabled: Boolean = false
        /** Показ позиционных рассылок каналов как сообщений в чатах каналов */
        var showChannelPositions: Boolean = false
        /** Снимок нод (имена/позиции/lastHeard) для таблицы nodes; null —
            при save() таблицу nodes не трогать (паритет с macOS save(nodes: nil)) */
        var nodes: Map<UInt, MeshNode>? = null
        /** Конфигурация каналов (idx → ChannelInfo; имена/роли/uplink — БЕЗ
         *  PSK, 0.13.1) для таблицы channels; null — при save() таблицу
         *  channels не трогать (порт macOS save(channelInfos: nil)). Сессия
         *  передаёт только при configReady */
        var channelInfos: Map<Int, ChannelInfo>? = null
        /** Офлайн-очередь отправки (0.15.0 §3, схема v6): сообщения,
         *  отправленные в офлайне, переживают рестарт приложения — сессия
         *  восстанавливает очередь при init и сбрасывает при подключении */
        val offlineSends = mutableListOf<OfflineSendRecord>()
        /** Пагинация истории (0.16.0 §1, схема v7): для каждого чата с
         *  сообщениями — rowid самой старой загруженной строки (окно load());
         *  сессия использует как курсор «загрузить более старые»
         *  (messagesPage) */
        val messageCursors = mutableMapOf<String, Long>()
    }

    // ---- Даты: ISO8601 UTC (зеркало macOS; старый JSON хранил epoch millis) ----

    private fun dateToStr(d: Date): String {
        val f = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        f.timeZone = TimeZone.getTimeZone("UTC")
        return f.format(d)
    }

    private fun strToDate(s: String?): Date {
        if (s.isNullOrEmpty()) return Date()
        return try {
            val f = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
            f.timeZone = TimeZone.getTimeZone("UTC")
            f.parse(s) ?: Date()
        } catch (e: Exception) {
            Date()
        }
    }

    // ---- Схема (зеркало macOS ChatStore) ----

    /** Флаг установки схемы: DDL выполняется один раз на экземпляр ChatStore,
     *  а не на каждый save() — persist() идёт на каждое сообщение/ACK, и
     *  повторный парсинг ~8 DDL + представлений каждый раз — лишняя работа
     *  в main-потоке (ревью 0.11.0, finding 4). */
    private var schemaInstalled = false

    // Версии схемы (PRAGMA user_version; ревью 0.11.0, finding 5) — якорь
    // для будущих ALTER TABLE-миграций; ступени ставит migrateIfNeeded:
    // v2 — FTS5-глобальный поиск (0.13.0 §4); v3 — персист телеметрии
    // (0.13.0 §5); v4 — конфигурация каналов без PSK (0.13.1);
    // v5 — heard-events: время ↔ активность видимых нод;
    // v6 — персист офлайн-очереди отправки (0.15.0 §3);
    // v7 — пагинация истории (0.16.0 §1): messages.msg_key.

    private fun ensureSchema(): Boolean {
        if (schemaInstalled) return true
        // Шифрование at rest (долг D2): подготовить файл (дешифровка/
        // миграция/новый) до первого SQLite-оператора. Ошибка — false:
        // БД не открыта, load() ставит loadFailed (защита от потери данных)
        if (!prepareDbFile()) return false
        backend.exec(
            "CREATE TABLE IF NOT EXISTS messages (" +
                "id INTEGER PRIMARY KEY AUTOINCREMENT, conv_key TEXT NOT NULL, " +
                "packet_id INTEGER NOT NULL, from_node INTEGER NOT NULL, " +
                "text TEXT NOT NULL, date TEXT NOT NULL, is_incoming INTEGER NOT NULL, " +
                "status TEXT NOT NULL, channel_index INTEGER NOT NULL DEFAULT 0, " +
                "reply_id INTEGER, lat REAL, lon REAL, alt INTEGER)")
        backend.exec("CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conv_key, id)")
        backend.exec(
            "CREATE TABLE IF NOT EXISTS reactions (" +
                "id INTEGER PRIMARY KEY AUTOINCREMENT, conv_key TEXT NOT NULL, " +
                "emoji TEXT NOT NULL, from_node INTEGER NOT NULL, " +
                "packet_id INTEGER NOT NULL, date TEXT NOT NULL, status TEXT NOT NULL)")
        backend.exec("CREATE INDEX IF NOT EXISTS idx_reactions_conv ON reactions(conv_key, id)")
        backend.exec("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        backend.exec(
            "CREATE TABLE IF NOT EXISTS node_sets (" +
                "set_name TEXT NOT NULL, node_num INTEGER NOT NULL, " +
                "PRIMARY KEY (set_name, node_num))")
        backend.exec(
            "CREATE TABLE IF NOT EXISTS node_notes (node_num INTEGER PRIMARY KEY, note TEXT NOT NULL)")
        // Ноды: последние известные имена и геопозиции (персистятся между
        // сессиями; дамп node_info при подключении обновляет — порт macOS)
        backend.exec(
            "CREATE TABLE IF NOT EXISTS nodes (" +
                "node_num INTEGER PRIMARY KEY, long_name TEXT NOT NULL DEFAULT '', " +
                "short_name TEXT NOT NULL DEFAULT '', latitude REAL, longitude REAL, " +
                "alt INTEGER, last_heard TEXT)")
        installSchemaDocs()
        migrateIfNeeded()
        // Новая зашифрованная БД: контейнер — сразу (и до первого сообщения)
        if (pendingFirstSync) {
            pendingFirstSync = false
            syncContainer()
        }
        schemaInstalled = true
        return true
    }

    /**
     * Подготовка файла БД перед открытием (шифрование at rest, долг D2;
     * паритет с macOS ChatStore.prepareDBFile):
     * - None — открываем dbFile как раньше (чистый SQLite, поведение до D2);
     * - контейнер MCHDBE1 есть — дешифруем в рабочий файл (атомарно);
     * - открытый legacy-файл — миграция: контейнер (с верификацией) вместо
     *   открытого файла, открытые байты в рабочий файл; сбой шифра/ключа —
     *   fail-open (открытый файл как раньше; синхронизации отключены,
     *   миграция повторится при следующем запуске);
     * - файла нет — новая БД: рабочий файл создаст SQLite, контейнер
     *   синхронизируется после установки схемы (pendingFirstSync).
     * Ошибка дешифровки/нераспознанный файл — false: БД не открыта,
     * load() ставит loadFailed (защита от потери данных — save пропускается).
     */
    private fun prepareDbFile(): Boolean {
        if (dbPath != null) return true // уже подготовлено (идемпотентно)
        val cipher: DbCipher = when (val enc = storeEncryption) {
            is StoreEncryption.KeyStore -> AndroidKeyStoreDbCipher()
            is StoreEncryption.Cipher -> enc.cipher
            is StoreEncryption.None -> {
                dbPath = dbFile
                return true
            }
        }
        activeCipher = cipher
        encryptionActive = true
        if (dbFile.exists()) {
            val data = try {
                dbFile.readBytes()
            } catch (e: Exception) {
                Diagnostics.log("ChatStore: файл БД не читается — ${e.message}")
                return false
            }
            when {
                DbContainer.isContainer(data) -> {
                    return try {
                        val plain = cipher.decrypt(data)
                        workFile.writeAtomicBytes(plain)
                        dbPath = workFile
                        true
                    } catch (e: Exception) {
                        Diagnostics.log("ChatStore: дешифровка БД не удалась — ${e.message} (данные на диске целы; запись пропускается до починки)")
                        false
                    }
                }
                DbContainer.isPlaintextSqlite(data) -> {
                    return try {
                        val container = cipher.encrypt(data)
                        // Верификация миграции: дешифровка контейнера == открытые байты
                        if (!cipher.decrypt(container).contentEquals(data)) {
                            throw DbCipherException("верификация миграции не прошла")
                        }
                        dbFile.writeAtomicBytes(container)
                        workFile.writeAtomicBytes(data)
                        dbPath = workFile
                        Diagnostics.log("ChatStore: открытая БД мигрирована в зашифрованный контейнер ${dbFile.name}")
                        true
                    } catch (e: Exception) {
                        // Fail-open: открытый файл как раньше; синхронизации
                        // отключены (открытый файл не шифруем на месте);
                        // миграция — при следующем запуске
                        Diagnostics.log("ChatStore: миграция на шифрование не удалась — ${e.message}; работаем открытым файлом до починки")
                        encryptionActive = false
                        activeCipher = null
                        dbPath = dbFile
                        true
                    }
                }
                else -> {
                    Diagnostics.log("ChatStore: файл БД не распознан (ни контейнер MCHDBE1, ни открытый SQLite) — БД не открыта")
                    false
                }
            }
        }
        // Файла нет — новая БД (рабочий файл создаст SQLite)
        dbPath = workFile
        pendingFirstSync = true
        return true
    }

    /**
     * Синхронизация рабочего файла в персистентный контейнер (долг D2;
     * паритет с macOS syncContainerLocked): после каждой точки записи
     * (полная замена истории, телеметрия, heard-events, закрытие).
     * Best-effort: ошибка — лог (контейнер отстаёт; открытый рабочий файл
     * и память сессии — источник истины, данные не теряются). В None/
     * fail-open-режиме — no-op.
     */
    private fun syncContainer() {
        if (!encryptionActive) return
        val cipher = activeCipher ?: return
        val openPath = dbPath ?: return
        try {
            val plain = openPath.readBytes()
            val container = cipher.encrypt(plain)
            dbFile.writeAtomicBytes(container)
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: синхронизация контейнера не удалась — ${e.message}")
        }
    }

    /** FTS5 доступна (проба при каждом старте: minSdk 26 — на Android 8.0
     *  FTS5 может не быть; недоступна — глобальный поиск на LIKE). */
    private var ftsAvailable = false

    private fun readUserVersion(): Int {
        var v = 0
        try {
            backend.query("PRAGMA user_version", emptyList()) { row ->
                v = (row[0] as? Long)?.toInt() ?: (row[0] as? Int)?.toInt() ?: 0
            }
        } catch (_: Exception) {
            v = 0
        }
        return v
    }

    /** Инкрементальные миграции v1→v2 (FTS5, 0.13.0 §4), v2→v3 (телеметрия,
     *  0.13.0 §5) — зеркало macOS ChatStore.migrateIfNeeded. Идемпотентно:
     *  DDL — IF NOT EXISTS; rebuild FTS защищён версией (на больших БД
     *  дорогой — только при реальном переходе v1→v2). */
    private fun migrateIfNeeded() {
        // Проба FTS5 при каждом старте (доступность статична для устройства)
        ftsAvailable = try {
            backend.exec("CREATE VIRTUAL TABLE temp.fts5_probe USING fts5(x)")
            backend.exec("DROP TABLE temp.fts5_probe")
            true
        } catch (_: Exception) {
            Diagnostics.log("ChatStore: FTS5 недоступна — глобальный поиск на LIKE")
            false
        }
        if (readUserVersion() < 2 && ftsAvailable) {
            backend.exec(
                "CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(" +
                    "text, conv_key UNINDEXED, packet_id UNINDEXED, " +
                    "content='messages', content_rowid='id')")
            // Триггеры: запись — полная замена DELETE+INSERT (UPDATE текста нет)
            backend.exec(
                "CREATE TRIGGER IF NOT EXISTS messages_fts_ai AFTER INSERT ON messages BEGIN " +
                    "INSERT INTO messages_fts(rowid, text, conv_key, packet_id) " +
                    "VALUES (new.id, new.text, new.conv_key, new.packet_id); END")
            backend.exec(
                "CREATE TRIGGER IF NOT EXISTS messages_fts_ad AFTER DELETE ON messages BEGIN " +
                    "INSERT INTO messages_fts(messages_fts, rowid, text, conv_key, packet_id) " +
                    "VALUES ('delete', old.id, old.text, old.conv_key, old.packet_id); END")
            // Наполнение существующих БД (свежая — пустая, rebuild no-op)
            backend.exec("INSERT INTO messages_fts(messages_fts) VALUES ('rebuild')")
        }
        if (readUserVersion() < 3) {
            backend.exec(
                "CREATE TABLE IF NOT EXISTS telemetry_samples (" +
                    "id INTEGER PRIMARY KEY AUTOINCREMENT, " +
                    "node_num INTEGER NOT NULL, ts INTEGER NOT NULL, kind INTEGER NOT NULL, " +
                    "battery INTEGER, voltage REAL, env_voltage REAL, " +
                    "channel_utilization REAL, air_util_tx REAL, uptime_seconds INTEGER, " +
                    "temperature REAL, humidity REAL, pressure REAL, " +
                    "gas_resistance REAL, current REAL, iaq INTEGER, " +
                    "ch1_voltage REAL, ch1_current REAL, ch2_voltage REAL, " +
                    "ch2_current REAL, ch3_voltage REAL, ch3_current REAL)")
            backend.exec(
                "CREATE INDEX IF NOT EXISTS idx_telemetry_node ON telemetry_samples(node_num, ts)")
            // Версия ступени: каждая миграция ставит свою
            // версию — иначе следующий блок (< 4) пропустился бы и таблица
            // channels не создалась бы (баг 25.12: 13 падений ChatStoreTest)
            backend.exec("PRAGMA user_version = 3")
        }
        if (readUserVersion() < 4) {
            // Конфигурация каналов без PSK (0.13.1): имена/роли для списка
            // каналов до подключения (паттерн таблицы nodes, 0.11.0)
            backend.exec(
                "CREATE TABLE IF NOT EXISTS channels (" +
                    "idx INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT '', " +
                    "role INTEGER NOT NULL DEFAULT 0, uplink INTEGER NOT NULL DEFAULT 1)")
            backend.exec("PRAGMA user_version = 4")
        }
        if (readUserVersion() < 5) {
            // heard-events: время ↔ активность видимых нод (снимок
            // last_heard историю не хранит; сырые rx-события не персистятся).
            // Даунсемплинг ≤1 события на ноду в 10 мин (кэш сессии),
            // ретенция 30 дней. rssi/snr — зарезервированы (NULL пока).
            backend.exec(
                "CREATE TABLE IF NOT EXISTS node_heard_events (" +
                    "node_num INTEGER NOT NULL, ts INTEGER NOT NULL, " +
                    "rssi INTEGER, snr REAL, PRIMARY KEY (node_num, ts))")
            backend.exec("CREATE INDEX IF NOT EXISTS idx_heard_ts ON node_heard_events(ts)")
            backend.exec("PRAGMA user_version = 5")
        }
        if (readUserVersion() < 6) {
            // Офлайн-очередь отправки (0.15.0 §3): сообщения, отправленные
            // в офлайне, переживают рестарт приложения — сессия восстанавливает
            // очередь при init (Archive.offlineSends) и сбрасывает при
            // подключении. data — закодированный ToRadio целиком (BLOB);
            // conv_kind/conv_id — цель восстановления («node»/nodeNum —
            // личный текст, «chan»/индекс канала — broadcast канала)
            backend.exec(
                "CREATE TABLE IF NOT EXISTS offline_sends (" +
                    "id INTEGER PRIMARY KEY AUTOINCREMENT, packet_id INTEGER NOT NULL, " +
                    "conv_kind TEXT NOT NULL, conv_id INTEGER NOT NULL, " +
                    "needs_ack INTEGER NOT NULL, portnum INTEGER NOT NULL, " +
                    "data BLOB NOT NULL, queue_note TEXT NOT NULL DEFAULT '', " +
                    "ts INTEGER NOT NULL)")
            backend.exec("PRAGMA user_version = 6")
        }
        if (readUserVersion() < 7) {
            // Пагинация истории (0.16.0 §1): msg_key — детерминированный
            // ключ сообщения («<ключ чата>-fromNode-packetID-dateISO»);
            // запись — INSERT OR
            // REPLACE по ключу (сообщения вне окна сессии не затрагиваются,
            // удаления — явные deleteMessageRow/deleteConversationRows).
            // Бэкфилл существующих строк со схлопыванием точных дублей
            // ключа (дубли доставки одного пакета в ту же секунду — UNIQUE
            // -индекс дубли не держит; хранится самая ранняя строка).
            // ВАЖНО: ALTER не идемпотентен → гейт по наличию колонки
            // (остальные шаги идемпотентны: WHERE msg_key IS NULL,
            // IF NOT EXISTS, дедуп — no-op без дублей; повторный прогон
            // блока при открытии безопасен — ревью 30.12)
            var hasMsgKey = false
            backend.query(
                "SELECT COUNT(*) FROM pragma_table_info('messages') WHERE name='msg_key'",
                emptyList()) { row ->
                hasMsgKey = ((row[0] as? Long) ?: 0L) != 0L
            }
            if (!hasMsgKey) {
                backend.exec("ALTER TABLE messages ADD COLUMN msg_key TEXT")
            }
            backend.exec("UPDATE messages SET msg_key = conv_key || '-' || from_node || " +
                "'-' || packet_id || '-' || date WHERE msg_key IS NULL")
            backend.exec("DELETE FROM messages WHERE id NOT IN " +
                "(SELECT MIN(id) FROM messages WHERE msg_key IS NOT NULL GROUP BY msg_key)")
            backend.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_msg_key " +
                "ON messages(msg_key)")
            backend.exec("PRAGMA user_version = 7")
        }
        // Ретенция heard-events (30 дней) — один раз на экземпляр; очистка
        // использует idx_heard_ts (таблица ограничена даунсемплингом)
        backend.run(
            "DELETE FROM node_heard_events WHERE ts < ?",
            listOf(System.currentTimeMillis() / 1000 - HEARD_RETENTION_SEC))
    }

    // ---- heard-events: время ↔ активность нод (v5) ----

    /** heard-событие: ноду услышали в момент tsSec (Unix epoch, секунды). */
    data class HeardEvent(
        val nodeNum: UInt,
        val tsSec: Long,
        val rssi: Int?,
        val snr: Double?,
    )

    /**
     * Записать heard-событие (ноду услышали). Даунсемплинг (≤1 на ноду за
     * HEARD_EVENT_INTERVAL_SEC) — на стороне сессии (кэш); здесь лишь
     * вставка (INSERT OR IGNORE — PK (node_num, ts) дедуплицирует точные
     * дубликаты). rssi/snr — зарезервированы (NULL пока: в точке «услышал»
     * недоступны).
     */
    fun addHeardEvent(nodeNum: UInt, tsSec: Long, rssi: Int? = null, snr: Double? = null) {
        if (closed) return
        try {
            if (!ensureSchema()) return
            backend.run(
                "INSERT OR IGNORE INTO node_heard_events (node_num, ts, rssi, snr) " +
                    "VALUES (?,?,?,?)",
                listOf(nodeNum.toLong(), tsSec, rssi?.toLong(), snr))
            // Долг D2: контейнер синхронизируется (heard-events — редкие,
            // даунсемплинг ≤1/10 мин на ноду)
            syncContainer()
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: addHeardEvent error: ${e.message}")
        }
    }

    /** heard-события (свежие первыми); nodeNum == null — все ноды. */
    fun heardEvents(nodeNum: UInt? = null, limit: Int = 100): List<HeardEvent> {
        if (!ensureSchema()) return emptyList()
        val result = mutableListOf<HeardEvent>()
        val sql = if (nodeNum != null) {
            "SELECT node_num, ts, rssi, snr FROM node_heard_events " +
                "WHERE node_num = ? ORDER BY ts DESC LIMIT ?"
        } else {
            "SELECT node_num, ts, rssi, snr FROM node_heard_events " +
                "ORDER BY ts DESC LIMIT ?"
        }
        val args = if (nodeNum != null) {
            listOf(nodeNum.toLong(), limit.toLong())
        } else {
            listOf(limit.toLong())
        }
        backend.query(sql, args) { row ->
            result += HeardEvent(
                nodeNum = (row[0] as Long).toUInt(),
                tsSec = row[1] as Long,
                rssi = (row[2] as Long?)?.toInt(),
                snr = row[3] as Double?,
            )
        }
        return result
    }

    // ---- Офлайн-очередь отправки: персист (0.15.0 §3) ----

    /** Запись офлайн-очереди (схема v6): при init сессии сообщение
     *  восстанавливается в OfflineSend (паритет с macOS
     *  ChatStore.OfflineSendRecord). */
    data class OfflineSendRecord(
        val packetID: UInt,
        /** «node» — личный текст (convID = nodeNum); «chan» — broadcast
         *  канала (convID = индекс канала) */
        val convKind: String,
        val convID: Long,
        val needsAck: Boolean,
        val portnum: UInt,
        /** Закодированный ToRadio целиком (BLOB) — при flush уходит как есть */
        val data: ByteArray,
        val queueNote: String,
        /** Момент постановки в очередь (Unix epoch, секунды) */
        val ts: Long,
    )

    /** Постановка сообщения в очередь (один INSERT; порядок — порядок
     *  вставки id). D2-контейнер синхронизируется (очередь — редкая запись:
     *  только офлайн-отправка) */
    fun addOfflineSend(r: OfflineSendRecord) {
        if (closed) return
        try {
            if (!ensureSchema()) return
            backend.run(
                "INSERT INTO offline_sends (packet_id, conv_kind, conv_id, needs_ack, " +
                    "portnum, data, queue_note, ts) VALUES (?,?,?,?,?,?,?,?)",
                listOf(r.packetID.toLong(), r.convKind, r.convID,
                    if (r.needsAck) 1L else 0L, r.portnum.toLong(), r.data,
                    r.queueNote, r.ts))
            // Долг D2: контейнер синхронизируется (очередь — редкая запись)
            syncContainer()
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: addOfflineSend error: ${e.message}")
        }
    }

    /** Удаление сброшенных записей по packet_id (flushOfflineQueue) */
    fun removeOfflineSends(packetIDs: List<UInt>) {
        if (packetIDs.isEmpty()) return
        if (closed) return
        try {
            if (!ensureSchema()) return
            val placeholders = packetIDs.joinToString(",") { "?" }
            backend.run(
                "DELETE FROM offline_sends WHERE packet_id IN ($placeholders)",
                packetIDs.map { it.toLong() })
            syncContainer()
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: removeOfflineSends error: ${e.message}")
        }
    }

    /** Очередь (порядок вставки) — readArchive наполняет Archive.offlineSends
     *  (восстановление при init сессии) */
    private fun loadOfflineSendsLocked(): List<OfflineSendRecord> {
        val result = mutableListOf<OfflineSendRecord>()
        backend.query(
            "SELECT packet_id, conv_kind, conv_id, needs_ack, portnum, data, queue_note, ts " +
                "FROM offline_sends ORDER BY id",
            emptyList()) { row ->
            val kind = row[1] as? String ?: return@query
            result += OfflineSendRecord(
                packetID = (row[0] as? Long)?.toUInt() ?: 0u,
                convKind = kind,
                convID = (row[2] as? Long) ?: 0L,
                needsAck = ((row[3] as? Long) ?: 0L) != 0L,
                portnum = (row[4] as? Long)?.toUInt() ?: 0u,
                data = row[5] as? ByteArray ?: ByteArray(0),
                queueNote = row[6] as? String ?: "",
                ts = (row[7] as? Long) ?: 0L,
            )
        }
        return result
    }

    // ---- Пагинация истории (0.16.0 §1, схема v7) ----

    /** Страница истории: сообщения по возрастанию (старые → новые — порядок
     *  отображения), курсор — rowid самой старой вернувшейся строки (null —
     *  страница пуста), hasMore — есть ли в чате более старые строки. */
    data class MessagePage(
        val messages: List<ChatMessage>,
        val oldestLoadedID: Long?,
        val hasMore: Boolean,
    )

    /** Оконная выборка сообщений чата (older than курсора; beforeID == null —
     *  последние сообщения, как окно load()). Использует idx_messages_conv
     *  (conv_key, id); порядок отображения не меняется (по возрастанию id). */
    fun messagesPage(convKey: String, beforeID: Long?, limit: Int = historyPageSize): MessagePage {
        if (closed) return MessagePage(emptyList(), null, false)
        if (!ensureSchema()) return MessagePage(emptyList(), null, false)
        val cols = "conv_key, id, packet_id, from_node, text, date, is_incoming, " +
            "status, channel_index, reply_id, lat, lon, alt"
        val window = mutableListOf<MessageRow>()
        if (beforeID != null) {
            backend.query(
                "SELECT $cols FROM messages WHERE conv_key = ? AND id < ? " +
                    "ORDER BY id DESC LIMIT ?",
                listOf(convKey, beforeID, limit.toLong())) { row ->
                messageRowFromQuery(row)?.let { window += it }
            }
        } else {
            backend.query(
                "SELECT $cols FROM messages WHERE conv_key = ? ORDER BY id DESC LIMIT ?",
                listOf(convKey, limit.toLong())) { row ->
                messageRowFromQuery(row)?.let { window += it }
            }
        }
        // window — DESC (новые первыми): самая старая вернувшаяся = last
        val oldest = window.lastOrNull()?.id
            ?: return MessagePage(emptyList(), beforeID, false)
        var hasMore = false
        backend.query(
            "SELECT 1 FROM messages WHERE conv_key = ? AND id < ? LIMIT 1",
            listOf(convKey, oldest)) { hasMore = true }
        return MessagePage(window.asReversed().map { it.message }, oldest, hasMore)
    }

    /** Есть ли в чате сообщения старше курсора (кнопка «загрузить более
     *  старые» в UI; beforeID == null — нет). */
    fun hasMoreMessages(convKey: String, beforeID: Long?): Boolean {
        if (beforeID == null) return false
        if (closed) return false
        if (!ensureSchema()) return false
        var found = false
        backend.query(
            "SELECT 1 FROM messages WHERE conv_key = ? AND id < ? LIMIT 1",
            listOf(convKey, beforeID)) { found = true }
        return found
    }

    /** Полная выборка сообщений чата (по возрастанию id) — экспорт и прочие
     *  потребители полной истории (0.16.0 §1: оконная загрузка сессии на
     *  полные выборки не влияет). */
    fun allMessages(convKey: String): List<ChatMessage> {
        if (closed) return emptyList()
        if (!ensureSchema()) return emptyList()
        val msgs = mutableListOf<ChatMessage>()
        backend.query(
            "SELECT conv_key, id, packet_id, from_node, text, date, is_incoming, " +
                "status, channel_index, reply_id, lat, lon, alt FROM messages " +
                "WHERE conv_key = ? ORDER BY id ASC",
            listOf(convKey)) { row ->
            messageRowFromQuery(row)?.let { msgs += it.message }
        }
        return msgs
    }

    /** Удалить строку сообщения из чата по msg_key (сессия deleteMessage —
     *  0.16.0 §1: запись стала инкрементальной (INSERT OR REPLACE), полная
     *  замена больше не стирает строки). */
    fun deleteMessageRow(convKey: String, m: ChatMessage) {
        if (closed) return
        try {
            if (!ensureSchema()) return
            backend.run("DELETE FROM messages WHERE msg_key = ?", listOf(msgKey(convKey, m)))
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: deleteMessageRow error: ${e.message}")
        }
    }

    /** Удалить все строки чата (сессия clearConversation — включая сообщения
     *  вне загруженного окна). */
    fun deleteConversationRows(convKey: String) {
        if (closed) return
        try {
            if (!ensureSchema()) return
            backend.run("DELETE FROM messages WHERE conv_key = ?", listOf(convKey))
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: deleteConversationRows error: ${e.message}")
        }
    }

    /** Строка таблицы messages (conv_key, id, packet_id, from_node, text,
     *  date, is_incoming, status, channel_index, reply_id, lat, lon, alt):
     *  ключ чата + ChatMessage + rowid (пагинация истории, 0.16.0 §1). */
    private class MessageRow(val convKey: String, val id: Long, val message: ChatMessage)

    private fun messageRowFromQuery(row: List<Any?>): MessageRow? {
        val convKey = row[0] as? String ?: return null
        val id = (row[1] as? Long) ?: return null
        val message = ChatMessage(
            packetID = (row[2] as? Long)?.toUInt() ?: 0u,
            fromNode = (row[3] as? Long)?.toUInt() ?: 0u,
            text = row[4] as? String ?: "",
            date = strToDate(row[5] as? String),
            isIncoming = ((row[6] as? Long) ?: 0L) != 0L,
            status = MessageStatus.entries.firstOrNull {
                it.name.lowercase() == (row[7] as? String)
            } ?: MessageStatus.Delivered,
            channelIndex = (row[8] as? Long)?.toInt() ?: 0,
            replyID = (row[9] as? Long)?.toUInt(),
            latitude = row[10] as? Double,
            longitude = row[11] as? Double,
            altitude = (row[12] as? Long)?.toInt(),
        )
        return MessageRow(convKey, id, message)
    }

    // ---- Глобальный поиск по всем чатам (0.13.0 §4) ----

    /** Результат поиска (паритет с macOS ChatStore.SearchHit). */
    data class SearchHit(
        val convKey: String,
        val packetID: UInt,
        val text: String,
        val snippet: String,
    )

    /** Поиск по всем чатам и каналам (FTS5; без FTS5 — LIKE, паритет с
     *  macOS). Запрос: токены кавычкируются и трактуются как префиксы. */
    fun search(query: String, limit: Int = 50): List<SearchHit> {
        if (!ensureSchema()) return emptyList()
        val tokens = query.split(Regex("\\s+")).filter { it.isNotEmpty() }
        if (tokens.isEmpty()) return emptyList()
        val hits = mutableListOf<SearchHit>()
        if (ftsAvailable) {
            val match = tokens.joinToString(" ") {
                "\"" + it.replace("\"", "\"\"") + "\"*"
            }
            backend.query(
                "SELECT m.conv_key, m.packet_id, m.text, " +
                    "snippet(messages_fts, 0, '', '', '…', 12) " +
                    "FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid " +
                    "WHERE messages_fts MATCH ? ORDER BY rank LIMIT ?",
                listOf(match, limit.toLong())) { row ->
                val key = row[0] as? String ?: return@query
                val pid = (row[1] as? Long)?.toUInt() ?: 0u
                val text = row[2] as? String ?: ""
                hits.add(SearchHit(key, pid, text, row[3] as? String ?: text))
            }
        } else {
            val pattern = "%" + tokens.joinToString("%") + "%"
            backend.query(
                "SELECT conv_key, packet_id, text FROM messages WHERE text LIKE ? " +
                    "ORDER BY id DESC LIMIT ?",
                listOf(pattern, limit.toLong())) { row ->
                val key = row[0] as? String ?: return@query
                val pid = (row[1] as? Long)?.toUInt() ?: 0u
                val text = row[2] as? String ?: ""
                hits.add(SearchHit(key, pid, text, text))
            }
        }
        return hits
    }

    // ---- Персист телеметрии (0.13.0 §5) ----

    /** Образец телеметрии ноды (паритет с macOS ChatStore.TelemetrySample).
     *  kind — TEL_DEVICE/TEL_ENVIRONMENT/TEL_POWER (MeshEventParser). */
    data class TelemetrySample(
        val nodeNum: UInt,
        val ts: UInt,
        val kind: Int,
        var battery: UInt? = null,
        var voltage: Double? = null,
        /** EnvironmentMetrics.voltage — отдельно от device voltage */
        var envVoltage: Double? = null,
        var channelUtilization: Double? = null,
        var airUtilTx: Double? = null,
        var uptimeSeconds: UInt? = null,
        var temperature: Double? = null,
        var humidity: Double? = null,
        var pressure: Double? = null,
        var gasResistance: Double? = null,
        var current: Double? = null,
        var iaq: UInt? = null,
        var ch1Voltage: Double? = null,
        var ch1Current: Double? = null,
        var ch2Voltage: Double? = null,
        var ch2Current: Double? = null,
        var ch3Voltage: Double? = null,
        var ch3Current: Double? = null,
    )

    /** Хранить samples на ноду (ретенция: DELETE лишних при вставке) */
    val telemetryRetentionPerNode = 500

    /** Вставка образца телеметрии (ретенция per-node — самые свежие N). */
    fun addTelemetrySample(s: TelemetrySample) {
        if (!ensureSchema()) return
        backend.run(
            "INSERT INTO telemetry_samples (node_num, ts, kind, battery, voltage, " +
                "env_voltage, channel_utilization, air_util_tx, uptime_seconds, " +
                "temperature, humidity, pressure, gas_resistance, current, iaq, " +
                "ch1_voltage, ch1_current, ch2_voltage, ch2_current, ch3_voltage, " +
                "ch3_current) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            listOf(
                s.nodeNum.toLong(), s.ts.toLong(), s.kind.toLong(),
                s.battery?.toLong(), s.voltage, s.envVoltage,
                s.channelUtilization, s.airUtilTx, s.uptimeSeconds?.toLong(),
                s.temperature, s.humidity, s.pressure, s.gasResistance, s.current,
                s.iaq?.toLong(), s.ch1Voltage, s.ch1Current, s.ch2Voltage,
                s.ch2Current, s.ch3Voltage, s.ch3Current,
            ))
        // Ретенция per-node: самые свежие telemetryRetentionPerNode
        backend.run(
            "DELETE FROM telemetry_samples WHERE node_num = ? AND id NOT IN (" +
                "SELECT id FROM telemetry_samples WHERE node_num = ? " +
                "ORDER BY ts DESC, id DESC LIMIT ?)",
            listOf(s.nodeNum.toLong(), s.nodeNum.toLong(),
                telemetryRetentionPerNode.toLong()))
        // Долг D2: контейнер синхронизируется (телеметрия — пакеты рации,
        // не горячий путь)
        syncContainer()
    }

    /** Samples ноды (свежие первыми) — для графиков (0.14?) и тестов. */
    fun telemetrySamples(nodeNum: UInt, limit: Int = 500): List<TelemetrySample> {
        if (!ensureSchema()) return emptyList()
        val out = mutableListOf<TelemetrySample>()
        backend.query(
            "SELECT node_num, ts, kind, battery, voltage, env_voltage, " +
                "channel_utilization, air_util_tx, uptime_seconds, temperature, " +
                "humidity, pressure, gas_resistance, current, iaq, ch1_voltage, " +
                "ch1_current, ch2_voltage, ch2_current, ch3_voltage, ch3_current " +
                "FROM telemetry_samples WHERE node_num = ? " +
                "ORDER BY ts DESC, id DESC LIMIT ?",
            listOf(nodeNum.toLong(), limit.toLong())) { row ->
                val num = (row[0] as? Long)?.toUInt() ?: return@query
                val ts = (row[1] as? Long)?.toUInt() ?: return@query
                val kind = (row[2] as? Long)?.toInt() ?: return@query
                out.add(TelemetrySample(
                    nodeNum = num, ts = ts, kind = kind,
                    battery = (row[3] as? Long)?.toUInt(),
                    voltage = row[4] as? Double,
                    envVoltage = row[5] as? Double,
                    channelUtilization = row[6] as? Double,
                    airUtilTx = row[7] as? Double,
                    uptimeSeconds = (row[8] as? Long)?.toUInt(),
                    temperature = row[9] as? Double,
                    humidity = row[10] as? Double,
                    pressure = row[11] as? Double,
                    gasResistance = row[12] as? Double,
                    current = row[13] as? Double,
                    iaq = (row[14] as? Long)?.toUInt(),
                    ch1Voltage = row[15] as? Double,
                    ch1Current = row[16] as? Double,
                    ch2Voltage = row[17] as? Double,
                    ch2Current = row[18] as? Double,
                    ch3Voltage = row[19] as? Double,
                    ch3Current = row[20] as? Double,
                ))
            }
        return out
    }

    // ---- Дискрипторы схемы (на русском; зеркало macOS ChatStore) ----

    /**
     * Дискрипторы схемы для сторонних инструментов (DBeaver и т.п.): таблица
     * schema_docs (объект/поле/описание) + rus-представления над таблицами.
     * Приложение эти объекты не использует; создание идемпотентно и
     * best-effort (ошибка не ломает открытие БД). Наполнение пересоздаётся
     * при каждом экземпляре (самолечение): условное «только если таблица
     * пуста» не добавило бы новые описания на существующих БД (пробел
     * telemetry_samples/channels — ревью 28.12); ~60 строк — дёшево.
     */
    private fun installSchemaDocs() {
        runCatching {
            backend.exec(
                "CREATE TABLE IF NOT EXISTS schema_docs (" +
                    "object_name TEXT NOT NULL, field_name TEXT NOT NULL, " +
                    "description TEXT NOT NULL)")
            backend.exec("DELETE FROM schema_docs")
            for ((obj, field, desc) in SCHEMA_DOCS) {
                backend.run(
                    "INSERT INTO schema_docs (object_name, field_name, description) " +
                        "VALUES (?,?,?)",
                    listOf(obj, field, desc))
            }
            for (sql in SCHEMA_VIEWS) backend.exec(sql)
        }.onFailure {
            Diagnostics.log("ChatStore: installSchemaDocs: ${it.message}")
        }
    }

    companion object {
        /** Размер окна начальной загрузки и страницы «загрузить более
         *  старые» (единый на обеих платформах — паритет; зеркало macOS
         *  ChatStore.historyPageSize). */
        const val historyPageSize = 50

        /** Режим шифрования at rest по умолчанию (долг D2): KeyStore (прод).
            Юнит-тесты: jdbcChatStore передаёт None явно; D2-тесты —
            Cipher(TestDbCipher()). */
        private var defaultEncryption: StoreEncryption = StoreEncryption.KeyStore

        /** Окно дебаунса scheduleSave (паритет с macOS ChatStore — 0.6 с). */
        private const val PERSIST_DEBOUNCE_MS = 600L

        /** Русские описания таблиц и полей (зеркало macOS ChatStore.schemaDocsSQL). */
        private val SCHEMA_DOCS = listOf(
            Triple("messages", "", "История сообщений чатов — личная и групповая переписка. Порядок внутри чата: по возрастанию id."),
            Triple("messages", "id", "Номер строки (первичный ключ, автоинкремент)."),
            Triple("messages", "conv_key", "Ключ чата: «node:<номер ноды>» — личный чат; «chan:<индекс канала>» — групповой канал."),
            Triple("messages", "packet_id", "ID пакета Meshtastic (используется для корреляции подтверждений ACK/NAK)."),
            Triple("messages", "from_node", "Номер ноды-отправителя; 0 — своё исходящее сообщение."),
            Triple("messages", "text", "Текст сообщения (UTF-8, возможны эмодзи)."),
            Triple("messages", "date", "Дата сообщения, формат ISO8601, UTC."),
            Triple("messages", "is_incoming", "1 — входящее сообщение; 0 — исходящее (отправлено с этой ноды)."),
            Triple("messages", "status", "Статус доставки: «sending» — отправлено в рацию, ждём подтверждение; «delivered» — получены ACK/подтверждение маршрутизации; «failed» — NAK или ошибка маршрутизации."),
            Triple("messages", "channel_index", "Индекс канала; 0 для личных чатов."),
            Triple("messages", "reply_id", "ID пакета, на которое это ответ (reply); NULL — обычный текст."),
            Triple("messages", "lat", "Широта геопозиции в сообщении; NULL — нет геопозиции."),
            Triple("messages", "lon", "Долгота геопозиции в сообщении; NULL — нет геопозиции."),
            Triple("messages", "alt", "Высота геопозиции, метры; NULL — нет геопозиции."),
            Triple("messages", "msg_key", "Детерминированный ключ сообщения («<ключ чата>-отправитель-packetID-dateISO8601», схема v7, 0.16.0): уникален в пределах чата; INSERT OR REPLACE обновляет строку статуса без дублирования."),
            Triple("reactions", "", "Эмодзи-реакции на сообщения (Meshtastic reaction)."),
            Triple("reactions", "id", "Номер строки (первичный ключ, автоинкремент)."),
            Triple("reactions", "conv_key", "Ключ чата, где оставлена реакция («node:<номер>» / «chan:<индекс>»)."),
            Triple("reactions", "emoji", "Символ эмодзи реакции."),
            Triple("reactions", "from_node", "Номер ноды-отправителя реакции."),
            Triple("reactions", "packet_id", "ID пакета Meshtastic реакции."),
            Triple("reactions", "date", "Дата реакции, формат ISO8601, UTC."),
            Triple("reactions", "status", "Статус: «sending» / «delivered» / «failed» (см. messages.status)."),
            Triple("settings", "", "Настройки приложения в формате ключ–значение (все значения — строки)."),
            Triple("settings", "key", "Ключ настройки."),
            Triple("settings", "value", "Значение настройки."),
            Triple("settings", "alertsEnabled", "«1»/«0» — алерты по нодам включены (Настройки → Алерты)."),
            Triple("settings", "alertsFavoritesOnly", "«1»/«0» — алерты только для избранных нод."),
            Triple("settings", "batteryAlertThreshold", "Порог батареи для алерта, проценты (целое число)."),
            Triple("settings", "notHeardAlertHours", "Порог алерта «нода не слышна», часов (целое число)."),
            Triple("settings", "notifyAboutNewNodes", "«1»/«0» — уведомление «новая нода в сети»."),
            Triple("settings", "notHeardAlertEnabled", "«1»/«0» — уведомление «нода пропала (не слышна N часов)»."),
            Triple("settings", "showChannelPositions", "«1»/«0» — показывать позиционные рассылки каналов как сообщения в чатах каналов."),
            Triple("settings", "phoneGpsEnabled", "«1»/«0» — GPS телефона как позиция своей ноды (Android-only)."),
            Triple("settings", "manual_position", "Ручная (фиксированная) позиция своей ноды: «широта,долгота[,высота]»; ключ отсутствует — позиция не задана."),
            Triple("settings", "unread:<ключ чата>", "Счётчик непрочитанных сообщений, например «unread:node:463725936» = 3."),
            Triple("settings", "__migrated_json", "«1» — миграция chats.json в SQLite выполнена (служебный флаг)."),
            Triple("node_sets", "", "Наборы нод и каналов: избранное/игнорируемые/заглушённые и служебные списки."),
            Triple("node_sets", "set_name", "Имя набора: «favorites» — избранные; «ignored» — игнорируемые; «muted» — заглушённые; «known» — замеченные за все сессии ноды (дедупликация алерта «нода появилась»); «chan_muted» — заглушённые каналы."),
            Triple("node_sets", "node_num", "Номер ноды; для набора «chan_muted» — индекс канала."),
            Triple("node_notes", "", "Локальные заметки о нодах («чья это нода»)."),
            Triple("node_notes", "node_num", "Номер ноды (первичный ключ)."),
            Triple("node_notes", "note", "Текст заметки."),
            Triple("nodes", "", "Узлы mesh-сети: последние известные имена и геопозиции. Персистятся между сессиями; обновляются с рации при подключении (дамп node_info / POSITION_APP)."),
            Triple("nodes", "node_num", "Номер ноды (первичный ключ)."),
            Triple("nodes", "long_name", "Полное имя ноды (NodeInfo.user.long_name); пусто — неизвестно."),
            Triple("nodes", "short_name", "Короткое имя ноды (NodeInfo.user.short_name)."),
            Triple("nodes", "latitude", "Широта последней известной позиции; NULL — не задана."),
            Triple("nodes", "longitude", "Долгота последней известной позиции; NULL — не задана."),
            Triple("nodes", "alt", "Высота последней известной позиции, метры; NULL — не задана."),
            Triple("nodes", "last_heard", "Когда ноду последний раз слышали (ISO8601, UTC); NULL — не слышали/неизвестно."),
            Triple("telemetry_samples", "", "Сэмплы телеметрии рации (0.13.0 §5): по строке на пакет TELEMETRY_APP. Под графики трендов батареи/напряжения/температуры (кандидат 0.14); ретенция 500 сэмплов на ноду при вставке."),
            Triple("telemetry_samples", "id", "Номер строки (первичный ключ, автоинкремент)."),
            Triple("telemetry_samples", "node_num", "Номер ноды — отправителя пакета телеметрии."),
            Triple("telemetry_samples", "ts", "Время пакета (Unix epoch, секунды; tel_time пакета или время приёма)."),
            Triple("telemetry_samples", "kind", "Вид пакета: 1 — метрики устройства (DeviceMetrics), 2 — окружение (EnvironmentMetrics), 3 — питание (PowerMetrics)."),
            Triple("telemetry_samples", "battery", "Уровень батареи, проценты (DeviceMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "voltage", "Напряжение батареи, вольты (DeviceMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "env_voltage", "Напряжение датчика, вольты (EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "channel_utilization", "Загрузка канала, проценты 0–100 (DeviceMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "air_util_tx", "Эфирное время на передачу, проценты 0–100 (DeviceMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "uptime_seconds", "Аптайм ноды, секунды (DeviceMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "temperature", "Температура воздуха, °C (EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "humidity", "Влажность, проценты (EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "pressure", "Атмосферное давление, гПа (EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "gas_resistance", "Сопротивление газа, МОм (EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "current", "Ток, амперы (EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "iaq", "Индекс качества воздуха (IAQ, EnvironmentMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "ch1_voltage", "Напряжение канала 1, вольты (PowerMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "ch1_current", "Ток канала 1, амперы (PowerMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "ch2_voltage", "Напряжение канала 2, вольты (PowerMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "ch2_current", "Ток канала 2, амперы (PowerMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "ch3_voltage", "Напряжение канала 3, вольты (PowerMetrics); NULL — нет данных."),
            Triple("telemetry_samples", "ch3_current", "Ток канала 3, амперы (PowerMetrics); NULL — нет данных."),
            Triple("channels", "", "Конфигурация каналов БЕЗ PSK (0.13.1): имена/роли для списка каналов до подключения (паттерн таблицы nodes). PSK не персистится (решение: без новой экспозиции ключей в БД)."),
            Triple("channels", "idx", "Индекс канала (первичный ключ)."),
            Triple("channels", "name", "Имя канала; пусто — неизвестно."),
            Triple("channels", "role", "Роль канала: 0 — выключен, 1 — основной, 2 — вторичный (ChannelRole)."),
            Triple("channels", "uplink", "1 — uplink включён (сообщения уходят в mesh); 0 — выключен."),
            Triple("messages_fts", "", "Полнотекстовый индекс FTS5 по текстам сообщений (0.13.0 §4): внешняя content-таблица (content='messages'), синхронизируется триггерами; используется глобальным поиском search(); rebuild при миграции v1→v2."),
            Triple("messages_fts", "text", "Текст сообщения (поисковая колонка)."),
            Triple("messages_fts", "conv_key", "Ключ чата («node:<номер>» / «chan:<индекс>»); UNINDEXED — не ищется, фильтрует результаты."),
            Triple("messages_fts", "packet_id", "ID пакета Meshtastic; UNINDEXED — не ищется, открывает чат результата."),
            Triple("schema_docs", "", "Справочник русских описаний таблиц и полей (эта таблица); пересоздаётся при каждом экземпляре ChatStore (самолечение для существующих БД)."),
            Triple("schema_docs", "object_name", "Имя таблицы; пустой field_name — описание таблицы."),
            Triple("schema_docs", "field_name", "Имя поля; пусто — описание уровня таблицы."),
            Triple("schema_docs", "description", "Описание на русском языке."),
            Triple("node_heard_events", "", "События «услышал ноду» (время ↔ активность видимых нод, схема v5): ≤1 события на ноду в 10 мин (даунсемплинг кэшем сессии), ретенция 30 дней. Снимок last_heard в nodes историю не хранит; сырые rx-события не персистятся."),
            Triple("node_heard_events", "node_num", "Номер ноды (известная нода — источник сущности node_info)."),
            Triple("node_heard_events", "ts", "Время события (Unix epoch, секунды)."),
            Triple("node_heard_events", "rssi", "Уровень сигнала, dBm — зарезервировано (пока NULL: в точке «услышал» недоступен)."),
            Triple("node_heard_events", "snr", "Отношение сигнал/шум, дБ — зарезервировано (пока NULL)."),
            Triple("offline_sends", "", "Офлайн-очередь отправки (0.15.0 §3, схема v6): сообщения, отправленные в офлайне, переживают рестарт приложения — сессия восстанавливает очередь при init и сбрасывает при подключении. Порядок — порядок вставки (id)."),
            Triple("offline_sends", "id", "Номер строки (первичный ключ, автоинкремент — порядок вставки)."),
            Triple("offline_sends", "packet_id", "ID пакета Meshtastic (коррелирует с сообщением в архиве чатов)."),
            Triple("offline_sends", "conv_kind", "Цель восстановления: «node» — личный текст, «chan» — broadcast канала."),
            Triple("offline_sends", "conv_id", "nodeNum для «node» / индекс канала для «chan»."),
            Triple("offline_sends", "needs_ack", "1 — личный текст (при flush регистрирует pendingAcks + ACK-таймаут); 0 — broadcast канала (ACK не ждёт)."),
            Triple("offline_sends", "portnum", "portnum пакета (TEXT_MESSAGE_APP = 1)."),
            Triple("offline_sends", "data", "Закодированный ToRadio целиком (BLOB) — при flush уходит как есть."),
            Triple("offline_sends", "queue_note", "Заметка статуса для UI (очередь rate-limit)."),
            Triple("offline_sends", "ts", "Момент постановки в очередь (Unix epoch, секунды)."),
        )

        /** Представления с русскими именами и колонками — для просмотра в DBeaver. */
        private val SCHEMA_VIEWS = listOf(
            """
            CREATE VIEW IF NOT EXISTS "Сообщения" AS
            SELECT id            AS "Номер",
                   conv_key      AS "Ключ чата",
                   packet_id     AS "ID пакета",
                   from_node     AS "Нода отправителя",
                   text          AS "Текст",
                   date          AS "Дата UTC",
                   is_incoming   AS "Входящее",
                   status        AS "Статус",
                   channel_index AS "Индекс канала",
                   reply_id      AS "ID ответа",
                   lat           AS "Широта",
                   lon           AS "Долгота",
                   alt           AS "Высота"
            FROM messages
            """,
            """
            CREATE VIEW IF NOT EXISTS "Реакции" AS
            SELECT id         AS "Номер",
                   conv_key   AS "Ключ чата",
                   emoji      AS "Эмодзи",
                   from_node  AS "Нода отправителя",
                   packet_id  AS "ID пакета",
                   date       AS "Дата UTC",
                   status     AS "Статус"
            FROM reactions
            """,
            """
            CREATE VIEW IF NOT EXISTS "Настройки" AS
            SELECT key   AS "Ключ",
                   value AS "Значение"
            FROM settings
            """,
            """
            CREATE VIEW IF NOT EXISTS "НаборыНод" AS
            SELECT set_name AS "Набор",
                   node_num AS "Номер ноды"
            FROM node_sets
            """,
            """
            CREATE VIEW IF NOT EXISTS "ЗаметкиНод" AS
            SELECT node_num AS "Номер ноды",
                   note     AS "Заметка"
            FROM node_notes
            """,
            """
            CREATE VIEW IF NOT EXISTS "Ноды" AS
            SELECT node_num  AS "Номер ноды",
                   long_name AS "Полное имя",
                   short_name AS "Короткое имя",
                   latitude  AS "Широта",
                   longitude AS "Долгота",
                   alt       AS "Высота",
                   last_heard AS "Последний раз слышана (UTC)"
            FROM nodes
            """,
        )
    }

    // ---- Вставка строк ----

    private fun insertMessage(convKey: String, m: ChatMessage) {
        backend.run(
            // INSERT OR REPLACE по msg_key (0.16.0 §1): обновление строки
            // статуса без дублирования (запись инкрементальная — сообщения
            // вне окна сессии не затрагиваются)
            "INSERT OR REPLACE INTO messages (conv_key, packet_id, from_node, text, date, " +
                "is_incoming, status, channel_index, reply_id, lat, lon, alt, " +
                "msg_key) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
            listOf(convKey, m.packetID.toLong(), m.fromNode.toLong(), m.text, dateToStr(m.date),
                if (m.isIncoming) 1L else 0L, m.status.name.lowercase(), m.channelIndex.toLong(),
                m.replyID?.toLong(), m.latitude, m.longitude, m.altitude?.toLong(),
                msgKey(convKey, m)))
    }

    /** Детерминированный ключ сообщения (0.16.0 §1, схема v7): совпадает с
     *  бэкфиллом миграции v7 (conv_key || '-' || from_node || '-' ||
     *  packet_id || '-' || date); включает conv_key — одно и то же сообщение
     *  в личном и канальном чате — разные строки; INSERT OR REPLACE обновляет
     *  строку (статус) без дублирования. */
    private fun msgKey(convKey: String, m: ChatMessage): String =
        "$convKey-${m.fromNode}-${m.packetID}-${dateToStr(m.date)}"

    private fun insertReaction(convKey: String, r: Reaction) {
        backend.run(
            "INSERT INTO reactions (conv_key, emoji, from_node, packet_id, date, status) " +
                "VALUES (?,?,?,?,?,?)",
            listOf(convKey, r.emoji, r.fromNode.toLong(), r.packetID.toLong(),
                dateToStr(r.date), r.status.name.lowercase()))
    }

    private fun insertSetting(key: String, value: String) {
        backend.run("INSERT OR REPLACE INTO settings (key, value) VALUES (?,?)", listOf(key, value))
    }

    private fun insertNodeSet(name: String, num: Long) {
        backend.run("INSERT OR REPLACE INTO node_sets (set_name, node_num) VALUES (?,?)",
            listOf(name, num))
    }

    private fun insertNodeNote(num: Long, note: String) {
        backend.run("INSERT OR REPLACE INTO node_notes (node_num, note) VALUES (?,?)",
            listOf(num, note))
    }

    // ---- Полная замена (вызывается под транзакцией) ----

    private fun writeAll(archive: Archive) {
        // messages — INSERT OR REPLACE по msg_key (0.16.0 §1: инкрементально —
        // сообщения вне окна сессии не затрагиваются; удаления — явные
        // deleteMessageRow/deleteConversationRows); reactions — DELETE + INSERT
        // (полная замена, как прежде)
        backend.exec("DELETE FROM reactions")
        for ((num, msgs) in archive.direct) {
            for (m in msgs) insertMessage("node:$num", m)
        }
        for ((idx, msgs) in archive.channels) {
            for (m in msgs) insertMessage("chan:$idx", m)
        }
        // Конфигурация каналов (0.13.1): полная замена при non-null
        // (порт macOS writeChannelInfosLocked); PSK не персистится
        archive.channelInfos?.let { infos ->
            backend.exec("DELETE FROM channels")
            for ((idx, ch) in infos) {
                backend.run(
                    "INSERT OR REPLACE INTO channels (idx, name, role, uplink) VALUES (?,?,?,?)",
                    listOf(idx.toLong(), ch.name, ch.roleRaw.toLong(),
                        if (ch.uplinkEnabled) 1L else 0L))
            }
        }
        for ((key, rs) in archive.reactions) {
            for (r in rs) insertReaction(key, r)
        }
        insertSetting("alertsEnabled", if (archive.alertsEnabled) "1" else "0")
        insertSetting("alertsFavoritesOnly", if (archive.alertsFavoritesOnly) "1" else "0")
        insertSetting("batteryAlertThreshold", archive.batteryAlertThreshold.toString())
        insertSetting("notHeardAlertHours", archive.notHeardAlertHours.toString())
        insertSetting("notifyAboutNewNodes", if (archive.notifyAboutNewNodes) "1" else "0")
        insertSetting("notHeardAlertEnabled", if (archive.notHeardAlertEnabled) "1" else "0")
        insertSetting("showChannelPositions", if (archive.showChannelPositions) "1" else "0")
        insertSetting("phoneGpsEnabled", if (archive.phoneGpsEnabled) "1" else "0")
        val mp = archive.manualPosition
        if (mp != null) {
            val sb = StringBuilder().append(mp.latitude).append(',').append(mp.longitude)
            mp.altitude?.let { sb.append(',').append(it) }
            insertSetting("manual_position", sb.toString())
        } else {
            // Сброс позиции: удалить ключ (INSERT OR REPLACE не стирает отсутствие)
            backend.exec("DELETE FROM settings WHERE key='manual_position'")
        }
        backend.exec("DELETE FROM settings WHERE key LIKE 'unread:%'")
        for ((key, count) in archive.unread) {
            if (count > 0) insertSetting("unread:$key", count.toString())
        }
        backend.exec("DELETE FROM node_sets")
        for (n in archive.favorites) insertNodeSet("favorites", n.toLong())
        for (n in archive.ignored) insertNodeSet("ignored", n.toLong())
        for (n in archive.muted) insertNodeSet("muted", n.toLong())
        for (n in archive.knownNodes) insertNodeSet("known", n.toLong())
        for (c in archive.channelMuted) insertNodeSet("chan_muted", c.toLong())
        backend.exec("DELETE FROM node_notes")
        for ((num, note) in archive.notes) insertNodeNote(num.toLong(), note)
        // Ноды — полной заменой (null — таблицу не трогать; паритет с macOS)
        archive.nodes?.let { nodesToWrite ->
            backend.exec("DELETE FROM nodes")
            for ((num, node) in nodesToWrite) {
                backend.run(
                    "INSERT OR REPLACE INTO nodes (node_num, long_name, short_name, " +
                        "latitude, longitude, alt, last_heard) VALUES (?,?,?,?,?,?,?)",
                    listOf(num.toLong(), node.longName, node.shortName, node.latitude,
                        node.longitude, node.altitude?.toLong(),
                        node.lastHeard?.let { dateToStr(it) }))
            }
        }
    }

    // ---- Чтение из SQLite ----

    private fun readArchive(): Archive {
        val archive = Archive()
        // Пагинация истории (0.16.0 §1): окно из последних historyPageSize
        // сообщений на чат + курсор (rowid самой старой загруженной строки)
        // для «загрузить более старые»; порядок отображения не меняется
        // (по возрастанию id — как полная выборка)
        val convKeys = mutableListOf<String>()
        backend.query("SELECT conv_key FROM messages GROUP BY conv_key", emptyList()) { row ->
            (row[0] as? String)?.let { convKeys += it }
        }
        for (convKey in convKeys) {
            val window = mutableListOf<MessageRow>()
            backend.query(
                "SELECT conv_key, id, packet_id, from_node, text, date, is_incoming, " +
                    "status, channel_index, reply_id, lat, lon, alt FROM messages " +
                    "WHERE conv_key = ? ORDER BY id DESC LIMIT ?",
                listOf(convKey, historyPageSize.toLong())) { row ->
                messageRowFromQuery(row)?.let { window += it }
            }
            // window — DESC (новые первыми): самая старая загруженная = last
            window.lastOrNull()?.id?.let { archive.messageCursors[convKey] = it }
            for (row in window.asReversed()) {
                val msg = row.message
                when {
                    convKey.startsWith("node:") ->
                        convKey.removePrefix("node:").toUIntOrNull()
                            ?.let { archive.direct.getOrPut(it) { mutableListOf() }.add(msg) }
                    convKey.startsWith("chan:") ->
                        convKey.removePrefix("chan:").toIntOrNull()
                            ?.let { archive.channels.getOrPut(it) { mutableListOf() }.add(msg) }
                }
            }
        }
        backend.query(
            "SELECT conv_key, emoji, from_node, packet_id, date, status FROM reactions " +
                "ORDER BY conv_key, id", emptyList()) { row ->
                val convKey = row[0] as? String ?: return@query
                val r = Reaction(
                    emoji = row[1] as? String ?: "",
                    fromNode = (row[2] as? Long)?.toUInt() ?: 0u,
                    packetID = (row[3] as? Long)?.toUInt() ?: 0u,
                    date = strToDate(row[4] as? String),
                    status = MessageStatus.entries.firstOrNull {
                        it.name.lowercase() == (row[5] as? String)
                    } ?: MessageStatus.Delivered,
                )
                archive.reactions.getOrPut(convKey) { mutableListOf() }.add(r)
            }
        backend.query("SELECT key, value FROM settings", emptyList()) { row ->
            val key = row[0] as? String ?: return@query
            val value = row[1] as? String ?: return@query
            if (key.startsWith("unread:")) {
                value.toIntOrNull()
                    ?.let { if (it > 0) archive.unread[key.removePrefix("unread:")] = it }
                return@query
            }
            when (key) {
                "alertsEnabled" -> archive.alertsEnabled = value == "1"
                "alertsFavoritesOnly" -> archive.alertsFavoritesOnly = value == "1"
                "batteryAlertThreshold" -> archive.batteryAlertThreshold = value.toIntOrNull() ?: 20
                "notHeardAlertHours" -> archive.notHeardAlertHours = value.toIntOrNull() ?: 24
                "notifyAboutNewNodes" -> archive.notifyAboutNewNodes = value == "1"
                "notHeardAlertEnabled" -> archive.notHeardAlertEnabled = value == "1"
                "showChannelPositions" -> archive.showChannelPositions = value == "1"
                "phoneGpsEnabled" -> archive.phoneGpsEnabled = value == "1"
                "manual_position" -> {
                    val parts = value.split(',')
                    if (parts.size >= 2) {
                        val lat = parts[0].toDoubleOrNull()
                        val lon = parts[1].toDoubleOrNull()
                        if (lat != null && lon != null) {
                            val alt = if (parts.size >= 3) parts[2].toIntOrNull() else null
                            archive.manualPosition = ManualPosition(lat, lon, alt)
                        }
                    }
                }
            }
        }
        backend.query("SELECT set_name, node_num FROM node_sets", emptyList()) { row ->
            val name = row[0] as? String ?: return@query
            val num = (row[1] as? Long) ?: return@query
            when (name) {
                "favorites" -> archive.favorites.add(num.toUInt())
                "ignored" -> archive.ignored.add(num.toUInt())
                "muted" -> archive.muted.add(num.toUInt())
                "known" -> archive.knownNodes.add(num.toUInt())
                "chan_muted" -> archive.channelMuted.add(num.toInt())
            }
        }
        backend.query("SELECT node_num, note FROM node_notes", emptyList()) { row ->
            val num = (row[0] as? Long)?.toUInt() ?: return@query
            val note = row[1] as? String ?: return@query
            if (note.isNotEmpty()) archive.notes[num] = note
        }
        // Ноды: userID не персистится — восстанавливается из номера (единый
        // формат "!%08x"); канал/телеметрия — состояние сессии (дамп рации)
        val nodesMap = mutableMapOf<UInt, MeshNode>()
        backend.query(
            "SELECT node_num, long_name, short_name, latitude, longitude, alt, last_heard " +
                "FROM nodes ORDER BY node_num", emptyList()) { row ->
            val num = (row[0] as? Long)?.toUInt() ?: return@query
            val node = MeshNode(
                num = num,
                longName = row[1] as? String ?: "",
                shortName = row[2] as? String ?: "",
                userID = "!%08x".format(num.toLong()),
                lastHeard = (row[6] as? String)?.let { strToDate(it) },
            )
            node.latitude = row[3] as? Double
            node.longitude = row[4] as? Double
            node.altitude = (row[5] as? Long)?.toInt()
            nodesMap[num] = node
        }
        archive.nodes = nodesMap
        // Конфигурация каналов (0.13.1): имена/роли без PSK — список каналов
        // доступен до подключения (паттерн nodes); pskKnown=false до
        // следующего config-дампа (PSK-аудит по этим каналам молчит)
        val channelMap = mutableMapOf<Int, ChannelInfo>()
        backend.query(
            "SELECT idx, name, role, uplink FROM channels ORDER BY idx", emptyList()) { row ->
            val idx = (row[0] as? Long)?.toInt() ?: return@query
            channelMap[idx] = ChannelInfo(
                index = idx,
                name = row[1] as? String ?: "",
                uplinkEnabled = ((row[3] as? Long) ?: 1L) != 0L,
                roleRaw = (row[2] as? Long)?.toInt() ?: 0,
                pskKnown = false,
            )
        }
        archive.channelInfos = channelMap
        // Офлайн-очередь отправки (0.15.0 §3): восстановление при init сессии
        archive.offlineSends.addAll(loadOfflineSendsLocked())
        return archive
    }

    // ---- Миграция chats.json → SQLite (одноразовая, транзакционная) ----

    private fun countTable(table: String): Long {
        // Whitelist: вызовы — только литералы ("schema_docs"/"messages"/
        // "settings"); guard — на случай будущего вызова со значением из данных
        require(table in setOf("schema_docs", "messages", "settings")) {
            "countTable: неожиданная таблица '$table'"
        }
        var count = 0L
        backend.query("SELECT COUNT(*) FROM $table", emptyList()) { row ->
            count = (row[0] as? Long) ?: 0L
        }
        return count
    }

    private fun settingValue(key: String): String? {
        var result: String? = null
        backend.query("SELECT value FROM settings WHERE key=?", listOf(key)) { row ->
            result = row[0] as? String
        }
        return result
    }

    private fun dbIsEmpty(): Boolean =
        countTable("messages") == 0L && countTable("settings") == 0L

    /**
     * Перенести chats.json в SQLite, если база пуста и есть JSON. Успех →
     * флаг __migrated_json + переименование JSON в .migrated (резерв сохранён).
     * Сбой транзакции → rollback, JSON нетронут (повтор в следующий запуск).
     */
    private fun migrateFromJsonIfNeeded() {
        if (settingValue("__migrated_json") == "1") return
        if (!dbIsEmpty()) return
        val archive = loadFromJson() ?: return   // нет JSON — чистая установка
        try {
            backend.transaction {
                writeAll(archive)
                insertSetting("__migrated_json", "1")
            }
            if (file.exists()) {
                if (migratedFile.exists()) migratedFile.delete()
                if (!file.renameTo(migratedFile)) {
                    // Флаг уже установлен — JSON молча игнорировался бы вечно;
                    // сообщаем явно (ревью 0.11.0, finding 10)
                    Diagnostics.log("ChatStore: chats.json не переименован в .migrated — останется на диске (миграция выполнена)")
                }
            }
            Diagnostics.log("ChatStore: chats.json мигрирован в ${dbFile.name}")
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: транзакция миграции не удалась — JSON нетронут: ${e.message}")
        }
    }

    // ---- Публичный API ----

    /** Предыдущая load() упала (напр. транзиентная SQL-ошибка чтения): save()
     *  не должен выполнять полную замену writeAll — иначе пустой Archive, с
     *  которым работает сессия, стёр бы всю БД (историю + настройки).
     *  Сбрасывается успешной загрузкой (ревью 0.11.0, finding 6). */
    private var loadFailed = false

    fun load(): Archive {
        return try {
            if (!ensureSchema()) {
                // БД не открыта (дешифровка/распознавание — долг D2):
                // loadFailed — save пропускается, данные на диске целы
                loadFailed = true
                return Archive()
            }
            migrateFromJsonIfNeeded()
            val archive = readArchive()
            loadFailed = false
            archive
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: load error: ${e.message}")
            loadFailed = true
            Archive()
        }
    }

    fun save(archive: Archive) {
        if (loadFailed) {
            Diagnostics.log("ChatStore: save пропущен — предыдущая load() упала, полная замена стёрла бы БД (защита от потери данных)")
            return
        }
        saveInternal(archive)
    }

    /** сама запись (схема + транзакция). Отделена от save(): дебаунс-путь
        (scheduleSave → writePending) вызывает её из потока chatstore-write. */
    private fun saveInternal(archive: Archive) {
        try {
            if (!ensureSchema()) return
            backend.transaction { writeAll(archive) }
            // Долг D2: контейнер синхронизируется после каждой записи
            syncContainer()
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: save error: ${e.message}")
        }
    }

    /**
     * Дебаунс-запись горячего пути (паритет с macOS serial-очередь + 0.6 с):
     * хранится последний снимок Archive, запись планируется через
     * PERSIST_DEBOUNCE_MS после ПЕРВОГО события всплеска (окно ограничено —
     * непрерывный поток не голодает записью). Запись — в демоне
     * chatstore-write; следующий scheduleSave после старта записи
     * открывает новое окно.
     */
    fun scheduleSave(archive: Archive) {
        if (closed) return // хранилище закрыто (сервис уничтожен) — пишем молча
        synchronized(this) {
            pendingArchive = archive
            if (pendingTask != null) return
            try {
                pendingTask = writeScheduler.schedule(
                    { writePending() }, PERSIST_DEBOUNCE_MS, TimeUnit.MILLISECONDS)
            } catch (e: Exception) {
                // Планировщик уже остановлен (гонка с close) — пишем синхронно
                pendingTask = null
                val a = pendingArchive
                pendingArchive = null
                if (a != null) save(a)
            }
        }
    }

    /** Отложенная запись (поток планировщика или flushPending). Работа с БД —
        ВНЕ лока ChatStore: запись не блокирует scheduleSave/save. */
    private fun writePending() {
        val archive = synchronized(this) {
            pendingTask = null
            val a = pendingArchive
            pendingArchive = null
            a
        } ?: return
        saveInternal(archive)
    }

    /** Сбросить отложенную запись синхронно в потоке вызова — перед close()
        (уничтожение сервиса: последний всплеск событий гарантирован на диске). */
    fun flushPending() {
        val task = synchronized(this) { pendingTask }
        task?.cancel(false)
        writePending()
    }

    /** Закрыть хранилище: сбросить отложенную запись, остановить
     *  планировщик, закрыть БД. Идемпотентно (MeshtasticService.onDestroy). */
    fun close() {
        synchronized(this) {
            if (closed) return
            closed = true
        }
        flushPending()
        writeScheduler.shutdown()
        try {
            if (!writeScheduler.awaitTermination(2, TimeUnit.SECONDS)) {
                Diagnostics.log("ChatStore: close — планировщик не завершился за 2 с")
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        // Долг D2: последняя синхронизация контейнера (best-effort — если
        // рабочий файл менялся после последней точки записи)
        syncContainer()
        // Бэкенд мог не открываться (сервис уничтожен до первого доступа
        // к БД — ленивое открытие)
        backendRef?.close()
    }

    // ---- Чтение JSON (источник миграции: старый формат chats.json) ----

    /** Корень основного файла или откат на .bak (ROADMAP 1.5 — для миграции). */
    private fun readRoot(): JSONObject? {
        runCatching { file.readText() }.getOrNull()?.let { text ->
            runCatching { JSONObject(text) }.getOrNull()?.let { return it }
        }
        return runCatching { backupFile.readText() }.getOrNull()?.let { JSONObject(it) }
    }

    private fun loadFromJson(): Archive? {
        val archive = Archive()
        try {
            val root = readRoot() ?: return null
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
            return archive
        } catch (e: Exception) {
            Diagnostics.log("ChatStore: loadFromJson error: ${e.message}")
            return null
        }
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
