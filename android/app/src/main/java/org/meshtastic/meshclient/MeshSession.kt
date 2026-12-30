package org.meshtastic.meshclient

import android.os.Handler
import android.os.Looper
import org.meshtastic.meshc.MeshCBridge
import java.io.File
import java.util.Date
import java.util.concurrent.ConcurrentHashMap
import kotlin.random.Random
import kotlin.math.roundToInt

/** Отложенная задача (retry конфигурации, refresh после admin-операций) */
fun interface DelayScheduler {
    /** Возвращает canceller */
    fun schedule(delayMs: Long, block: () -> Unit): () -> Unit
}

/** Дефолтный планировщик — main looper */
fun mainLooperScheduler(): DelayScheduler = DelayScheduler { delayMs, block ->
    val handler = Handler(Looper.getMainLooper())
    val runnable = Runnable { block() }
    handler.postDelayed(runnable, delayMs)
    val canceller: () -> Unit = { handler.removeCallbacks(runnable) }
    canceller
}

/**
 * Протокольная сессия Meshtastic (порт MeshSession.swift).
 *
 * Поток: handleFromRadioBytes → MeshCBridge.nativeDecodeFromRadio (JNI →
 * C-ядро) → MeshEventParser.parse → applyEvent. Синхронная обработка под
 * synchronized(this); в приложении вызывается из main-потока (колбэки BLE
 * постятся на main), в тестах — напрямую.
 *
 * Кодирование исходящих — через MeshCBridge (C-ядро), как в macOS-версии
 * (инкремент 2 + этап 2 Android-порта): protobuf в клиенте отсутствует.
 */
class MeshSession(
    private val transport: Transport,
    private val store: ChatStore? = null,
    private val scheduler: DelayScheduler = mainLooperScheduler(),
    /** Часы rate-limitera (S9): инъектируемы для детерминированных JVM-тестов */
    private val rateClock: () -> Long = { System.currentTimeMillis() },
    /** Снимок архива, загруженный сервисом при старте ВНЕ main-потока:
        init сессии не делает I/O — состояние восстанавливается из снимка
        (ROADMAP техдолг: «load() при старте вне main-потока»; async-старт
        MeshtasticService). null — сессия загружает стор сама (тесты,
        прямое конструирование). */
    preloadedArchive: ChatStore.Archive? = null,
) {

    /** BLE-транспорт (в продакшене — MeshtasticBle; в тестах — fake) */
    fun interface Transport {
        fun send(data: ByteArray)
    }

    // MARK: Состояние (всё под synchronized(this))

    @Volatile var connected: Boolean = false

    /** Идёт принудительный перезапрос базы узлов с рации (кнопка «Обновить») */
    @Volatile var refreshingNodes: Boolean = false
        private set
    @Volatile var myNodeNum: UInt = 0u
        private set
    @Volatile var configReady: Boolean = false
        private set
    @Volatile var statusText: String = "Ожидание подключения"
        private set
    @Volatile var lastError: String? = null
        private set
    @Volatile var firmwareVersion: String? = null
        private set
    @Volatile var bluetoothInfo: RadioBluetoothInfo? = null
        private set
    @Volatile var loraInfo: RadioLoraInfo? = null
        private set
    @Volatile var positionFixed: Boolean? = null
    /** Быстрые заготовки сообщений рации (CannedMessageModule): список,
        распарсенный из строки через '|' (админ-поле рации, лимит ~200
        символов). Кнопка «быстрый ответ» в чатах; редактирование — настройки
        устройства. Кэш сессии: загружается get-запросом по требованию */
    @Volatile var cannedMessages: List<String> = emptyList()
        private set
    /** Идёт загрузка/установка быстрых сообщений (UI: индикатор, блокировка) */
    @Volatile var cannedMessagesBusy: Boolean = false
        private set

    /** Кэши конфигов модулей рации (AdminMessage{get_module_config_response}):
        телеметрия / соседи / store-forward / внешнее уведомление. Загружаются
        по требованию (refreshModuleConfig); сбрасываются при подключении
        (config-дамп содержит только Config, не ModuleConfig). Редактирование —
        copy-modify-send: set отправляет полную секцию (прошивка заменяет её
        целиком и перезагружает рацию ~7 c после ACK). Порт macOS-версии */
    @Volatile var telemetryConfig: ModuleTelemetryConfig? = null
        private set
    @Volatile var neighborInfoConfig: ModuleNeighborInfoConfig? = null
        private set
    @Volatile var storeForwardConfig: ModuleStoreForwardConfig? = null
        private set
    @Volatile var externalNotificationConfig: ModuleExternalNotificationConfig? = null
        private set
    /** Позиционные настройки (PositionConfig, config.proto): приходят из
        config-дампа при подключении и из ответа get_config{position};
        сбрасываются при подключении (дампа заполняет заново) */
    @Volatile var positionConfig: RadioPositionConfig? = null
        private set
    /** Идёт get/set конфига модуля (UI: индикатор, блокировка) */
    @Volatile var moduleConfigBusy: Boolean = false
        private set

    /** Диагностика: модель железа своей ноды уже залогирована (однократно) */
    private var ownHwLogged = false
        private set
    @Volatile var manualPosition: ManualPosition? = null
        private set
    /** GPS телефона для своей ноды: настройка пользователя (Настройки →
        Координаты). Когда включена, фикс GPS телефона становится позицией
        своей ноды (карта, список, карточка, расстояния) с приоритетом над
        рацией и ручной позицией; позиция своей ноды от рации блокируется,
        чтобы её не перезатирало. */
    @Volatile var phoneGpsEnabled: Boolean = false
        private set
    /** Последний фикс GPS телефона (null — нет фикса / GPS выключен). */
    @Volatile var phoneGpsFix: PhoneGpsFix? = null
        private set
    /** Ошибка GPS телефона (нет разрешения / геолокация выключена) — для UI;
        null — ошибки нет. */
    @Volatile var phoneGpsError: String? = null
        private set
    /** Показывать позиционные рассылки каналов как сообщения в чатах
        каналов. По умолчанию выключено: broadcast-позиции нод только
        обновляют их позицию на карте (как в официальном клиенте Meshtastic) —
        авто-рассылки прошивки не заспамляют чаты каналов. Личные позиции
        (POSITION_APP в личный чат) показываются всегда. Персистится
        в ChatStore (Настройки → Геопозиции в чатах). */
    @Volatile var showChannelPositions: Boolean = false
        private set
    @Volatile var deviceInfo: DeviceInfo = DeviceInfo()
        private set

    /** Фикс GPS телефона (координаты + точность, м + время). */
    data class PhoneGpsFix(
        val latitude: Double,
        val longitude: Double,
        val accuracy: Float,
        val time: Date = Date(),
    )

    /** Колбэк входящего сообщения (уведомления foreground-сервиса);
         convKey: "node:<peer>" или "chan:<index>" */
    var onIncomingMessage: ((message: ChatMessage, convKey: String) -> Unit)? = null

    /** Колбэк завершения трассировки (имя ноды, текст результата):
        уведомление через MeshtasticService — при построении маршрута,
        финальном таймауте (все попытки исчерпаны) и NAK */
    var onTracerouteFinished: ((nodeName: String, body: String) -> Unit)? = null

    /** Колбэк алерта ноды (батарея ниже порога / нода не слышна N часов):
        уведомление через MeshtasticService (порт Notifier.notifyAlert macOS) */
    var onAlert: ((nodeName: String, body: String, nodeNum: UInt) -> Unit)? = null

    /** Разговор, открытый в UI сейчас (null — не открыт): входящие в него
         не считаются непрочитанными. Ставится/снимается экранами чата. */
    @Volatile
    var activeConvKey: String? = null
        private set

    /** UI-слушатель (компонентный мост): состояние изменилось.
        Вызывается на потоке изменения; мост постит на main. */
    var onChange: (() -> Unit)? = null

    private fun notifyChanged() {
        onChange?.invoke()
    }

    private var wantConfigID: UInt = 0u
    private var configPacketsReceived = 0
    private var configRetryCount = 0
    private var configRetryCancel: (() -> Unit)? = null
    private var configRefreshCancel: (() -> Unit)? = null
    /** Страховка от зависшего перезапроса базы узлов (таймаут 30 с) */
    private var nodeDbRefreshCancel: (() -> Unit)? = null
    /** Идущие traceroute-запросы: packetID → номер ноды */
    private val pendingTraceroutes = mutableMapOf<UInt, UInt>()
    /** Идущие запросы уровня приёма («ping»): packetID → номер ноды */
    private val pendingRxLevels = mutableMapOf<UInt, UInt>()
    /** Таймауты запросов уровня приёма: нода → canceller */
    private val rxLevelTimeouts = mutableMapOf<UInt, () -> Unit>()
    /** Попытки запроса уровня приёма на ноду (авто-повтор при таймауте):
        в загруженной mesh-сети запрос/ответ могут потеряться на промежуточном
        хопе — вторая волна flooding повышает шанс доставки multi-hop цели */
    private val rxLevelAttempts = mutableMapOf<UInt, Int>()
    /** Ноды, чей ping-пакет засвидетельствован в эфире (implicit ACK нашей
        рации — пакет ретранслирован): для диагностики сообщения таймаута
        («пакет пошёл, но нода не ответила» vs «нода, похоже, офлайн») */
    private val rxLevelPropagationSeen = mutableSetOf<UInt>()
    /** Попытки отправки traceroute на ноду (авто-повтор при таймауте):
        в загруженной mesh-сети однократная доставка ненадёжна — implicit
        ACK рации останавливает её ретрансляции после первого ретранслированного
        узла, а ответ цели ретранслируется лишь ограниченное число раз */
    private val tracerouteAttempts = mutableMapOf<UInt, Int>()
    /** Таймауты traceroute: нода → canceller (масштабированный таймаут —
        нода офлайн, см. tracerouteTimeoutMs) */
    private val tracerouteTimeouts = mutableMapOf<UInt, () -> Unit>()

    private val nodes = mutableMapOf<UInt, MeshNode>()
    private val channels = mutableMapOf<Int, ChannelInfo>()
    private val conversations = mutableMapOf<UInt, MutableList<ChatMessage>>()
    private val channelMessages = mutableMapOf<Int, MutableList<ChatMessage>>()
    private val reactions = mutableMapOf<String, MutableList<Reaction>>()
    /** Счётчики непрочитанных ("node:N"/"chan:N" → count); персистятся */
    private val unreadCounts = mutableMapOf<String, Int>()
    /** Курсоры пагинации истории (0.16.0 §1): conv_key → rowid самой старой
     *  загруженной строки (окно load() + страницы loadOlderMessages); не
     *  персистятся — восстанавливаются из Archive.messageCursors.
     *  ConcurrentHashMap: UI-поток (hasMoreHistory/loadOlderPage) читает и
     *  пишет карту concurrently с потоком пакетов (removeNode ACK — под
     *  замком); обычная LinkedHashMap дала бы гонку (ревью 30.12, P3) */
    private val messageCursors = ConcurrentHashMap<String, Long>()
    /** Настройки нод (персистятся + зеркалируются на рацию admin-операциями) */
    private val favoriteNodes = mutableSetOf<UInt>()
    private val ignoredNodes = mutableSetOf<UInt>()
    private val mutedNodes = mutableSetOf<UInt>()
    /** Заглушённые каналы (локальная настройка + персист в ChatStore):
        без уведомлений, сообщения остаются в истории и непрочитанных.
        У каналов нет admin-mute на рации — в отличие от mutedNodes
        (порт mutedChannels macOS) */
    private val mutedChannels = mutableSetOf<Int>()
    /** Настройки алертов нод (Настройки → Алерты): батарея ниже порога /
        нода не слышна N часов; персистятся в ChatStore (порт macOS) */
    @Volatile var alertsEnabled: Boolean = true
        private set
    @Volatile var alertsFavoritesOnly: Boolean = true
        private set
    @Volatile var batteryAlertThreshold: Int = 20
        private set
    @Volatile var notHeardAlertHours: Int = 24
        private set
    /** Уведомлять о новых нодах в сети («появилась»): первый NodeInfo после
        завершения загрузки базы. knownNodes персистится между сессиями —
        дамп базы при переподключении молчит, шторма уведомлений нет
        (порт macOS) */
    @Volatile var notifyAboutNewNodes: Boolean = true
        private set
    /** Уведомлять о пропавших нодах («не слышна N часов»): отдельный
        переключатель алерта «не слышна» (батарея — под общим вкл/выкл) */
    @Volatile var notHeardAlertEnabled: Boolean = true
        private set
    /** Ноды с активным алертом (батарея / не слышна): дедупликация,
        перезарядка при восстановлении условия */
    private val alertedBattery = mutableSetOf<UInt>()
    private val alertedNotHeard = mutableSetOf<UInt>()
    /** Номера нод, замеченные за все сессии (дедупликация «появилась») */
    private val knownNodes = mutableSetOf<UInt>()
    /** За дамп базы добавлены незнакомые ноды — персистить knownNodes
        на config_complete (одна запись на дамп) */
    private var knownNodesDirty = false
    /** Локальные заметки нод (номер → текст): метки «чья это нода» в сети
        на сотни нод; персистятся в ChatStore (порт nodeNotes macOS) */
    private val nodeNotes = mutableMapOf<UInt, String>()

    // Корреляция доставки
    private val pendingAcks = mutableMapOf<UInt, UInt>()          // packetID → nodeNum
    /** Таймауты ACK (долг S6): packetID → canceller (scheduler.schedule) */
    private val ackTimeouts = mutableMapOf<UInt, (() -> Unit)?>()

    // Rate-limit исходящих (S9): прошивка троттлит per portnum (TEXT 2 с /
    // POSITION 10 с / TRACEROUTE 30 с; превышение — NAK RATE_LIMIT_EXCEEDED=38).
    // Текст/реакции/позиция: очередь (не теряются, статус честный);
    // traceroute/rx-level: отказ со статусом (интерактивная семантика).
    // rateGate переживает переподключения: состояние лимитера прошивки
    // (PhoneAPI) тоже не сбрасывается reconnect'ом.
    private val rateGate = SendRateGate(clock = rateClock)
    /** Очередь отложенных отправок per portnum (drain ждёт окна прошивки) */
    private val deferredSends = mutableMapOf<UInt, MutableList<ByteArray>>()

    /** Отправка в очереди офлайна (0.13.0 §2) — паритет с macOS OfflineSend.
        НЕ регистрируется в pendingAcks — failPendingOnDisconnect не валит
        очередь (в этом смысл фичи). v1: только в памяти. */
    private data class OfflineSend(
        val packetID: UInt,
        val nodeNum: UInt,
        /** Канал для текста канала (-1 — личный) — 0.15.0 §3: персист
         *  очереди (conv_id в таблице offline_sends) */
        val channelIndex: Int,
        val needsAck: Boolean,
        val portnum: UInt,
        val data: ByteArray,
        val queueNote: String,
    )
    private val offlineSends = mutableListOf<OfflineSend>()

    /** Число сообщений в офлайн-очереди (паритет macOS offlineQueueCount) */
    @Volatile
    var offlineQueueCount: Int = 0
        private set
    /** Canceller drain-задачи per portnum (одна на portnum; гаснет при пустой очереди) */
    private val rateLimitDrains = mutableMapOf<UInt, (() -> Unit)?>()

    /** Глубина очереди отложенных отправок portnum (S9) — виден JVM-тестам */
    internal fun rateLimitedQueueDepth(portnum: UInt): Int = synchronized(this) {
        deferredSends[portnum]?.size ?: 0
    }
    /** Дедупликация входящих POSITION_APP: нода → (lat_i, lon_i, время).
        Авто-рассылки позиции прошивки и дублирующая доставка (MQTT+LoRa)
        не должны заспамить чат: та же нода с теми же координатами в течение
        5 минут в чат повторно не добавляется */
    private val lastPositionMessages = mutableMapOf<UInt, Triple<Int, Int, Date>>()
    private val adminRequests = mutableMapOf<UInt, String>()      // packetID → описание
    /** packetID ожидающего ответа get_canned (корреляция ADMIN_APP-ответа) */
    private var pendingCannedGet: UInt? = null
    /** Таймер ожидания ответа на get_canned (canceller; страховка от
        «зависшей» загрузки — рация может не ответить) */
    private var cannedGetTimeout: (() -> Unit)? = null
    /** packetID установки быстрых сообщений (ожидание ACK/NAK в adminRequests) */
    private var pendingCannedSet: UInt? = null
    /** Таймер ожидания ACK/NAK установки быстрых сообщений (P3-хвост ревью
        06: при потере ACK busy повисал бы навсегда — 10 с, симметрично
        таймауту get; рация могла применить set, поэтому статус — «нет
        подтверждения», а не «рация не ответила»). Порт MeshSession.swift */
    private var cannedSetTimeout: (() -> Unit)? = null
    /** packetID ожидающего ответа get_module_config/get_config (корреляция
        ADMIN_APP-ответа по kind секции; один get одновременно) */
    private var pendingModuleGet: Pair<UInt, ModuleConfigKind>? = null
    /** Таймер ожидания ответа на get конфига модуля (canceller; страховка —
        рация может не ответить: UI не должен висеть в «загрузке») */
    private var moduleGetTimeout: (() -> Unit)? = null
    /** packetID ожидания ACK/NAK установки конфига модуля (в adminRequests) */
    private var pendingModuleSet: Pair<UInt, ModuleConfigKind>? = null
    /** Таймаут ожидания ACK/NAK установки конфига модуля (P3-хвост ревью 06:
        страховка от потерянного ACK — обычно после ACK рация перезагружается
        и обрыв чистит pending; 10 с, симметрично таймауту get) */
    private var moduleSetTimeout: (() -> Unit)? = null
    /** Отложенный best-effort перезапрос модуля после ACK (canceller):
        прошивка может клампит значения; при обрыве — отменяется */
    private var moduleSetRefresh: (() -> Unit)? = null
    private val reactionPackets = mutableMapOf<UInt, Pair<String, UInt>>() // packetID → (convKey, targetID)
    /** packetID операции над нодой → (вид, узел): rollback/commit по ACK/NAK */
    private val nodeOps = mutableMapOf<UInt, Pair<NodeOpKind, UInt>>()

    private var sendChannelIndex = 0

    init {
        store?.let { s ->
            synchronized(this) {
                // Снимок от сервиса (async-старт) — без I/O в init; иначе
                // сессия грузит стор сама (тесты, прямое конструирование)
                val archive = preloadedArchive ?: s.load()
                conversations.putAll(archive.direct)
                channelMessages.putAll(archive.channels)
                reactions.putAll(archive.reactions)
                unreadCounts.putAll(archive.unread)
                messageCursors.putAll(archive.messageCursors)
                favoriteNodes.addAll(archive.favorites)
                ignoredNodes.addAll(archive.ignored)
                mutedNodes.addAll(archive.muted)
                mutedChannels.addAll(archive.channelMuted)
                alertsEnabled = archive.alertsEnabled
                alertsFavoritesOnly = archive.alertsFavoritesOnly
                batteryAlertThreshold = archive.batteryAlertThreshold
                notHeardAlertHours = archive.notHeardAlertHours
                notifyAboutNewNodes = archive.notifyAboutNewNodes
                notHeardAlertEnabled = archive.notHeardAlertEnabled
                knownNodes.addAll(archive.knownNodes)
                nodeNotes.putAll(archive.notes)
                // Ручная позиция переживает перезапуск приложения/сервиса:
                // координаты из настроек остаются в силе (жёсткая фиксация
                // и позиции для списка/карты/расстояний — без ожидания
                // broadcast-пакетов рации); к своей ноде применяется при
                // получении my_info (см. applyEvent)
                manualPosition = archive.manualPosition
                // Настройка «GPS телефона для своей ноды» переживает
                // перезапуск (сервис автостартит локатор при включении)
                phoneGpsEnabled = archive.phoneGpsEnabled
                showChannelPositions = archive.showChannelPositions
                // Ноды с известными позициями из БД (таблица nodes) — доступны
                // ещё до подключения к рации; дамп node_info при подключении
                // обновляет их (порт macOS MeshSession init)
                archive.nodes?.let { nodes.putAll(it) }
                // Конфигурация каналов из БД (0.13.1): имена/роли без PSK —
                // список каналов доступен до подключения; при подключении
                // очищается (новый дамп — паритет с nodes)
                archive.channelInfos?.let { channels.putAll(it) }
                // Офлайн-очередь отправки (0.15.0 §3): переживает рестарт
                // приложения — восстанавливаем из архива (без I/O в init:
                // preloadedArchive уже содержит очередь); при подключении
                // flush обычным путём (rate gate S9; личный текст —
                // pendingAcks + ACK-таймаут). Статусы сообщений уже в архиве
                if (archive.offlineSends.isNotEmpty()) {
                    archive.offlineSends.forEach { rec ->
                        offlineSends.add(OfflineSend(
                            packetID = rec.packetID,
                            nodeNum = if (rec.convKind == "node") rec.convID.toUInt() else 0u,
                            channelIndex = if (rec.convKind == "chan") rec.convID.toInt() else -1,
                            needsAck = rec.needsAck,
                            portnum = rec.portnum,
                            data = rec.data,
                            queueNote = rec.queueNote,
                        ))
                    }
                    offlineQueueCount = offlineSends.size
                    statusText = "В очереди: $offlineQueueCount сообщ. (после перезапуска) — отправлю при подключении"
                    Diagnostics.log("offline: очередь восстановлена — $offlineQueueCount [MeshC]")
                }
            }
        }
    }

    // MARK: Снапшоты для UI

    /** Узлы: слышимые за час первыми (по свежести), остальные по имени */
    fun nodesSnapshot(): List<MeshNode> = synchronized(this) {
        nodes.values
            .filter { it.num != myNodeNum }
            .sortedWith(
                compareByDescending<MeshNode> { favoriteNodes.contains(it.num) }
                    // Избранные — всегда первыми (порт macOS visibleNodes)
                    .thenByDescending { it.isRecentlyHeard() }
                    // 0L, не 0: `time` — Long; Int-литерал боксился как Integer
                    // и при сравнении с Long давал ClassCastException (краш
                    // вкладки «Узлы» при смешанных null/не-null lastHeard)
                    .thenByDescending { it.lastHeard?.time ?: 0L }
                    .thenBy { it.displayName.lowercase() }
            )
    }

    fun channelsSnapshot(): List<ChannelInfo> = synchronized(this) {
        channels.values.sortedBy { it.index }
    }

    /** Индексы каналов с историей сообщений — для каналов-заглушек в списке
        (порт macOS visibleChannels: история есть, конфигурация не пришла) */
    fun channelsWithHistory(): List<Int> = synchronized(this) {
        channelMessages.keys.sorted()
    }

    // MARK: Паритет-снапшот (волна 1: docs/analysis/09 §3.1.3)

    /** Детерминированный снапшот состояния сессии — паритет-харнесс
        (зеркало MeshSession+Snapshot.swift, macOS; контракт — Tests/
        Scenarios/README.md): без wall-clock-полей и локализованных строк;
        координаты — целые lat_i/lon_i (единицы 1e-7); float — "%.6g";
        статусы — lowercase. Раннер (ParityScenarioTest) сверяет со
        золотым файлом Tests/Scenarios/expected/<имя>.json. */
    fun snapshotJson(): String = synchronized(this) {
        val sb = StringBuilder()
        sb.append("{")
        // channels (сортировка по индексу)
        sb.append("\"channels\":[")
        channels.values.sortedBy { it.index }.forEachIndexed { i, ch ->
            if (i > 0) sb.append(",")
            sb.append("{\"index\":${ch.index}")
            sb.append(",\"name\":${jsonString(ch.name)}")
            sb.append(",\"role\":${ch.roleRaw}")
            sb.append(",\"psk_hex\":${jsonString(ch.psk.joinToString("") { "%02x".format(it) })}")
            sb.append(",\"uplink\":${ch.uplinkEnabled}}")
        }
        sb.append("],")
        // chats (ключи "node:<num>"/"chan:<idx>", сортировка; сообщения —
        // в порядке поступления)
        sb.append("\"chats\":{")
        val chatKeys = mutableListOf<Pair<String, List<ChatMessage>>>()
        conversations.forEach { (num, msgs) ->
            if (msgs.isNotEmpty()) chatKeys.add("node:$num" to msgs)
        }
        channelMessages.forEach { (idx, msgs) ->
            if (msgs.isNotEmpty()) chatKeys.add("chan:$idx" to msgs)
        }
        chatKeys.sortBy { it.first }
        chatKeys.forEachIndexed { ci, (key, msgs) ->
            if (ci > 0) sb.append(",")
            sb.append("${jsonString(key)}:[${snapshotMessages(msgs)}]")
        }
        sb.append("},")
        sb.append("\"connected\":$connected,")
        sb.append("\"config_ready\":$configReady,")
        sb.append("\"canned\":[${cannedMessages.joinToString(",") { jsonString(it) }}],")
        // busy-флаг canned-цикла: доказывает, что таймаут get_canned фаерил
        // (иначе busy висит true — сценарий 14-canned-timeout)
        sb.append("\"canned_busy\":$cannedMessagesBusy,")
        sb.append("\"my_node_num\":$myNodeNum,")
        // node_prefs (сортированные списки)
        sb.append("\"node_prefs\":{\"favorites\":[${u32Sorted(favoriteNodes)}],")
        sb.append("\"ignored\":[${u32Sorted(ignoredNodes)}],")
        sb.append("\"muted\":[${u32Sorted(mutedNodes)}]},")
        // nodes (сортировка по номеру)
        sb.append("\"nodes\":[")
        nodes.entries.sortedBy { it.key }.forEachIndexed { ni, (num, node) ->
            if (ni > 0) sb.append(",")
            sb.append(snapshotNode(num, node))
        }
        sb.append("],")
        // офлайн-очередь отправки (0.13.0 §2): число сообщений, ожидающих
        // соединения (контракт паритета — macOS offlineQueueCount)
        sb.append("\"offline_queue\":$offlineQueueCount,")
        // reactions (ключи "node:<num>|<packetID>", сортировка; внутри —
        // по packetID, затем fromNode)
        sb.append("\"reactions\":{")
        reactions.keys.sorted().forEachIndexed { ri, key ->
            if (ri > 0) sb.append(",")
            val list = (reactions[key] ?: emptyList()).sortedWith(
                compareBy({ it.packetID }, { it.fromNode }, { it.emoji })
            )
            sb.append("${jsonString(key)}:[")
            list.forEachIndexed { li, r ->
                if (li > 0) sb.append(",")
                sb.append("{\"emoji\":${jsonString(r.emoji)},\"from\":${r.fromNode},")
                sb.append("\"status\":\"${r.status.name.lowercase()}\"}")
            }
            sb.append("]")
        }
        sb.append("},")
        // unread (сортировка ключей)
        sb.append("\"unread\":{")
        unreadCounts.keys.sorted().forEachIndexed { ui, key ->
            if (ui > 0) sb.append(",")
            sb.append("${jsonString(key)}:${unreadCounts[key] ?: 0}")
        }
        sb.append("}")
        sb.append("}")
        return sb.toString()
    }

    private fun snapshotMessages(msgs: List<ChatMessage>): String {
        val sb = StringBuilder()
        msgs.forEachIndexed { i, m ->
            if (i > 0) sb.append(",")
            // Исходящие: packet_id сессии генерируется случайно — нормализован
            // в 0 (контракт: Tests/Scenarios/README.md); корреляция ACK
            // проверяется статусом сообщения.
            sb.append("{\"packet_id\":${if (m.isIncoming) m.packetID else 0u},\"from\":${m.fromNode},")
            sb.append("\"incoming\":${m.isIncoming},")
            sb.append("\"text\":${jsonString(m.text)},")
            sb.append("\"status\":\"${m.status.name.lowercase()}\",")
            sb.append("\"channel\":${m.channelIndex},")
            sb.append("\"reply_id\":${m.replyID?.toString() ?: "null"},")
            if (m.latitude != null) {
                sb.append("\"lat_i\":${Math.round(m.latitude!! * 1e7)},")
                sb.append("\"lon_i\":${Math.round((m.longitude ?: 0.0) * 1e7)},")
                sb.append("\"alt\":${m.altitude ?: "null"}}")
            } else {
                sb.append("\"lat_i\":null,\"lon_i\":null,\"alt\":null}")
            }
        }
        return sb.toString()
    }

    private fun snapshotNode(num: UInt, node: MeshNode): String {
        val sb = StringBuilder()
        sb.append("{\"num\":$num")
        sb.append(",\"long_name\":${jsonString(node.longName)}")
        sb.append(",\"short_name\":${jsonString(node.shortName)}")
        sb.append(",\"user_id\":${jsonString(node.userID)}")
        sb.append(",\"channel\":${node.channel}")
        sb.append(",\"lat_i\":${node.latitude?.let { Math.round(it * 1e7) } ?: "null"}")
        sb.append(",\"lon_i\":${node.longitude?.let { Math.round(it * 1e7) } ?: "null"}")
        sb.append(",\"alt\":${node.altitude ?: "null"}")
        sb.append(",\"snr\":${node.snr?.let { g6(it) } ?: "null"}")
        sb.append(",\"hops_away\":${node.hopsAway ?: "null"}")
        sb.append(",\"battery\":${node.batteryLevel ?: "null"}")
        sb.append(",\"voltage\":${node.voltage?.let { g6(it) } ?: "null"}")
        sb.append(",\"uptime_seconds\":${node.uptimeSeconds ?: "null"}")
        sb.append(",\"via_mqtt\":${node.viaMqtt}")
        sb.append(",\"traceroute_route\":${node.tracerouteRoute?.let { u32Sorted(it.toSet()) } ?: "null"}")
        sb.append(",\"rx_snr\":${node.rxLevelSnr?.let { g6(it) } ?: "null"}")
        sb.append(",\"rx_rssi\":${node.rxLevelRssi ?: "null"}}")
        return sb.toString()
    }

    private fun u32Sorted(set: Set<UInt>): String = set.sorted().joinToString(",")

    /** "%.6g" + усечение значимых нулей — паритет со Swift g6()
        (Java %g держит хвостовые нули: 8.5 → "8.50000", Swift — "8.5";
        контракт снапшота: Tests/Scenarios/README.md). Значения сценариев —
        простые (без экспоненциальной нотации). */
    private fun g6(f: Float): String {
        var s = String.format(java.util.Locale.US, "%.6g", f.toDouble())
        if (s.contains('.')) {
            while (s.endsWith("0")) s = s.dropLast(1)
            if (s.endsWith(".")) s = s.dropLast(1)
        }
        return s
    }

    /** JSON-экранирование строки (зеркало MeshSession+Snapshot.swift). */
    private fun jsonString(s: String): String {
        val sb = StringBuilder("\"")
        for (ch in s) {
            when {
                ch == '"' -> sb.append("\\\"")
                ch == '\\' -> sb.append("\\\\")
                ch == '\n' -> sb.append("\\n")
                ch == '\r' -> sb.append("\\r")
                ch == '\t' -> sb.append("\\t")
                ch.code < 0x20 -> sb.append("\\u%04x".format(ch.code))
                else -> sb.append(ch)
            }
        }
        sb.append("\"")
        return sb.toString()
    }

    /** Регистрация ошибки извне (скан BLE, геолокация и т.п.) — показывается
        в секции «Устройство и подключение»; сбрасывается на config_complete */
    fun reportExternalError(message: String) {
        synchronized(this) { lastError = message }
        notifyChanged()
    }

    fun conversation(nodeNum: UInt): List<ChatMessage> = synchronized(this) {
        conversations[nodeNum]?.toList() ?: emptyList()
    }

    fun channelConversation(channelIndex: Int): List<ChatMessage> = synchronized(this) {
        channelMessages[channelIndex]?.toList() ?: emptyList()
    }

    /** Снапшот всех личных чатов (номер узла → сообщения) — для «экспорта
        всей истории» (порт macOS session.conversations; копия списков,
        thread-safe). В отличие от conversation(num) отдаёт сразу весь
        словарь, чтобы UI не обходил все ноды по отдельности */
    fun directConversationsSnapshot(): Map<UInt, List<ChatMessage>> = synchronized(this) {
        conversations.mapValues { it.value.toList() }
    }

    fun node(num: UInt): MeshNode? = synchronized(this) { nodes[num] }

    // MARK: Подключение / конфигурация

    fun handleConnectionChanged(connected: Boolean) {
        synchronized(this) {
            this.connected = connected
            if (connected) {
                configReady = false
                refreshingNodes = false
                nodeDbRefreshCancel?.invoke()
                nodeDbRefreshCancel = null
                wantConfigID = 0u
                configPacketsReceived = 0
                configRetryCount = 0
                statusText = "Подключено. Запрашиваю базу узлов…"
                deviceInfo = DeviceInfo(name = deviceInfo.name, connectedAt = Date())
                bluetoothInfo = null
                loraInfo = null
                positionFixed = null
                // Кэши конфигов модулей — сброс (как bluetooth/lora: состояние
                // другой рации не наследуем; positionConfig дампа заполнит
                // заново, модульные — по требованию UI)
                telemetryConfig = null
                neighborInfoConfig = null
                storeForwardConfig = null
                externalNotificationConfig = null
                positionConfig = null
                moduleConfigBusy = false
                pendingModuleGet = null
                moduleGetTimeout?.invoke()
                moduleGetTimeout = null
                pendingModuleSet = null
                moduleSetTimeout?.invoke()
                moduleSetTimeout = null
                moduleSetRefresh?.invoke()
                moduleSetRefresh = null
                // Кэш быстрых сообщений — сброс (как модульные: состояние
                // другой рации не наследуем; UI перезапросит список по
                // требованию, P2.7 — паритет с macOS-сессией)
                cannedMessages = emptyList()
                ownHwLogged = false
                // Известные ноды — сброс (паритет с macOS MeshSession): состояние
                // другой рации не наследуем. Ноды с позициями из БД видны до
                // первого подключения; дамп node_info наполнит их заново. Без
                // этого persist() писал бы в таблицу nodes объединённую карту
                // {ноды рации A, ноды рации B}, и после рестарта на карте были
                // видны ноды двух mesh-сетей (ревью 0.11.0, finding 3).
                nodes.clear()
                requestConfig()
                // Конфигурация каналов — сброс (паритет с nodes: дамп новой
                // рации наполнит заново; записи из БД живут только до
                // подключения, pskKnown=false)
                channels.clear()
                scheduleConfigRetry()
                // Офлайн-очередь (0.13.0 §2): сообщения, набранные без связи,
                // уходят при подключении (rate gate S9 применится на flush)
                flushOfflineQueue()
            } else {
                // Явный лог разрыва (паритет с macOS-сессией)
                Diagnostics.log("MeshSession: соединение разорвано (handleConnectionChanged=false)")
                configRetryCancel?.invoke()
                configRetryCancel = null
                configRefreshCancel?.invoke()
                configRefreshCancel = null
                nodeDbRefreshCancel?.invoke()
                nodeDbRefreshCancel = null
                // Быстрые сообщения: отложенные get/set уже не дождутся
                // ответа — снимаем pending-состояние и таймер (кэш списка
                // остаётся: при переподключении UI перезапросит по требованию)
                cannedGetTimeout?.invoke()
                cannedGetTimeout = null
                cannedSetTimeout?.invoke()
                cannedSetTimeout = null
                pendingCannedGet = null
                pendingCannedSet = null
                cannedMessagesBusy = false
                // Конфиги модулей: отложенные get/set уже не дождутся ответа —
                // снимаем pending-состояние и таймеры (кэши сбросит следующее
                // подключение: состояние другой рации не наследуем)
                moduleGetTimeout?.invoke()
                moduleGetTimeout = null
                moduleSetTimeout?.invoke()
                moduleSetTimeout = null
                moduleSetRefresh?.invoke()
                moduleSetRefresh = null
                pendingModuleGet = null
                pendingModuleSet = null
                moduleConfigBusy = false
                // Очередь отложенных отправок (S9): drain-задачи отменяются,
                // очередь чистится (сообщения в статусе «отправляется» — как
                // и при обрыве в пути к рации; статус обновит следующий дамп/ACK)
                rateLimitDrains.values.forEach { it?.invoke() }
                rateLimitDrains.clear()
                deferredSends.clear()
                // Паритет с macOS failPendingOnDisconnect: пакеты, ждущие
                // ACK/NAK и payload-ответов, уже не дождутся — failed
                // («⏳» не висит навсегда — 1.7/S6; найдено паритет-
                // харнессом, сценарий 15-pending-disconnect)
                failPendingOnDisconnect()
                refreshingNodes = false
                configReady = false
                statusText = "Отключено"
            }
        }
        notifyChanged()
    }

    /** Паритет с macOS failPendingOnDisconnect: при обрыве пакеты, ждущие
     *  ACK/NAK и payload-ответов (canned/module/nodeOps), реестры
     *  корреляции и таймеры ACK чистятся; сообщения/реакции в статусе
     *  «отправляется» помечаются failed. Таймеры отложенных отправок и
     *  pending canned/module снимаются вызывающей стороной (else-ветка
     *  handleConnectionChanged). */
    private fun failPendingOnDisconnect() {
        synchronized(this) {
            if (pendingAcks.isEmpty() && reactionPackets.isEmpty() &&
                adminRequests.isEmpty() && nodeOps.isEmpty()) return
            Diagnostics.log(
                "MeshSession: обрыв — ${pendingAcks.size} ждут ACK, " +
                    "${reactionPackets.size} реакций, ${adminRequests.size} admin, " +
                    "${nodeOps.size} nodeOps → failed",
            )
            for ((packetID, nodeNum) in pendingAcks) {
                updateMessageStatus(packetID, nodeNum, MessageStatus.Failed,
                    "соединение разорвано до ACK")
            }
            pendingAcks.clear()
            ackTimeouts.values.forEach { it?.invoke() }
            ackTimeouts.clear()
            for ((packetID, info) in reactionPackets) {
                updateReactionStatus(info.first, info.second, packetID, MessageStatus.Failed)
            }
            reactionPackets.clear()
            adminRequests.clear()
            nodeOps.clear()
        }
    }

    private fun requestConfig() {
        wantConfigID = randomPacketID()
        val encoded = MeshCBridge.nativeEncodeWantConfigId(wantConfigID.toInt())
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования want_config_id"
            return
        }
        configPacketsReceived = 0
        Diagnostics.log("MeshSession: want_config_id=$wantConfigID [MeshC]")
        transport.send(encoded)
    }

    /** 3 ретрая × 8с; затем — частичный конфиг (что успело прийти) */
    private fun scheduleConfigRetry() {
        configRetryCancel?.invoke()
        configRetryCancel = scheduler.schedule(8_000) {
            synchronized(this) {
                if (!connected || configReady) return@synchronized
                configRetryCount += 1
                if (configRetryCount < 3) {
                    Diagnostics.log("MeshSession: конфиг не загружен, ретрай $configRetryCount")
                    requestConfig()
                    scheduleConfigRetry()
                } else {
                    Diagnostics.log("MeshSession: ретраи конфигурации исчерпаны — частичный конфиг")
                    configReady = true
                    statusText = "Готов (частичная конфигурация)"
                }
            }
        }
    }

    private fun scheduleConfigRefresh() {
        configRefreshCancel?.invoke()
        configRefreshCancel = scheduler.schedule(2_000) {
            synchronized(this) {
                if (!connected) return@synchronized
                Diagnostics.log("MeshSession: обновление конфигурации после admin-операции")
                requestConfig()
            }
        }
    }

    /** Принудительный перезапрос базы узлов с рации (кнопка «Обновить»):
        рация пришлёт полный дамп (my_info + все node_info + каналы +
        config_complete). Повторный запрос игнорируется, пока идёт первый;
        страховка по таймауту — 30 секунд (порт refreshNodes Swift). */
    fun refreshNodes() {
        synchronized(this) {
            if (!connected || refreshingNodes) return
            refreshingNodes = true
            statusText = "Обновляю базу узлов…"
            nodeDbRefreshCancel?.invoke()
            nodeDbRefreshCancel = scheduler.schedule(30_000) {
                synchronized(this) {
                    if (!refreshingNodes) return@synchronized
                    refreshingNodes = false
                    statusText = "База узлов: рация не ответила"
                    Diagnostics.log("MeshSession: перезапрос базы узлов — таймаут")
                }
            }
        }
        Diagnostics.log("MeshSession: ручной перезапрос базы узлов [MeshC]")
        notifyChanged()
        requestConfig()
    }

    // MARK: Входящий поток

    fun handleFromRadioBytes(data: ByteArray) {
        val json = MeshCBridge.nativeDecodeFromRadio(data)
        if (json == null) {
            Diagnostics.log("MeshC: decode failed (${data.size} bytes) — пакет отброшен")
            Diagnostics.log("MeshC: failed packet hex: " +
                data.joinToString(" ") { "%02x".format(it) })
            return
        }
        val event = MeshEventParser.parse(json) ?: return
        synchronized(this) {
            if (!configReady) {
                configPacketsReceived += 1
                statusText = "Загружаю базу узлов… ($configPacketsReceived пакетов)"
            }
            applyEvent(event)
        }
    }

    private fun applyEvent(event: MeshEvent) {
        when (event) {
            is MeshEvent.MyInfo -> {
                Diagnostics.log("MeshSession: my_info, my_node_num=${event.myNodeNum} [MeshC]")
                myNodeNum = event.myNodeNum
                deviceInfo = deviceInfo.copy(
                    nodeNum = event.myNodeNum,
                    rebootCount = event.rebootCount,
                    nodedbCount = event.nodedbCount,
                )
                event.deviceId?.let { deviceInfo = deviceInfo.copy(deviceID = it) }
                event.firmwareEdition?.let {
                    deviceInfo = deviceInfo.copy(firmwareEdition = firmwareEditionLabel(it))
                }
                if (!nodes.containsKey(myNodeNum)) {
                    nodes[myNodeNum] = MeshNode(
                        num = myNodeNum,
                        userID = "!%08x".format(myNodeNum.toLong()),
                    )
                }
                // Ручная позиция (настройки → «Фиксированные координаты»)
                // применяется к своей ноде при каждом подключении: если у
                // рации нет GPS-фикса, координаты берутся только отсюда —
                // список нод, карта, расстояния и карточка работают сразу
                // после переподключения
                // Эффективная позиция своей ноды: GPS телефона (если включён
                // и есть фикс) имеет приоритет над ручной позицией
                if (phoneGpsEnabled) {
                    phoneGpsFix?.let { fix ->
                        nodes[myNodeNum]?.let { myNode ->
                            myNode.latitude = fix.latitude
                            myNode.longitude = fix.longitude
                            Diagnostics.log("MeshSession: my_info applied phoneGps → ${fix.latitude}, ${fix.longitude} [MeshC]")
                        }
                    }
                } else {
                    manualPosition?.let { mp ->
                        nodes[myNodeNum]?.let { myNode ->
                            myNode.latitude = mp.latitude
                            myNode.longitude = mp.longitude
                            mp.altitude?.let { myNode.altitude = it }
                            // Диагностика: применение ручной позиции своей ноде
                            // (единственный писатель позиции без отдельного лога)
                            Diagnostics.log("MeshSession: my_info applied manualPosition → ${mp.latitude}, ${mp.longitude} [MeshC]")
                        }
                    }
                }
            }

            is MeshEvent.NodeInfo -> applyNodeInfo(event)

            is MeshEvent.Channel -> {
                // Пустое имя основного канала (индекс 0) — дефолтное имя
                // прошивки «LongFast» (стандартный primary-канал; так же
                // назывался до очистки конфигурации); остальные каналы —
                // «channel N» (fallback как в macOS)
                val name = event.name.ifEmpty {
                    if (event.index == 0u) "LongFast" else "channel ${event.index}"
                }
                channels[event.index.toInt()] = ChannelInfo(
                    index = event.index.toInt(),
                    name = name,
                    uplinkEnabled = true,
                    roleRaw = event.role.toInt(),
                    pskSize = event.psk.size,
                    psk = event.psk,
                )
                Diagnostics.log("MeshSession: channel ${event.index} '$name' role=${event.role} pskSize=${event.psk.size} [MeshC]")
            }

            is MeshEvent.ConfigComplete -> {
                Diagnostics.log("MeshSession: config_complete_id=${event.id}, ожидали $wantConfigID, узлов=${nodes.size}, каналов=${channels.size} [MeshC]")
                configReady = true
                configRetryCancel?.invoke()
                configRetryCancel = null
                nodeDbRefreshCancel?.invoke()
                nodeDbRefreshCancel = null
                if (refreshingNodes) {
                    refreshingNodes = false
                    statusText = "База узлов обновлена (${nodes.size} узлов)"
                } else {
                    statusText = "Готов к работе"
                }
                // Дамп завершён — персист одной записью: knownNodes (незнакомые
                // ноды) и снимок nodes (имена/позиции/lastHeard обновляются каждым
                // дампом; раньше persist шёл только если во время дампа были
                // новые ноды — тихая mesh-сеть не персистила позиции)
                knownNodesDirty = false
                persist()
                lastError = null
            }

            is MeshEvent.ConfigEvent -> applyConfig(event)

            is MeshEvent.Metadata -> {
                if (event.firmwareVersion.isNotEmpty()) {
                    firmwareVersion = event.firmwareVersion
                    deviceInfo = deviceInfo.copy(firmwareVersion = event.firmwareVersion)
                    Diagnostics.log("MeshSession: metadata, firmware=${event.firmwareVersion} [MeshC]")
                }
            }

            is MeshEvent.MeshPacketEvent -> handlePacketEvent(event)

            MeshEvent.Unknown -> {}
        }
        notifyChanged()
    }

    private fun applyNodeInfo(info: MeshEvent.NodeInfo) {
        // Работаем над «рабочей копией»: экземпляр в карте НЕ мутируем на
        // месте — Compose strong skipping сравнивает параметр-ноду по
        // значению, и мутация того же экземпляра не перерисует открытую
        // NodeInfoPanel (тот же грабли, что в traceroute NAK — там исправлено
        // через copy). Копия даёт Compose изменённый параметр и перерисовку
        // карточки (телеметрия/позиция/имя при открытой панели)
        val node = (nodes[info.nodeNum] ?: MeshNode(
            num = info.nodeNum,
            userID = "!%08x".format(info.nodeNum.toLong()),
        )).copy()
        if (info.longName.isNotEmpty()) node.longName = info.longName
        if (info.shortName.isNotEmpty()) node.shortName = info.shortName
        if (info.userID.isNotEmpty()) node.userID = info.userID
        if (info.lastHeard > 0u) node.lastHeard = Date(info.lastHeard.toLong() * 1000)
        if (info.channel > 0u) node.channel = info.channel

        // Жёсткая блокировка позиции своей ноды: ручная позиция или GPS
        // телефона — координаты от рации её не перезатирают
            val ownLocked = info.nodeNum == myNodeNum && (manualPosition != null || phoneGpsEnabled)
            if (info.latitudeI != null || info.longitudeI != null) {
                if (!ownLocked) {
                    // Старые координаты до изменения: MeshNode — класс, и node
                    // может быть тем же экземпляром, что лежит в карте
                    val oldLat = node.latitude
                    val oldLon = node.longitude
                    info.latitudeI?.let { node.latitude = it / 1e7 }
                    info.longitudeI?.let { node.longitude = it / 1e7 }
                    if (info.nodeNum == myNodeNum) {
                        Diagnostics.log("nodeinfo: own node position → ${node.latitude}, ${node.longitude} [MeshC]")
                    } else if (oldLat != node.latitude || oldLon != node.longitude) {
                        // Диагностика: обновление координат удалённой ноды —
                        // проверка связки «нода A вещает → рация B слышит →
                        // клиент B показывает» (порт macOS)
                        Diagnostics.log("nodeinfo: ${node.displayName} (!%08x) position → %.6f, %.6f [MeshC]"
                            .format(info.nodeNum.toLong(), node.latitude ?: 0.0, node.longitude ?: 0.0))
                    }
                } else {
                    Diagnostics.log("nodeinfo: own node position IGNORED (manual/phone-gps lock)")
                }
            }
        if (!ownLocked && info.altitude != null) node.altitude = info.altitude

        info.snr?.let { if (it != 0f) node.snr = it }
        info.hopsAway?.let { if (it >= 0) node.hopsAway = it.toUInt() }
        node.viaMqtt = info.viaMqtt
        if (info.hasDeviceMetrics) {
            info.batteryLevel?.let { node.batteryLevel = it }
            info.voltage?.let { node.voltage = it }
            info.channelUtilization?.let { node.channelUtilization = it }
            info.airUtilTx?.let { node.airUtilTx = it }
            info.uptimeSeconds?.let { node.uptimeSeconds = it }
        }
        info.hwModel?.let { if (it >= 0) node.hwModelText = HardwareModelLabels.label(it) }
        // Диагностика: железо своей ноды (есть ли GPS-модуль) — однократно
        if (info.nodeNum == myNodeNum && !ownHwLogged && node.hwModelText != null) {
            ownHwLogged = true
            Diagnostics.log("MeshSession: own node hw=${node.hwModelText} [MeshC]")
        }
        info.role?.let { if (it >= 0) node.roleText = roleLabel(it) }
        nodes[info.nodeNum] = node
        // База нод обновлена — проверить алерты (батарея / «не слышна»):
        // после коммита в карту, иначе evaluateNodeAlerts видит старую ноду
        evaluateNodeAlerts()
        // «Появилась»: первый NodeInfo ноды за все сессии (knownNodes
        // персистится). Во время дампа базы — молча (шторма уведомлений
        // нет; персист на config_complete); после — уведомление + немедленный
        // персист. Новые ноды уведомляются вне зависимости от «только
        // избранные» — новая нода ещё не может быть избранной (порт macOS)
        if (knownNodes.add(node.num)) {
            if (configReady && alertsEnabled && notifyAboutNewNodes && node.num != myNodeNum) {
                fireAlert(node, "Новая нода в сети")
                persist()
            } else {
                knownNodesDirty = true
            }
        }
    }

    private fun applyConfig(config: MeshEvent.ConfigEvent) {
        config.bluetoothMode?.let { mode ->
            val fixedPin = config.bluetoothFixedPin ?: 0u
            bluetoothInfo = RadioBluetoothInfo(modeRaw = mode, fixedPin = fixedPin, enabled = true)
            deviceInfo = deviceInfo.copy(
                pairingModeText = pairingModeLabel(mode),
                pairingIsOpen = mode == 2,
            )
            Diagnostics.log("MeshSession: config bluetooth, mode=$mode fixedPin=$fixedPin [MeshC]")
        }
        config.lora?.let { lora ->
            loraInfo = RadioLoraInfo(
                regionRaw = lora.region ?: 0,
                modemPresetRaw = lora.modemPreset ?: 0,
                hopLimit = lora.hopLimit ?: 0u,
                usePreset = lora.usePreset,
                bandwidth = lora.bandwidth,
                spreadFactor = lora.spreadFactor,
                codingRate = lora.codingRate,
                frequencyOffset = lora.frequencyOffset ?: 0f,
                txEnabled = lora.txEnabled,
                txPower = lora.txPower,
                channelNum = lora.channelNum,
                overrideDutyCycle = lora.overrideDutyCycle,
                sx126xRxBoostedGain = lora.sx126xRxBoostedGain,
                overrideFrequency = lora.overrideFrequency ?: 0f,
                paFanDisabled = lora.paFanDisabled,
                ignoreIncoming = lora.ignoreIncoming,
                ignoreMqtt = lora.ignoreMqtt,
                configOkToMqtt = lora.configOkToMqtt,
                femLnaMode = lora.femLnaMode,
                serialHalOnly = lora.serialHalOnly,
                transparentMode = lora.transparentMode,
            )
            Diagnostics.log("MeshSession: config lora, region=${loraInfo?.regionRaw} preset=${loraInfo?.modemPresetRaw} hopLimit=${loraInfo?.hopLimit} txPower=${loraInfo?.txPower} [MeshC]")
        }
        config.positionFixed?.let { positionFixed = it }
        // Диагностика: включён ли fixed_position у рации (почему не вещает
        // позицию: нет GPS-источника и/или выключен fixed_position)
        Diagnostics.log("MeshSession: config position, fixed=${config.positionFixed?.toString() ?: "нет поля"} [MeshC]")
        // PositionConfig из дампа — кэш позиционных настроек (та же секция,
        // что в ответе get_config{position}); fromDump — дамп не снимает
        // pending get (P3-хвост ревью 06)
        config.positionConfig?.let { applyPositionConfigResponse(it, fromDump = true) }
    }

    /** Кэш даунсемплинга heard-events: нода → ts последнего записанного
     *  события (сек). ≤1 события на ноду за HEARD_EVENT_INTERVAL_SEC —
     *  плотный эфир (250+ нод) не засорит таблицу node_heard_events. */
    private val lastHeardEventSec = HashMap<UInt, Long>()

    /** Записать heard-событие (время ↔ активность ноды, v5); даунсемплинг
     *  по кэшу. Вызывается из synchronized-блока handlePacketEvent
     *  (мутация кэша — под тем же замком, thread-safe). */
    private fun recordHeardEvent(nodeNum: UInt, nowSec: Long = System.currentTimeMillis() / 1000) {
        val last = lastHeardEventSec[nodeNum] ?: 0L
        if (nowSec - last < HEARD_EVENT_INTERVAL_SEC) return
        lastHeardEventSec[nodeNum] = nowSec
        store?.addHeardEvent(nodeNum, nowSec)
    }

    /** Heard-события ноды (0.15.0 §2 — UI «активность нод»): свежие первыми
     *  (порт macOS MeshSession.heardEvents) */
    fun heardEvents(nodeNum: UInt, limit: Int = 100): List<ChatStore.HeardEvent> =
        store?.heardEvents(nodeNum, limit) ?: emptyList()

    /** Сэмплы телеметрии ноды (0.15.0 §4 — UI «Тренды»): свежие первыми
     *  (порт macOS MeshSession.telemetrySamples) */
    fun telemetrySamples(nodeNum: UInt, limit: Int = 500): List<ChatStore.TelemetrySample> =
        store?.telemetrySamples(nodeNum, limit) ?: emptyList()

    private fun handlePacketEvent(pkt: MeshEvent.MeshPacketEvent) {
        // S3: любой входящий пакет обновляет lastHeard известной ноды —
        // индикаторы «в эфире»/«слышу за час» и алерт «не слышна N часов»
        // перестают врать для нод, которые только пишут текст (раньше
        // lastHeard фиксировался лишь на дампе конфигурации). Ноды вне базы
        // не создаём: источник сущности нод — node_info (дамп/NODEINFO_APP).
        if (pkt.from != myNodeNum) {
            synchronized(this) {
                nodes[pkt.from]?.let { node ->
                    nodes[pkt.from] = node.copy(lastHeard = Date())
                    // heard-event (v5): время ↔ активность видимых нод —
                    // даунсемплинг ≤1 на ноду за 10 мин (кэш выше);
                    // внутри synchronized — thread-safe
                    recordHeardEvent(pkt.from)
                }
            }
        }
        when (pkt.portnum) {
            MeshEventParser.PORT_TEXT_MESSAGE -> {
                if (pkt.from == myNodeNum) return
                val text = pkt.payload.toString(Charsets.UTF_8)
                // Tapback-реакция: Data.emoji != 0 + reply_id != 0 (формат web/Android)
                val replyID = pkt.replyID?.takeIf { it != 0u }
                if (pkt.emojiFlag != 0u && replyID != null) {
                    val convKey = if (pkt.to == MeshEventParser.BROADCAST_ADDR)
                        "chan:${pkt.channel.toInt()}" else "node:${pkt.from}"
                    addReaction(convKey, replyID,
                        Reaction(emoji = text, fromNode = pkt.from, packetID = pkt.id))
                    Diagnostics.log("reaction: received $text from ${pkt.from} → target $replyID ($convKey)")
                    return
                }
                val msg = ChatMessage(
                    packetID = pkt.id,
                    fromNode = pkt.from,
                    text = text,
                    isIncoming = true,
                    status = MessageStatus.Delivered,
                    channelIndex = pkt.channel.toInt(),
                    replyID = replyID,
                )
                if (pkt.to == MeshEventParser.BROADCAST_ADDR) {
                    appendChannelMessage(msg, pkt.channel.toInt())
                } else {
                    appendMessage(msg, pkt.from)
                }
                val convKey = if (pkt.to == MeshEventParser.BROADCAST_ADDR)
                    "chan:${pkt.channel.toInt()}" else "node:${pkt.from}"
                // Непрочитанные: считаем, если разговор не открыт в UI
                if (convKey != activeConvKey) {
                    unreadCounts[convKey] = (unreadCounts[convKey] ?: 0) + 1
                    Diagnostics.log("unread: $convKey → ${unreadCounts[convKey]}")
                }
                onIncomingMessage?.invoke(msg, convKey)
            }

            MeshEventParser.PORT_ROUTING -> {
                val requestID = pkt.requestID ?: return
                val errorReason = pkt.routingError

                // Доставка моей реакции
                reactionPackets[requestID]?.let { (convKey, targetID) ->
                    reactionPackets.remove(requestID)
                    cancelAckTimeout(requestID)   // 0.15.0: ACK/NAK гасит таймаут реакции
                    val status = if (errorReason != null && errorReason != 0)
                        MessageStatus.Failed else MessageStatus.Delivered
                    updateReactionStatus(convKey, targetID, requestID, status)
                    Diagnostics.log("reaction: ${if (status == MessageStatus.Failed) "NAK" else "ACK"} для пакета $requestID")
                    return
                }

                // Операция над нодой: NAK → откат оптимистичного состояния,
                // ACK → commit (для Remove — стираем кэш ноды и историю чата)
                nodeOps[requestID]?.let { (kind, nodeNum) ->
                    nodeOps.remove(requestID)
                    if (errorReason != null && errorReason != 0) {
                        rollbackNodeOp(kind, nodeNum)
                        lastError = "Рация отклонила операцию над нодой " +
                            "!%08x".format(nodeNum.toLong()) + ": ${routingErrorText(errorReason)}"
                        statusText = "Ошибка операции"
                        Diagnostics.log("nodeop NAK: ${kind.label} $nodeNum: ${routingErrorText(errorReason)}")
                    } else {
                        Diagnostics.log("nodeop ACK: ${kind.label} $nodeNum")
                        if (kind == NodeOpKind.Remove) {
                            nodes.remove(nodeNum)
                            conversations.remove(nodeNum)
                            // Инкрементальная запись (0.16.0 §1): строки чата
                            // стираются явно — полная замена больше не сотрёт
                            // их (иначе история переживёт в БД и вернётся при
                            // следующем load(), вопреки документации removeNode);
                            // курсор выбрасывается вместе с чатом; persist —
                            // порт macOS commitNodeOpOnAck
                            store?.deleteConversationRows("node:$nodeNum")
                            messageCursors.remove("node:$nodeNum")
                            persist()
                        }
                    }
                    return
                }

                // Admin ACK/NAK
                adminRequests[requestID]?.let { adminDesc ->
                    adminRequests.remove(requestID)
                    // Конфиги модулей: свой текст статуса (рация перезагружается
                    // после установки — не «Канал сохранён»)
                    pendingModuleSet?.takeIf { it.first == requestID }?.let { (_, kind) ->
                        pendingModuleSet = null
                        moduleSetTimeout?.invoke()
                        moduleSetTimeout = null
                        moduleConfigBusy = false
                        if (errorReason != null && errorReason != 0) {
                            Diagnostics.log("admin NAK (${kind.label}): ${routingErrorText(errorReason)} [MeshC]")
                            lastError = "Рация отклонила ${kind.label}: ${routingErrorText(errorReason)}"
                            statusText = "Ошибка сохранения: ${kind.label}"
                        } else {
                            Diagnostics.log("admin ACK (${kind.label}) [MeshC]")
                            statusText = "${kind.label}: сохранено — рация скоро перезагрузится"
                            scheduleModuleSetRefresh(kind)
                        }
                        notifyChanged()
                        return
                    }
                    // Быстрые сообщения: свой текст статуса (не «Канал сохранён»)
                    if (requestID == pendingCannedSet) {
                        pendingCannedSet = null
                        cannedSetTimeout?.invoke()
                        cannedSetTimeout = null
                        cannedMessagesBusy = false
                        if (errorReason != null && errorReason != 0) {
                            Diagnostics.log("admin NAK (быстрые сообщения): ${routingErrorText(errorReason)} [MeshC]")
                            lastError = "Рация отклонила быстрые сообщения: ${routingErrorText(errorReason)}"
                            statusText = "Ошибка сохранения быстрых сообщений"
                        } else {
                            Diagnostics.log("admin ACK (быстрые сообщения) [MeshC]")
                            statusText = "Быстрые сообщения сохранены"
                        }
                        notifyChanged()
                        return
                    }
                    if (errorReason != null && errorReason != 0) {
                        Diagnostics.log("admin NAK ($adminDesc): ${routingErrorText(errorReason)} [MeshC]")
                        lastError = "Рация отклонила настройку ($adminDesc): ${routingErrorText(errorReason)}"
                        statusText = "Ошибка сохранения канала"
                    } else {
                        Diagnostics.log("admin ACK ($adminDesc) [MeshC]")
                        statusText = "Канал сохранён"
                    }
                    return
                }

                // Уровень приёма: ACK/NAK на ping-запрос. Ответ ноды —
                // измерение уровня приёма её пакета нашим радио (rx_snr/rx_rssi
                // заполняет прошивка при приёме «для отображения»)
                pendingRxLevels[requestID]?.let { rxNode ->
                    // Implicit ACK от своей же рации (прошивка услышала
                    // ретрансляцию нашего пакета — пакет распространяется по
                    // mesh; from = наша нода или 0). Это НЕ ответ цели: ждём
                    // настоящий ACK/позицию от ноды — pending и таймаут НЕ
                    // снимаем (та же семантика, что у traceroute: «ACK —
                    // pending не снимаем»). Отмечаем распространение для
                    // диагностики таймаута
                    if ((errorReason == null || errorReason == 0) &&
                        (pkt.from == 0u || (myNodeNum != 0u && pkt.from == myNodeNum))
                    ) {
                        rxLevelPropagationSeen.add(rxNode)
                        Diagnostics.log("rx-level: implicit ACK от своей рации (пакет $requestID, from=!%08x) — пакет распространяется, ждём ответ цели [MeshC]"
                            .format(pkt.from.toLong()))
                        return
                    }
                    pendingRxLevels.remove(requestID)
                    rxLevelTimeouts[rxNode]?.invoke()
                    rxLevelTimeouts.remove(rxNode)
                    if (errorReason != null && errorReason != 0) {
                        if (pkt.from == rxNode) {
                            // NAK от самой ноды (например, NO_RESPONSE — «нет
                            // сервиса отвечать»): ноду УСЛЫШАЛИ — её ответ и
                            // есть измерение; для запроса уровня приёма это
                            // не ошибка
                            recordRxLevel(pkt, rxNode)
                            Diagnostics.log("rx-level: NAK от ноды !%08x (%s) — уровень записан [MeshC]"
                                .format(rxNode.toLong(), routingErrorText(errorReason)))
                        } else {
                            // NAK от нашей рации/ретранслятора — ноду не слышали
                            val text = routingErrorText(errorReason)
                            nodes[rxNode]?.let {
                                nodes[rxNode] = it.copy(rxLevelError = text, rxLevelPending = false)
                            }
                            lastError = "Уровень приёма не измерен: $text"
                            statusText = "Уровень приёма не измерен"
                            Diagnostics.log("rx-level: NAK !%08x для пакета $requestID: $text [MeshC]"
                                .format(pkt.from.toLong()))
                        }
                    } else if (pkt.from == rxNode) {
                        // ACK от ноды-получателя — запрос доставлен, уровень
                        // измерен нашим радио при приёме ACK
                        recordRxLevel(pkt, rxNode)
                    } else {
                        Diagnostics.log("rx-level: ACK пакета $requestID от !%08x (не цель запроса) — уровень не записан [MeshC]"
                            .format(pkt.from.toLong()))
                    }
                    return
                }

                // Трассировка: NAK на traceroute-запрос — причина в панель ноды
                pendingTraceroutes[requestID]?.let { trNode ->
                    if (errorReason != null && errorReason != 0) {
                        // NAK — маршрут не построен; pending/таймаут снимаем
                        pendingTraceroutes.remove(requestID)
                        tracerouteTimeouts[trNode]?.invoke()
                        tracerouteTimeouts.remove(trNode)
                        // NAK детерминирован (rate limit/no route/…) —
                        // авто-повтор бессмысленен
                        tracerouteAttempts.remove(trNode)
                        val text = routingErrorText(errorReason)
                        // Новый экземпляр (copy): Compose strong skipping
                        // сравнивает параметр-ноду по значению — мутация
                        // того же экземпляра не перерисует панель
                        nodes[trNode]?.let {
                            nodes[trNode] = it.copy(tracerouteError = text, traceroutePending = false)
                        }
                        lastError = "Маршрут не построен: $text"
                        statusText = "Маршрут не построен"
                        Diagnostics.log("traceroute NAK для пакета $requestID от !%08x: $text [MeshC]"
                            .format(pkt.from.toLong()))
                        // NAK — детерминированный отказ: уведомляем (могли
                        // переключиться из приложения)
                        val nodeName = nodes[trNode]?.displayName
                            ?: "!%08x".format(trNode.toLong())
                        onTracerouteFinished?.invoke(nodeName, "Маршрут не построен: $text")
                    } else {
                        // ACK — запрос доставлен, но RouteDiscovery ещё не пришёл:
                        // pending и таймаут НЕ снимаем (маршрут может прийти позже)
                        Diagnostics.log("MeshSession: traceroute ACK для пакета $requestID (цель !%08x, от !%08x), ждём RouteDiscovery [MeshC]"
                            .format(trNode.toLong(), pkt.from.toLong()))
                    }
                    return
                }
                Diagnostics.log("MeshSession: routing без трекинга: requestID=$requestID, ошибка=$errorReason, from=!%08x [MeshC]".format(pkt.from.toLong()))

                val nodeNum = pendingAcks[requestID] ?: return
                if (errorReason != null && errorReason != 0) {
                    val isRemote = pkt.from != myNodeNum
                    val source = if (pkt.from == myNodeNum) "ЛОКАЛЬНЫЙ (наша рация)"
                    else if (pkt.from == nodeNum) "УДАЛЁННЫЙ (нода-получатель)" else "unknown"
                    Diagnostics.log("routing NAK для пакета $requestID: ${routingErrorText(errorReason)}, источник: $source, from=${pkt.from} [MeshC]")
                    val note = if (isRemote && errorReason == 6)
                        "получатель отклонил: канал/ключ не совпадают"
                    else routingErrorText(errorReason)
                    updateMessageStatus(requestID, nodeNum, MessageStatus.Failed, note)
                } else {
                    Diagnostics.log("routing ACK для пакета $requestID [MeshC]")
                    updateMessageStatus(requestID, nodeNum, MessageStatus.Delivered)
                }
                pendingAcks.remove(requestID)
                cancelAckTimeout(requestID)
            }

            MeshEventParser.PORT_POSITION_APP -> {
                if (pkt.from == myNodeNum && myNodeNum != 0u && manualPosition == null &&
                    !phoneGpsEnabled && pkt.hasPosPayload
                ) {
                    nodes[pkt.from]?.let { myNode ->
                        // Новый экземпляр (copy) — не мутируем на месте
                        // (Compose strong skipping; см. applyNodeInfo)
                        val lat = (pkt.posLatitudeI ?: 0) / 1e7
                        val lon = (pkt.posLongitudeI ?: 0) / 1e7
                        nodes[pkt.from] = myNode.copy(
                            latitude = lat,
                            longitude = lon,
                            altitude = pkt.posAltitude ?: myNode.altitude,
                            lastHeard = Date(),
                        )
                        Diagnostics.log("position: own node updated from POSITION_APP → $lat, $lon [MeshC]")
                    }
                } else if (pkt.from != myNodeNum) {
                    // Уровень приёма — две стороны ping-обмена:
                    // 1) ответ-позиция НАШЕГО запроса (мы пинговали): корреляция
                    //    по request_id/reply_id == id нашего запроса;
                    // 2) входящий ping-запрос (пингуют нас): Data.want_response=true
                    //    (обычные сообщения «📍 геопозиция» его не несут — надёжный
                    //    признак запроса). В обоих случаях позиция-пакет — транспорт
                    //    запроса/измерения: позицию ноды обновляем, но в чат не
                    //    добавляем и не уведомляем (запрос/ответ не должен порождать
                    //    сообщение геопозиции ни у цели, ни у стороны запроса);
                    //    дедуп-трекер не трогаем — штатная рассылка позиции покажется
                    val rxPacketID = pendingRxLevels.entries.firstOrNull {
                        it.value == pkt.from &&
                            (it.key == pkt.requestID || it.key == pkt.replyID)
                    }?.key
                    if (rxPacketID != null) {
                        pendingRxLevels.remove(rxPacketID)
                        rxLevelTimeouts[pkt.from]?.invoke()
                        rxLevelTimeouts.remove(pkt.from)
                        recordRxLevel(pkt, pkt.from)
                        appendPositionMessage(pkt, suppressChat = true)
                        Diagnostics.log("rx-level: получен ответ-позиция на пакет $rxPacketID от !%08x — уровень записан, в чат не добавлен [MeshC]"
                            .format(pkt.from.toLong()))
                    } else if (pkt.wantResponse) {
                        // Входящий ping-запрос уровня приёма (другая нода пингует
                        // нас): позиция в пакете — позиция просящей стороны
                        appendPositionMessage(pkt, suppressChat = true)
                        Diagnostics.log("rx-level: входящий ping-запрос от !%08x — позиция ноды обновлена, в чат не добавлен [MeshC]"
                            .format(pkt.from.toLong()))
                    } else {
                        // Входящая геопозиция другой ноды — сообщение в чат
                        // (личный чат с отправителем или канал)
                        appendPositionMessage(pkt)
                    }
                }
            }

            MeshEventParser.PORT_TELEMETRY -> applyTelemetryPacket(pkt)

            MeshEventParser.PORT_TRACEROUTE -> applyTracerouteResponse(pkt)

            MeshEventParser.PORT_ADMIN -> {
                Diagnostics.log("admin response: ${pkt.payload.size} bytes [MeshC]")
                // Защитный гейт (ревью P1.3): admin-payload-ответы (поля 11/8/6)
                // применяем только от своей рации (pkt.from == myNodeNum; 0 —
                // прошивка без номера узла). AdminMessage маршрутизируется по
                // mesh: чужая нода может прислать такой пакет — применение
                // отравило бы кэш, а последующий copy-modify-send записал бы
                // отравленную секцию на рацию. Порт ADMIN Swift.
                if (pkt.from == myNodeNum || pkt.from == 0u) {
                    // AdminMessage{get_canned_message_module_messages_response=11}:
                    // строка быстрых сообщений через '|'
                    pkt.cannedMessages?.let { applyCannedMessagesResponse(it) }
                    // AdminMessage{get_module_config_response=8}: секция модуля
                    pkt.moduleConfig?.let { applyModuleConfigResponse(it) }
                    // AdminMessage{get_config_response=6}: секция position
                    pkt.positionConfig?.let { applyPositionConfigResponse(it) }
                } else {
                    Diagnostics.log("MeshSession: admin-ответ от ноды ${pkt.from} проигнорирован (ожидали $myNodeNum) [MeshC]")
                }
            }

            MeshEventParser.PORT_NODEINFO -> applyNodeInfoPacket(pkt)
            else -> {
                if (pkt.portnum != 0u) {
                    Diagnostics.log("MeshSession: необработанный portnum ${pkt.portnum} (${pkt.payload.size} bytes) [MeshC]")
                }
            }
        }
    }

    /** Входящий NODEINFO_APP mesh-пакет (portnum 4): payload = User владельца
     * ноды-отправителя. Прошивка (NodeInfoModule) рассылает его периодически
     * (node_info_broadcast_secs), в ответ на запрос и при push изменения
     * профиля; вне дампа конфигурации FromRadio.node_info не отправляется
     * (PhoneAPI), поэтому этот пакет — единственный источник рантайм-данных
     * нод (находка S3). Обновление имени/ID/железа/роли ноды pkt.from +
     * lastHeard; новая нода — создание записи и та же логика knownNodes, что
     * и в пути дампа (алерт «Новая нода в сети»). Порт macOS
     * applyNodeInfoPacket. Доверие pkt.from — то же, что у TEXT_MESSAGE:
     * поле заполняет прошивка по ключу отправителя. */
    private fun applyNodeInfoPacket(pkt: MeshEvent.MeshPacketEvent) {
        if (!pkt.nodeinfoPresent) {
            // Битый User-payload: прошивка такие в телефон не доставляет
            // (phonePayloadIsDecodable), но защита на месте — не применяем
            Diagnostics.log("nodeinfo-packet: User не декодирован от ${pkt.from} — пропускаю [MeshC]")
            return
        }
        if (pkt.from == 0u) return // прошивка без номера узла — не привязать
        val nodeNum = pkt.from
        val existed = nodes.containsKey(nodeNum)
        // Новый экземпляр (copy) — мутация того же не перерисует открытую
        // карточку (Compose strong skipping; тот же паттерн, что в applyNodeInfo)
        val node = (nodes[nodeNum] ?: MeshNode(
            num = nodeNum,
            userID = "!%08x".format(nodeNum.toLong()),
        )).copy()
        var changed = false
        pkt.nodeinfoLongName?.let {
            if (it.isNotEmpty() && node.longName != it) { node.longName = it; changed = true }
        }
        pkt.nodeinfoShortName?.let {
            if (it.isNotEmpty() && node.shortName != it) { node.shortName = it; changed = true }
        }
        pkt.nodeinfoUserID?.let {
            if (it.isNotEmpty() && node.userID != it) { node.userID = it; changed = true }
        }
        pkt.nodeinfoHwModel?.let { if (it >= 0) node.hwModelText = HardwareModelLabels.label(it) }
        pkt.nodeinfoRole?.let { if (it >= 0) node.roleText = roleLabel(it) }
        node.lastHeard = Date()
        nodes[nodeNum] = node
        if (!existed) {
            Diagnostics.log("nodeinfo-packet: новая нода ${node.displayName} (!%08x) — ${node.userID} [MeshC]"
                .format(nodeNum.toLong()))
        } else if (changed) {
            Diagnostics.log("nodeinfo-packet: ${node.displayName} (!%08x) — ${node.longName}/${node.shortName} [MeshC]"
                .format(nodeNum.toLong()))
        }
        // «Появилась»: первая встреча ноды за все сессии — та же логика, что
        // в пути дампа node_info (knownNodes персистится; уведомление — после
        // config_ready, если включено; во время дампа — молча)
        if (knownNodes.add(nodeNum)) {
            if (configReady && alertsEnabled && notifyAboutNewNodes && nodeNum != myNodeNum) {
                fireAlert(node, "Новая нода в сети")
                persist()
            } else {
                knownNodesDirty = true
            }
        }
    }

    /** TELEMETRY_APP-пакет: слияние метрик ноды (порт applyTelemetryPacket
        Swift). Вариант DeviceMetrics пишет общие поля MeshNode
        (батарея/напряжение/загрузка канала/эфирное время/аптайм),
        EnvironmentMetrics и PowerMetrics — в NodeTelemetry + время
        последнего пакета. */
    private fun applyTelemetryPacket(pkt: MeshEvent.MeshPacketEvent) {
        val kind = pkt.telKind ?: return
        val nodeNum = pkt.from
        // Рабочая копия (см. комментарий в applyNodeInfo): не мутируем
        // экземпляр в карте на месте — иначе Compose не перерисует открытую
        // карточку ноды при обновлении телеметрии
        val node = (nodes[nodeNum] ?: MeshNode(
            num = nodeNum,
            userID = "!%08x".format(nodeNum.toLong()),
        )).copy()
        val tel = (node.telemetry ?: NodeTelemetry()).copy()
        tel.updatedAt = Date()
        when (kind) {
            MeshEventParser.TEL_DEVICE -> {
                pkt.telBatteryLevel?.let { node.batteryLevel = it }
                pkt.telVoltage?.let { node.voltage = it }
                pkt.telChannelUtilization?.let { if (it > 0f) node.channelUtilization = it }
                pkt.telAirUtilTx?.let { if (it > 0f) node.airUtilTx = it }
                pkt.telUptimeSeconds?.let { node.uptimeSeconds = it }
            }
            MeshEventParser.TEL_ENVIRONMENT -> {
                pkt.telTemperature?.let { tel.temperature = it }
                pkt.telHumidity?.let { tel.humidity = it }
                pkt.telPressure?.let { tel.pressure = it }
                pkt.telGasResistance?.let { tel.gasResistance = it }
                pkt.telEnvVoltage?.let { tel.envVoltage = it }
                pkt.telCurrent?.let { tel.current = it }
                pkt.telIaq?.let { tel.iaq = it }
            }
            MeshEventParser.TEL_POWER -> {
                pkt.telCh1Voltage?.let { tel.ch1Voltage = it }
                pkt.telCh1Current?.let { tel.ch1Current = it }
                pkt.telCh2Voltage?.let { tel.ch2Voltage = it }
                pkt.telCh2Current?.let { tel.ch2Current = it }
                pkt.telCh3Voltage?.let { tel.ch3Voltage = it }
                pkt.telCh3Current?.let { tel.ch3Current = it }
            }
        }
        node.telemetry = tel
        nodes[nodeNum] = node
        // Персист телеметрии (0.13.0 §5): образец на пакет — для графиков/
        // трендов (telemetry_samples, user_version=3); ретенция per-node
        persistTelemetrySample(pkt, nodeNum)
        // Телеметрия смержена и закоммичена — проверить алерты батареи
        evaluateNodeAlerts()
        // Диагностика масштаба телеметрии: сырые значения из пакета (прошивка
        // шлёт channel_utilization/air_util_tx в процентах 0–100 — сверено
        // с официальным клиентом 20.12: chUtil=1.6–7.9 при 7.9% в эталоне)
        Diagnostics.log(
            ("telemetry: !%08x kind=$kind batt=${pkt.telBatteryLevel} V=${pkt.telVoltage} " +
                "chUtil=${pkt.telChannelUtilization} airTx=${pkt.telAirUtilTx} [MeshC]")
                .format(nodeNum.toLong())
        )
    }

    /** Пакет телеметрии → образец ChatStore (0.13.0 §5; порт macOS
        persistTelemetrySample). ts: tel_time пакета или время приёма. */
    private fun persistTelemetrySample(pkt: MeshEvent.MeshPacketEvent, nodeNum: UInt) {
        store?.addTelemetrySample(ChatStore.TelemetrySample(
            nodeNum = nodeNum,
            ts = pkt.telTime ?: (System.currentTimeMillis() / 1000).toUInt(),
            kind = pkt.telKind ?: return,
            battery = pkt.telBatteryLevel,
            voltage = pkt.telVoltage?.toDouble(),
            envVoltage = pkt.telEnvVoltage?.toDouble(),
            channelUtilization = pkt.telChannelUtilization?.toDouble(),
            airUtilTx = pkt.telAirUtilTx?.toDouble(),
            uptimeSeconds = pkt.telUptimeSeconds,
            temperature = pkt.telTemperature?.toDouble(),
            humidity = pkt.telHumidity?.toDouble(),
            pressure = pkt.telPressure?.toDouble(),
            gasResistance = pkt.telGasResistance?.toDouble(),
            current = pkt.telCurrent?.toDouble(),
            iaq = pkt.telIaq,
            ch1Voltage = pkt.telCh1Voltage?.toDouble(),
            ch1Current = pkt.telCh1Current?.toDouble(),
            ch2Voltage = pkt.telCh2Voltage?.toDouble(),
            ch2Current = pkt.telCh2Current?.toDouble(),
            ch3Voltage = pkt.telCh3Voltage?.toDouble(),
            ch3Current = pkt.telCh3Current?.toDouble(),
        ))
    }

    /** Глобальный поиск по всем чатам и каналам (0.13.0 §4; порт macOS
        searchMessages). UI: поле поиска на главном экране. */
    fun searchMessages(query: String, limit: Int = 50): List<ChatStore.SearchHit> {
        return store?.search(query, limit) ?: emptyList()
    }

    /** Подсказка свежести цели трассировки (порт macOS): null — нода в
        эфире (или не известна), иначе текст вида «нода не слышала 1 ч
        20 мин — маршрут может не построиться». Показывается в панели ноды
        до и во время запроса; в статус-строке — короткая форма. */
    fun tracerouteStaleWarning(nodeNum: UInt, now: Date = Date()): String? = synchronized(this) {
        val node = nodes[nodeNum] ?: return@synchronized null
        if (!node.isStaleHeard(now = now)) return@synchronized null
        val age = node.lastHeardAgeText(now = now)
            ?: return@synchronized "нода никогда не слышала — маршрут может не построиться"
        "нода не слышала $age — маршрут может не построиться"
    }

    /** Запрос маршрута до ноды через mesh (TRACEROUTE_APP) — порт
        sendTraceroute Swift. Ответ ноды — пакет RouteDiscovery. Таймаут
        ожидания масштабируется размером сети (см. tracerouteTimeoutMs):
        в большой сети многоhop-ответ с ретраями идёт дольше. Если цель
        давно не слышна — предупреждаем до/во время запроса (см.
        tracerouteStaleWarning). При таймауте — авто-повтор (до
        TRACEROUTE_MAX_ATTEMPTS попыток). */
    fun sendTraceroute(nodeNum: UInt) {
        synchronized(this) {
            if (!connected) {
                lastError = "Traceroute: нет подключения к рации"
                return
            }
            // S9: прошивка лимитирует traceroute раз в 30 с — второй запрос
            // внутри окна получил бы NAK RATE_LIMIT_EXCEEDED=38. Не ставим
            // в очередь (интерактивный запрос со своим pending-состоянием и
            // таймаутами) — показываем, когда рация примет следующий.
            val remaining = rateGate.remaining(MeshEventParser.PORT_TRACEROUTE)
            if (remaining > 0) {
                val secs = (remaining + 999) / 1000
                statusText = "Трассировка: рация примет новый запрос через ~$secs с (лимит 30 с)"
                Diagnostics.log("rate-limit: traceroute отклонён — окно через $secs с [MeshC]")
                return
            }
            tracerouteAttempts[nodeNum] = 1
        }
        dispatchTraceroute(nodeNum, 1)
    }

    /** Одна отправка traceroute-запроса (в т.ч. авто-повтор по таймауту) */
    private fun dispatchTraceroute(nodeNum: UInt, attempt: Int) {
        val channel = sendChannelFor(nodeNum)
        val packetID = randomPacketID()
        Diagnostics.log("MeshSession: traceroute-запрос до !%08x [MeshC]".format(nodeNum.toLong()))
        // hop_limit: берём настроенный в рации LoRa hop_limit (иначе дальние
        // цели не достигаются); если конфиг ещё не получен — fallback 7. Не 0:
        // MeshPacket.hop_limit=0 в mesh.proto означает «без ретрансляции —
        // только прямым соседям» (запрос не дойдёт до multi-hop цели).
        val cfgHop = loraInfo?.hopLimit ?: 0u
        val hopLimit = if (cfgHop > 0u) cfgHop else 7u
        val encoded = MeshCBridge.nativeEncodeTracerouteRequest(
            packetID.toInt(), nodeNum.toInt(), channel.toInt(), hopLimit.toInt(),
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования traceroute-запроса"
            return
        }
        rateGate.record(MeshEventParser.PORT_TRACEROUTE)
        transport.send(encoded)
        pendingTraceroutes[packetID] = nodeNum
        // Новый экземпляр (copy) — см. комментарий в обработчике NAK:
        // иначе спиннер «Построение маршрута…» не отобразится (strong skipping)
        val cur = nodes[nodeNum] ?: MeshNode(num = nodeNum, userID = "!%08x".format(nodeNum.toLong()))
        nodes[nodeNum] = cur.copy(tracerouteError = null, traceroutePending = true)
        // Таймаут масштабируется размером сети (см. tracerouteTimeoutMs):
        // в сети на 145–250 нод многоhop-ответ с ретраями идёт дольше 30 с
        val waitMs = synchronized(this) { tracerouteTimeoutMs(nodes.size) }
        tracerouteTimeouts[nodeNum]?.invoke()
        tracerouteTimeouts[nodeNum] = scheduler.schedule(waitMs) {
            synchronized(this) {
                tracerouteTimeouts.remove(nodeNum)
                if (pendingTraceroutes.values.none { it == nodeNum }) return@synchronized
                pendingTraceroutes.entries.removeAll { it.value == nodeNum }
                // Авто-повтор: в загруженной mesh-сети запрос/ответ могли
                // потеряться (ретрансляции рации остановились после первого
                // ретранслированного узла) — отправляем ещё раз
                if (attempt < TRACEROUTE_MAX_ATTEMPTS) {
                    tracerouteAttempts[nodeNum] = attempt + 1
                    Diagnostics.log("MeshSession: traceroute timeout !%08x за %d с — авто-повтор %d/%d [MeshC]"
                        .format(nodeNum.toLong(), waitMs / 1000, attempt + 1, TRACEROUTE_MAX_ATTEMPTS))
                    dispatchTraceroute(nodeNum, attempt + 1)
                    statusText = "Повторяю запрос маршрута… (попытка ${attempt + 1}/$TRACEROUTE_MAX_ATTEMPTS)"
                    return@synchronized
                }
                // Финальная неудача (все попытки исчерпаны). Свежесть цели в
                // причине таймаута: давно не слышную ноду вероятнее всего не
                // достать, а не «потерялись пакеты»
                val errText = nodes[nodeNum]?.lastHeardAgeText()?.let {
                    "Ответ не получен за ${waitMs / 1000} с — нода не слышала $it, возможно, офлайн"
                } ?: "Ответ не получен за ${waitMs / 1000} с — нода, похоже, офлайн"
                nodes[nodeNum]?.let {
                    nodes[nodeNum] = it.copy(tracerouteError = errText, traceroutePending = false)
                }
                statusText = "Маршрут не получен — нода, похоже, офлайн"
                val nodeName = nodes[nodeNum]?.displayName
                    ?: "!%08x".format(nodeNum.toLong())
                onTracerouteFinished?.invoke(nodeName, errText)
                Diagnostics.log("MeshSession: traceroute timeout !%08x за %d с [MeshC]"
                    .format(nodeNum.toLong(), waitMs / 1000))
            }
        }
        // Подсказка свежести цели: если ноду давно не слышали, предупреждаем
        // до/во время запроса — маршрут может не построиться (полный текст —
        // в панели ноды; в статус-строке короткая форма, она однострочная)
        val staleWarning = tracerouteStaleWarning(nodeNum)
        if (staleWarning != null) {
            val age = synchronized(this) { nodes[nodeNum] }?.lastHeardAgeText()
            statusText = if (age != null) "Запрашиваю маршрут… ⚠ не слышала $age"
                else "Запрашиваю маршрут… ⚠ нода не слышала"
            Diagnostics.log("MeshSession: traceroute warning: $staleWarning [MeshC]")
        } else {
            statusText = "Запрашиваю маршрут до !%08x… (ожидание до %d с)"
                .format(nodeNum.toLong(), waitMs / 1000)
        }
        notifyChanged()
    }

    /** Ответ TRACEROUTE_APP: сохранить маршрут RouteDiscovery в ноду
        (порт applyTracerouteResponse Swift). */
    private fun applyTracerouteResponse(pkt: MeshEvent.MeshPacketEvent) {
        val route = pkt.routeDiscovery ?: return
        // Пустой route валиден — «прямое соединение» (семантика
        // meshtastic-python; паритет с applyTracerouteResponse Swift —
        // раньше пустой маршрут молча отбрасывался)
        val nodeNum = pkt.from
        val node = nodes[nodeNum] ?: MeshNode(
            num = nodeNum,
            userID = "!%08x".format(nodeNum.toLong()),
        )
        // Полный маршрут: [куда шёл ответ] + хопы RouteDiscovery + [кто ответил]
        // (семантика официального клиента meshtastic-python: to → route → from)
        val fullRoute = buildList {
            if (pkt.to != 0u) add(pkt.to)
            addAll(route)
            add(pkt.from)
        }
        nodes[nodeNum] = node.copy(
            tracerouteRoute = fullRoute,
            tracerouteError = null,
            traceroutePending = false,
            tracerouteAt = Date(),
        )
        pendingTraceroutes.entries.removeAll { it.value == nodeNum }
        tracerouteTimeouts[nodeNum]?.invoke()
        tracerouteTimeouts.remove(nodeNum)
        tracerouteAttempts.remove(nodeNum)
        // request_id ответа = id нашего запроса (прошивка: setReplyTo)
        Diagnostics.log("traceroute: !%08x — маршрут из %d хопов (request_id=%s) [MeshC]"
            .format(nodeNum.toLong(), route.size, pkt.requestID?.toString() ?: "?"))
        // Уведомление о завершении (с авто-повтором запрос может идти
        // минуты — пользователь мог переключиться из приложения)
        onTracerouteFinished?.invoke(node.displayName, "Маршрут построен — ${hopsText(route.size)}")
    }

    // MARK: Уровень приёма ноды («ping» через POSITION_APP + want_response)

    /** Запрос уровня приёма ноды («ping») — порт sendRxLevelRequest Swift.
        Отправляем ноде пакет POSITION_APP с просьбой ответить (Data.want_response
        + MeshPacket.want_ack). Нода отвечает (ACK и/или позиция — хук
        want_response «верни свою позицию одноадресно»); наше радио измеряет
        rx_snr/rx_rssi пакета-ответа при приёме (прошивка передаёт эти метрики
        клиенту «для отображения»). Результат — в панели ноды; RSSI
        используется для грубой оценки дальности
        (GeoMath.estimatedDistanceKmFromRssi).
        В пакет включается наша позиция (effectivePosition — если есть):
        протокольная семантика запроса позиции; без позиции пакет уходит
        с (0,0) — в Meshtastic это «позиция не задана», измерение от этого
        не зависит. */
    fun sendRxLevelRequest(nodeNum: UInt) {
        if (!connected) {
            lastError = "Уровень приёма: нет подключения к рации"
            return
        }
        // S9: rx-level ping — POSITION_APP-пакет; прошивка лимитирует позицию
        // раз в 10 с — ping внутри окна получил бы NAK-38 и таймаут измерения
        // (ложный «офлайн»). Не ставим в очередь (измерение актуально в момент
        // запроса) — показываем, когда рация примет следующий.
        val remaining = rateGate.remaining(MeshEventParser.PORT_POSITION_APP)
        if (remaining > 0) {
            val secs = (remaining + 999) / 1000
            statusText = "Уровень приёма: рация примет новый запрос через ~$secs с (лимит позиции 10 с)"
            Diagnostics.log("rate-limit: rx-level отклонён — окно позиции через $secs с [MeshC]")
            return
        }
        rxLevelAttempts[nodeNum] = 1
        rxLevelPropagationSeen.remove(nodeNum)
        dispatchRxLevelRequest(nodeNum, 1)
    }

    /** Одна отправка запроса уровня приёма (в т.ч. авто-повтор по таймауту;
        порт dispatchRxLevelRequest Swift) */
    private fun dispatchRxLevelRequest(nodeNum: UInt, attempt: Int) {
        val channel = sendChannelFor(nodeNum)
        val packetID = randomPacketID()
        // hop_limit: как у traceroute — настроенный в рации LoRa hop_limit
        // (иначе дальние цели не достигаются), fallback 7; 0 означает
        // «только прямым соседям» (см. комментарий в dispatchTraceroute)
        val cfgHop = loraInfo?.hopLimit ?: 0u
        val hopLimit = if (cfgHop > 0u) cfgHop else 7u
        val pos = effectivePosition()
        val alt = manualPosition?.altitude ?: nodes[myNodeNum]?.altitude
        val encoded = encodePosition(
            packetID, nodeNum, channel,
            pos?.first ?: 0.0, pos?.second ?: 0.0, alt,
            wantAck = true, wantResponse = true,
            hopLimit = hopLimit.toInt(),
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования запроса уровня приёма"
            return
        }
        rateGate.record(MeshEventParser.PORT_POSITION_APP)
        transport.send(encoded)
        pendingRxLevels[packetID] = nodeNum
        // Новый экземпляр (copy) — см. комментарий в обработчике traceroute NAK:
        // иначе спиннер «Запрашиваю уровень приёма…» не отобразится
        nodes[nodeNum]?.let {
            nodes[nodeNum] = it.copy(rxLevelError = null, rxLevelPending = true)
        }
        // Таймаут масштабируется размером сети (см. rxLevelTimeoutMs): в сети
        // на 145–250 нод multi-hop обмен с ретраями и duty-cycle-задержками
        // идёт дольше 30 с
        val waitMs = synchronized(this) { rxLevelTimeoutMs(nodes.size) }
        rxLevelTimeouts[nodeNum]?.invoke()
        rxLevelTimeouts[nodeNum] = scheduler.schedule(waitMs) {
            synchronized(this) {
                rxLevelTimeouts.remove(nodeNum)
                if (pendingRxLevels.values.none { it == nodeNum }) return@synchronized
                pendingRxLevels.entries.removeAll { it.value == nodeNum }
                // Авто-повтор: в загруженной mesh-сети запрос/ответ могли
                // потеряться на промежуточном хопе (после первого implicit
                // ACK рация больше не ретранслирует) — отправляем ещё раз
                if (attempt < RX_LEVEL_MAX_ATTEMPTS) {
                    rxLevelAttempts[nodeNum] = attempt + 1
                    Diagnostics.log("MeshSession: rx-level timeout !%08x за %d с — авто-повтор %d/%d [MeshC]"
                        .format(nodeNum.toLong(), waitMs / 1000, attempt + 1, RX_LEVEL_MAX_ATTEMPTS))
                    dispatchRxLevelRequest(nodeNum, attempt + 1)
                    statusText = "Повторяю запрос уровня приёма… (попытка ${attempt + 1}/$RX_LEVEL_MAX_ATTEMPTS, ожидание до ${waitMs / 1000} с)"
                    return@synchronized
                }
                // Финальная неудача (все попытки исчерпаны)
                // Диагностика: пакет ретранслировали в mesh (implicit ACK нашей
                // рации), но цель не ответила — или тишина вообще (нода офлайн)
                val propagated = rxLevelPropagationSeen.contains(nodeNum)
                rxLevelPropagationSeen.remove(nodeNum)
                rxLevelAttempts.remove(nodeNum)
                val errText = if (propagated) {
                    "Ответ не получен за ${waitMs / 1000} с — пакет ретранслирован в mesh, но нода не ответила"
                } else {
                    "Ответ не получен за ${waitMs / 1000} с — нода, похоже, офлайн"
                }
                nodes[nodeNum]?.let {
                    nodes[nodeNum] = it.copy(rxLevelError = errText, rxLevelPending = false)
                }
                statusText = if (propagated) "Уровень приёма не получен — нода не ответила"
                    else "Уровень приёма не получен — нода, похоже, офлайн"
                Diagnostics.log("rx-level: timeout !%08x за %d с (попыток: %d) [MeshC]"
                    .format(nodeNum.toLong(), waitMs / 1000, attempt))
            }
        }
        statusText = "Запрашиваю уровень приёма !%08x… (ожидание до %d с)"
            .format(nodeNum.toLong(), waitMs / 1000)
        Diagnostics.log("MeshSession: rx-level-запрос до !%08x (канал %s, hop %s, попытка %d/%d) [MeshC]"
            .format(nodeNum.toLong(), channel.toString(), hopLimit.toString(),
                attempt, RX_LEVEL_MAX_ATTEMPTS))
        notifyChanged()
    }

    /** Записать уровень приёма ноды из пакета-ответа (rx_snr/rx_rssi —
        метрики приёма пакета на нашем радио; прошивка заполняет их при
        приёме «для отображения»). Заодно обновляем lastHeard — ноду только
        что услышали. Пакет без метрик (старая прошивка/история) — время
        запроса фиксируется, значения остаются прежними.
        Новый экземпляр (copy) — Compose strong skipping (см. applyNodeInfo). */
    private fun recordRxLevel(pkt: MeshEvent.MeshPacketEvent, nodeNum: UInt) {
        val node = nodes[nodeNum] ?: MeshNode(
            num = nodeNum,
            userID = "!%08x".format(nodeNum.toLong()),
        )
        nodes[nodeNum] = node.copy(
            rxLevelSnr = pkt.rxSnr ?: node.rxLevelSnr,
            rxLevelRssi = pkt.rxRssi ?: node.rxLevelRssi,
            rxLevelAt = Date(),
            rxLevelError = null,
            rxLevelPending = false,
            lastHeard = Date(),
        )
        rxLevelPropagationSeen.remove(nodeNum)
        rxLevelAttempts.remove(nodeNum)
        statusText = "Уровень приёма !%08x получен".format(nodeNum.toLong())
        Diagnostics.log("rx-level: !%08x — SNR=%s, RSSI=%s [MeshC]".format(
            nodeNum.toLong(),
            pkt.rxSnr?.let { "%.1f dB".format(it) } ?: "—",
            pkt.rxRssi?.let { "$it dBm" } ?: "—",
        ))
        notifyChanged()
    }

    /** Человекочитаемый текст уровня приёма ноды («-100 dBm · SNR 2.5 dB»);
        null — метрик ещё нет (запрос не выполнялся/не пришёл). Locale.US —
        десятичная точка (паритет со Swift String(format:)) */
    fun rxLevelText(nodeNum: UInt): String? = synchronized(this) {
        val node = nodes[nodeNum] ?: return@synchronized null
        buildList {
            node.rxLevelRssi?.let { add("$it dBm") }
            node.rxLevelSnr?.let { add("SNR %.1f dB".format(java.util.Locale.US, it)) }
        }.ifEmpty { null }?.joinToString(" · ")
    }

    /** Грубая оценка дальности ноды по измеренному RSSI (км; log-distance
        модель затухания — см. GeoMath.estimatedDistanceKmFromRssi).
        null — RSSI ещё не измерен */
    fun rxLevelDistanceKm(nodeNum: UInt): Double? = synchronized(this) {
        val rssi = nodes[nodeNum]?.rxLevelRssi ?: return@synchronized null
        return GeoMath.estimatedDistanceKmFromRssi(rssiDbm = rssi.toDouble())
    }

    /** «1 хоп», «2 хопа», «5 хопов» (русское склонение; порт hopsText Swift) */
    private fun hopsText(n: Int): String {
        val mod10 = n % 10
        val mod100 = n % 100
        return when {
            mod10 == 1 && mod100 != 11 -> "$n хоп"
            mod10 in 2..4 && (mod100 < 12 || mod100 > 14) -> "$n хопа"
            else -> "$n хопов"
        }
    }

    // MARK: Отправка сообщений

    /** Личное сообщение; replyToID — id пакета сообщения-ответа (Data.reply_id) */
    // MARK: Rate-limit исходящих (S9)

    /** Отправить ToRadio-байты с учётом rate-limit прошивки. Окно открыто —
        запись в рацию сразу + фиксация времени; иначе — очередь (drain ждёт
        окна и отправляет по порядку, каждый следующий — после открытия окна
        предыдущего). Возвращает true, если отправлено сразу.
        Порт sendWithRateLimit (Swift). */
    private fun sendWithRateLimit(data: ByteArray, portnum: UInt, queueNote: String): Boolean {
        synchronized(this) {
            val remaining = rateGate.remaining(portnum)
            if (remaining <= 0) {
                rateGate.record(portnum)
                transport.send(data)
                return true
            }
            deferredSends.getOrPut(portnum) { mutableListOf() }.add(data)
            val secs = (remaining + RATE_LIMIT_DRAIN_MARGIN_MS + 999) / 1000
            statusText = "$queueNote (через ~$secs с)"
            Diagnostics.log("rate-limit: portnum $portnum — отправка отложена на ${remaining} мс (очередь ${deferredSends[portnum]?.size}) [MeshC]")
            startRateLimitDrain(portnum)
            return false
        }
    }

    /** Drain per portnum: одна запланированная задача; после каждой отправки
        перепланируется, пока очередь непуста (окно открывается на каждый
        пакет). Гаснет при пустой очереди или обрыве. */
    private fun startRateLimitDrain(portnum: UInt) {
        synchronized(this) {
            if (rateLimitDrains.containsKey(portnum)) return
            scheduleRateLimitDrain(portnum)
        }
    }

    private fun scheduleRateLimitDrain(portnum: UInt) {
        // Запас drain-таймера (порт rateLimitDrainMargin macOS): фиксация
        // отправки — до записи в рацию (~0.45 с), окно прошивки начинается в
        // момент обработки пакета; drain на точной границе может попасть внутрь
        // окна прошивки (NAK-38). Живой тест 2026-12-23.
        val remainingMs = rateGate.remaining(portnum) + RATE_LIMIT_DRAIN_MARGIN_MS
        rateLimitDrains[portnum] = scheduler.schedule(remainingMs) { rateLimitDrainStep(portnum) }
    }

    private fun rateLimitDrainStep(portnum: UInt) {
        synchronized(this) {
            rateLimitDrains.remove(portnum)
            if (!connected) {
                deferredSends.remove(portnum)
                return
            }
            val queue = deferredSends[portnum] ?: return
            if (queue.isEmpty()) {
                deferredSends.remove(portnum)
                return
            }
            if (rateGate.remaining(portnum) > 0) {
                // Гонка: окно снова закрыто (между планом и фаером была другая
                // отправка) — перепланируем на остаток
                scheduleRateLimitDrain(portnum)
                return
            }
            val data = queue.removeAt(0)
            if (queue.isEmpty()) deferredSends.remove(portnum)
            rateGate.record(portnum)
            transport.send(data)
            Diagnostics.log("rate-limit: portnum $portnum — отложенная отправка выполнена (осталось ${queue.size}) [MeshC]")
            if (queue.isNotEmpty()) scheduleRateLimitDrain(portnum)
            notifyChanged()
        }
    }

    fun sendText(nodeNum: UInt, text: String, replyToID: UInt? = null) {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) {
            Diagnostics.log("sendText(to=$nodeNum) dropped: пустой текст")
            return
        }
        // Лимит длины (находка живого теста 2026-12-23: oversized-пакеты
        // прошивка не подтверждает). Консервативный порог — блокируем до
        // отправки с явной ошибкой. Порт maxTextBytes (macOS).
        val textBytes = trimmed.toByteArray(Charsets.UTF_8).size
        if (textBytes > MAX_TEXT_BYTES) {
            lastError = "Сообщение слишком длинное: $textBytes байт (лимит $MAX_TEXT_BYTES) — сократите текст"
            Diagnostics.log("sendText(to=$nodeNum) rejected: $textBytes bytes > $MAX_TEXT_BYTES [MeshC]")
            return
        }
        val channel = sendChannelFor(nodeNum)
        val packetID = randomPacketID()
        // Сообщение себе (личный чат своей ноды — карточка «своей» ноды из
        // списка): рация не подтверждает такой пакет эхом (входящий дубль
        // from==myNodeNum отбрасывается), поэтому want_ack=false и статус
        // сразу «доставлено» — как у broadcast, иначе «⏳» висел бы навсегда
        val isSelf = myNodeNum != 0u && nodeNum == myNodeNum
        Diagnostics.log("sendText(to=$nodeNum, канал $channel, ${trimmed.length} chars, reply=$replyToID) [MeshC]")
        val encoded = MeshCBridge.nativeEncodeTextMessage(
            packetID.toInt(), nodeNum.toInt(), channel.toInt(),
            trimmed.toByteArray(Charsets.UTF_8),
            !isSelf, 3, replyToID?.toInt() ?: 0, 0,
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования сообщения"
            return
        }
        // Сообщение в чат — общее для онлайн- и офлайн-ветвей (0.13.0 §2)
        appendMessage(
            ChatMessage(
                packetID = packetID, fromNode = myNodeNum, text = trimmed,
                isIncoming = false,
                status = if (isSelf) MessageStatus.Delivered else MessageStatus.Sending,
                channelIndex = channel.toInt(), replyID = replyToID,
            ),
            nodeNum,
        )
        if (!connected) {
            // Офлайн-очередь (0.13.0 §2): сообщение себе не нужно в очереди —
            // статус уже «доставлено» (рация не подтверждает эхом)
            if (!isSelf) {
                enqueueOfflineSend(OfflineSend(
                    packetID = packetID, nodeNum = nodeNum, channelIndex = -1,
                    needsAck = true,
                    portnum = MeshEventParser.PORT_TEXT_MESSAGE, data = encoded,
                    queueNote = "Сообщение в очереди — рация ограничивает частую отправку",
                ))
            }
            notifyChanged()
            return
        }
        // Онлайн: реестр — ДО отправки (S9): при обрыве pendingAcks
        // пометит сообщение неудачей
        if (!isSelf) {
            pendingAcks[packetID] = nodeNum
            scheduleAckTimeout(packetID, nodeNum)
        }
        sendWithRateLimit(encoded, MeshEventParser.PORT_TEXT_MESSAGE,
            "Сообщение в очереди — рация ограничивает частую отправку")
        notifyChanged()
    }

    /** Сообщение в групповой чат канала (broadcast) */
    fun sendText(channelIndex: Int, text: String, replyToID: UInt? = null) {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) {
            Diagnostics.log("sendText(chan=$channelIndex) dropped: пустой текст")
            return
        }
        // Лимит длины (см. sendText(nodeNum) — oversized прошивка игнорирует молча)
        val textBytes = trimmed.toByteArray(Charsets.UTF_8).size
        if (textBytes > MAX_TEXT_BYTES) {
            lastError = "Сообщение слишком длинное: $textBytes байт (лимит $MAX_TEXT_BYTES) — сократите текст"
            Diagnostics.log("sendText(chan=$channelIndex) rejected: $textBytes bytes > $MAX_TEXT_BYTES [MeshC]")
            return
        }
        val packetID = randomPacketID()
        Diagnostics.log("sendText(chan=$channelIndex, ${trimmed.length} chars, reply=$replyToID) [MeshC]")
        // Broadcast без ACK: подтверждения от всех нод затопили бы сеть
        // (паритет с macOS sendText(toChannel) — там want_ack=false)
        val encoded = MeshCBridge.nativeEncodeTextMessage(
            packetID.toInt(), MeshEventParser.BROADCAST_ADDR.toInt(), channelIndex,
            trimmed.toByteArray(Charsets.UTF_8),
            false, 3, replyToID?.toInt() ?: 0, 0,
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования сообщения"
            return
        }
        // Broadcast-сообщение не получает ACK — статус сразу «доставлено»
        // (как на macOS; иначе «⏳ отправляется» висел бы навсегда)
        appendChannelMessage(
            ChatMessage(
                packetID = packetID, fromNode = myNodeNum, text = trimmed,
                isIncoming = false, status = MessageStatus.Delivered,
                channelIndex = channelIndex, replyID = replyToID,
            ),
            channelIndex,
        )
        if (!connected) {
            // Офлайн-очередь (0.13.0 §2): broadcast — статус «доставлено»
            // (ACK нет), но пакет отправится при подключении
            enqueueOfflineSend(OfflineSend(
                packetID = packetID, nodeNum = 0u, channelIndex = channelIndex,
                needsAck = false,
                portnum = MeshEventParser.PORT_TEXT_MESSAGE, data = encoded,
                queueNote = "Сообщение канала в очереди — рация ограничивает частую отправку",
            ))
            notifyChanged()
            return
        }
        sendWithRateLimit(encoded, MeshEventParser.PORT_TEXT_MESSAGE,
            "Сообщение канала в очереди — рация ограничивает частую отправку")
        notifyChanged()
    }

    // MARK: Офлайн-очередь отправки (0.13.0 §2)

    /** Постановка в офлайн-очередь + состояние UI (паритет с macOS
        enqueueOfflineSend). Сообщения себе в очередь не попадают (статус
        уже «доставлено» — рация не подтверждает эхом). */
    private fun enqueueOfflineSend(item: OfflineSend) {
        synchronized(this) {
            offlineSends.add(item)
            offlineQueueCount = offlineSends.size
            statusText = "В очереди: $offlineQueueCount сообщ. (офлайн) — отправлю при подключении"
            // 0.15.0 §3: персист — сообщение переживает рестарт приложения
            store?.addOfflineSend(ChatStore.OfflineSendRecord(
                packetID = item.packetID,
                convKind = if (item.needsAck) "node" else "chan",
                convID = if (item.needsAck) item.nodeNum.toLong()
                    else item.channelIndex.toLong().coerceAtLeast(0L),
                needsAck = item.needsAck,
                portnum = item.portnum,
                data = item.data,
                queueNote = item.queueNote,
                ts = System.currentTimeMillis() / 1000,
            ))
            Diagnostics.log("offline: отправка в очереди (размер $offlineQueueCount) [MeshC]")
        }
    }

    /** Сброс офлайн-очереди при подключении (0.13.0 §2) — паритет с macOS
        flushOfflineQueue: пакеты идут обычным путём (rate gate S9).
        pendingAcks регистрируется на flush — следующий обрыв
        failPendingOnDisconnect уже повалит их. */
    private fun flushOfflineQueue() {
        synchronized(this) {
            if (offlineSends.isEmpty()) return
            val items = offlineSends.toList()
            offlineSends.clear()
            offlineQueueCount = 0
            // 0.15.0 §3: сброшенные записи удаляются из персиста
            store?.removeOfflineSends(items.map { it.packetID })
            Diagnostics.log("offline: сброс очереди — ${items.size} отправ. [MeshC]")
            for (item in items) {
                if (item.needsAck) {
                    pendingAcks[item.packetID] = item.nodeNum
                    scheduleAckTimeout(item.packetID, item.nodeNum)
                }
                sendWithRateLimit(item.data, item.portnum, item.queueNote)
            }
            notifyChanged()
        }
    }

    /** Кодирование POSITION_APP-пакета через MeshC (общее для личного чата,
        канала и запроса уровня приёма): Data{POSITION_APP, Position{lat, lon,
        alt, time}}. null — ошибка кодирования */
    private fun encodePosition(packetID: UInt, to: UInt, channel: UInt,
                               lat: Double, lon: Double, alt: Int?,
                               wantAck: Boolean, wantResponse: Boolean = false,
                               hopLimit: Int = 3): ByteArray? =
        MeshCBridge.nativeEncodePositionMessage(
            packetID.toInt(), to.toInt(), channel.toInt(),
            (lat * 1e7).roundToInt(), (lon * 1e7).roundToInt(),
            alt != null, alt ?: 0,
            (System.currentTimeMillis() / 1000).toInt(),
            wantAck, wantResponse, hopLimit,
        )

    /** Отправить свою геопозицию сообщением (POSITION_APP) в личный чат
        ноды. Позиция: effectivePosition — GPS телефона → ручная координата
        → позиция рации (та же семантика, что у карты и расстояний).
        false — позиции нет (сообщение не отправлено, lastError установлен) */
    fun sendPosition(nodeNum: UInt): Boolean {
        if (!connected) {
            lastError = "Рация не подключена"
            return false
        }
        val pos = effectivePosition() ?: run {
            lastError = "Нет геопозиции — задайте координаты в настройках или включите GPS телефона"
            Diagnostics.log("sendPosition(to=$nodeNum) dropped: no position")
            return false
        }
        val channel = sendChannelFor(nodeNum)
        val packetID = randomPacketID()
        // Сообщение себе: рация не подтверждает эхом — статус сразу
        // «доставлено» (та же семантика, что у sendText)
        val isSelf = myNodeNum != 0u && nodeNum == myNodeNum
        val myNode = synchronized(this) { nodes[myNodeNum] }
        val alt = manualPosition?.altitude ?: myNode?.altitude
        Diagnostics.log("sendPosition(to=$nodeNum, канал $channel, ${pos.first}, ${pos.second}) [MeshC]")
        val encoded = encodePosition(packetID, nodeNum, channel, pos.first, pos.second, alt, !isSelf)
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования геопозиции"
            return false
        }
        // Реестр и сообщение — ДО очереди (S9): при обрыве pendingAcks
        // пометит сообщение из очереди неудачей
        if (!isSelf) {
            pendingAcks[packetID] = nodeNum
            scheduleAckTimeout(packetID, nodeNum)
        }
        appendMessage(
            ChatMessage(
                packetID = packetID, fromNode = myNodeNum,
                text = locationText(pos.first, pos.second, alt),
                isIncoming = false,
                status = if (isSelf) MessageStatus.Delivered else MessageStatus.Sending,
                channelIndex = channel.toInt(),
                latitude = pos.first, longitude = pos.second, altitude = alt,
            ),
            nodeNum,
        )
        sendWithRateLimit(encoded, MeshEventParser.PORT_POSITION_APP,
            "Позиция в очереди — рация ограничивает частую отправку")
        notifyChanged()
        return true
    }

    /** Отправить свою геопозицию в групповой чат канала (broadcast; без ACK —
        подтверждения от всех нод затопили бы сеть, как у текста канала) */
    fun sendPosition(channelIndex: Int): Boolean {
        if (!connected) {
            lastError = "Рация не подключена"
            return false
        }
        val pos = effectivePosition() ?: run {
            lastError = "Нет геопозиции — задайте координаты в настройках или включите GPS телефона"
            Diagnostics.log("sendPosition(chan=$channelIndex) dropped: no position")
            return false
        }
        val packetID = randomPacketID()
        val myNode = synchronized(this) { nodes[myNodeNum] }
        val alt = manualPosition?.altitude ?: myNode?.altitude
        Diagnostics.log("sendPosition(chan=$channelIndex, ${pos.first}, ${pos.second}) [MeshC]")
        val encoded = encodePosition(packetID, MeshEventParser.BROADCAST_ADDR,
                                     channelIndex.toUInt(), pos.first, pos.second, alt, false)
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования геопозиции"
            return false
        }
        // Broadcast без ACK — статус сразу «доставлено» (паритет с macOS)
        appendChannelMessage(
            ChatMessage(
                packetID = packetID, fromNode = myNodeNum,
                text = locationText(pos.first, pos.second, alt),
                isIncoming = false, status = MessageStatus.Delivered,
                channelIndex = channelIndex,
                latitude = pos.first, longitude = pos.second, altitude = alt,
            ),
            channelIndex,
        )
        sendWithRateLimit(encoded, MeshEventParser.PORT_POSITION_APP,
            "Позиция канала в очереди — рация ограничивает частую отправку")
        notifyChanged()
        return true
    }

    /** Человекочитаемый текст сообщения геопозиции («📍 55.75234, 37.61567 · 120 м»):
        пишется в ChatMessage.text — поиск, копирование, пересылка и
        уведомления работают как обычно */
    fun locationText(lat: Double, lon: Double, alt: Int?): String = buildString {
        append("📍 %.5f, %.5f".format(java.util.Locale.US, lat, lon))
        alt?.let { append(" · $it м") }
    }

    // MARK: Удаление сообщений (локальная история)

    /** Удалить сообщение из истории личного чата. Удаление ЛОКАЛЬНОЕ:
        протокол Meshtastic не передаёт удаления (пакет уже был передан
        в эфир) — на других устройствах сообщение останется. Заодно стираются
        привязанные к сообщению реакции и трек ACK (если оно ещё отправляется) */
    fun deleteMessage(message: ChatMessage, nodeNum: UInt) {
        synchronized(this) {
            val list = conversations[nodeNum] ?: return
            // Точечное удаление: именно тапнутое сообщение (id включает
            // fromNode+packetID+date); removeAll снёс бы и дубли доставки —
            // паритет с macOS firstIndex (ревью 30.12, P3)
            val idx = list.indexOfFirst { it.id == message.id }
            if (idx < 0) return
            conversations[nodeNum] = list.toMutableList().apply { removeAt(idx) }
            // Инкрементальная запись (0.16.0 §1): строка удаляется явно
            // (полная замена больше не стирает строки)
            store?.deleteMessageRow("node:$nodeNum", message)
            reactions.remove(reactionStoreKey("node:$nodeNum", message.packetID))
            pendingAcks.remove(message.packetID)
        }
        persist()
        Diagnostics.log("deleteMessage: ${message.id} из node:$nodeNum (локально)")
        notifyChanged()
    }

    /** Удалить сообщение из истории группового чата канала (локально;
        семантика та же, что у deleteMessage(message, nodeNum)) */
    fun deleteMessage(message: ChatMessage, channelIndex: Int) {
        synchronized(this) {
            val list = channelMessages[channelIndex] ?: return
            // Точечное удаление (см. deleteMessage(message, nodeNum))
            val idx = list.indexOfFirst { it.id == message.id }
            if (idx < 0) return
            channelMessages[channelIndex] = list.toMutableList().apply { removeAt(idx) }
            // Инкрементальная запись (0.16.0 §1): строка удаляется явно
            store?.deleteMessageRow("chan:$channelIndex", message)
            reactions.remove(reactionStoreKey("chan:$channelIndex", message.packetID))
        }
        persist()
        Diagnostics.log("deleteMessage: ${message.id} из chan:$channelIndex (локально)")
        notifyChanged()
    }

    /** Очистить историю личного чата (локально): стираются сообщения,
        реакции разговора и счётчик непрочитанных */
    fun clearConversation(nodeNum: UInt) {
        synchronized(this) {
            conversations.remove(nodeNum)
            // Строки удаляются явно, включая сообщения вне загруженного окна
            // (0.16.0 §1); курсор выбрасывается вместе с чатом
            store?.deleteConversationRows("node:$nodeNum")
            messageCursors.remove("node:$nodeNum")
            val prefix = "node:$nodeNum|"
            reactions.keys.filter { it.startsWith(prefix) }.forEach { reactions.remove(it) }
            unreadCounts.remove("node:$nodeNum")
        }
        persist()
        Diagnostics.log("clearConversation: node:$nodeNum (локально)")
        notifyChanged()
    }

    /** Очистить историю группового чата канала (локально; семантика та же,
        что у clearConversation(nodeNum)) */
    fun clearConversation(channelIndex: Int) {
        synchronized(this) {
            channelMessages.remove(channelIndex)
            store?.deleteConversationRows("chan:$channelIndex")
            messageCursors.remove("chan:$channelIndex")
            val prefix = "chan:$channelIndex|"
            reactions.keys.filter { it.startsWith(prefix) }.forEach { reactions.remove(it) }
            unreadCounts.remove("chan:$channelIndex")
        }
        persist()
        Diagnostics.log("clearConversation: chan:$channelIndex (локально)")
        notifyChanged()
    }

    // MARK: Пагинация истории (0.16.0 §1)

    /** Есть ли в истории личного чата более старые сообщения вне загруженного
     *  окна (кнопка «загрузить более старые» в UI) */
    fun hasMoreHistory(nodeNum: UInt): Boolean =
        store?.hasMoreMessages("node:$nodeNum", messageCursors["node:$nodeNum"]) ?: false

    /** Есть ли в истории группового чата канала более старые сообщения вне
     *  загруженного окна (семантика как у hasMoreHistory(nodeNum:)) */
    fun hasMoreHistory(channelIndex: Int): Boolean =
        store?.hasMoreMessages("chan:$channelIndex", messageCursors["chan:$channelIndex"]) ?: false

    /** Загружает следующую страницу более старых сообщений в начало истории
     *  личного чата (ставится перед загруженным окном; возвращает число
     *  сообщений, 0 — история исчерпана) */
    fun loadOlderMessages(nodeNum: UInt): Int =
        loadOlderPage("node:$nodeNum") { msgs ->
            synchronized(this) {
                val list = conversations[nodeNum]
                if (list != null) {
                    list.addAll(0, msgs)
                } else {
                    conversations[nodeNum] = msgs.toMutableList()
                }
            }
        }

    /** Загружает следующую страницу более старых сообщений в начало истории
     *  группового чата канала (семантика как у loadOlderMessages(nodeNum:)) */
    fun loadOlderMessages(channelIndex: Int): Int =
        loadOlderPage("chan:$channelIndex") { msgs ->
            synchronized(this) {
                val list = channelMessages[channelIndex]
                if (list != null) {
                    list.addAll(0, msgs)
                } else {
                    channelMessages[channelIndex] = msgs.toMutableList()
                }
            }
        }

    /** Общая часть: страница из стора по курсору + обновление курсора +
     *  преппенд в историю чата */
    private fun loadOlderPage(convKey: String, prepend: (List<ChatMessage>) -> Unit): Int {
        val cursor = messageCursors[convKey] ?: return 0
        val page = store?.messagesPage(convKey, cursor) ?: return 0
        if (page.messages.isEmpty()) return 0
        page.oldestLoadedID?.let { messageCursors[convKey] = it }
        prepend(page.messages)
        Diagnostics.log("loadOlderMessages: $convKey +${page.messages.size} (пагинация истории)")
        return page.messages.size
    }

    /** Полная выборка сообщений личного чата из БД (экспорт — оконная
     *  загрузка сессии на полные выборки не влияет, 0.16.0 §1) */
    fun allMessages(nodeNum: UInt): List<ChatMessage> =
        store?.allMessages("node:$nodeNum") ?: emptyList()

    /** Полная выборка сообщений группового чата канала из БД (экспорт —
     *  семантика как у allMessages(nodeNum:)) */
    fun allMessages(channelIndex: Int): List<ChatMessage> =
        store?.allMessages("chan:$channelIndex") ?: emptyList()

    /** Канал для личного сообщения: канал получателя → primary → любой включённый → 0 */
    private fun sendChannelFor(nodeNum: UInt): UInt {
        val nodeChannel = nodes[nodeNum]?.channel ?: 0u
        val channelInfo = channels[nodeChannel.toInt()]
        if (nodeChannel > 0u && channelInfo != null && !channelInfo.isDisabled) {
            return nodeChannel
        }
        channels.values.firstOrNull { it.isPrimary && !it.isDisabled }?.let {
            return maxOf(0, it.index).toUInt()
        }
        channels.values.firstOrNull { !it.isDisabled }?.let {
            return maxOf(0, it.index).toUInt()
        }
        return sendChannelIndex.toUInt()
    }

    // MARK: Реакции (tapback)

    /** Нормализация эмодзи: U+FE0F незначим («❤» == «❤️») */
    fun reactionKey(emoji: String): String = emoji.replace("\uFE0F", "")

    private fun reactionStoreKey(convKey: String, targetPacketID: UInt) =
        "$convKey|$targetPacketID"

    /** Отправить реакцию в личном чате */
    fun sendReaction(nodeNum: UInt, emoji: String, targetPacketID: UInt) {
        sendReactionPacket(
            toAddr = nodeNum.toInt(),
            channel = sendChannelFor(nodeNum).toInt(),
            emoji = emoji, targetPacketID = targetPacketID,
            convKey = "node:$nodeNum",
        )
    }

    /** Отправить реакцию в групповом чате (broadcast на канал) */
    fun sendReaction(channelIndex: Int, emoji: String, targetPacketID: UInt) {
        sendReactionPacket(
            toAddr = MeshEventParser.BROADCAST_ADDR.toInt(),
            channel = channelIndex,
            emoji = emoji, targetPacketID = targetPacketID,
            convKey = "chan:$channelIndex",
        )
    }

    private fun sendReactionPacket(toAddr: Int, channel: Int, emoji: String,
                                   targetPacketID: UInt, convKey: String) {
        if (!connected) {
            lastError = "Рация не подключена"
            return
        }
        val trimmed = emoji.trim()
        if (trimmed.isEmpty()) return
        val packetID = randomPacketID()
        // 0.15.0 паритет (macOS sendReactionPacket): канальные broadcast-реакции
        // — без ACK (подтверждения от всех нод затопили бы канал — та же политика,
        // что у текста/позиции канала); личные реакции — с ACK (отслеживаем
        // доставку, таймаут 60 с). Hop limit — из настройки рации (паттерн
        // sendText; раньше был зашит 3 — уже, чем настраивает рация)
        val isBroadcast = toAddr == MeshEventParser.BROADCAST_ADDR.toInt()
        val cfgHop = loraInfo?.hopLimit ?: 0u
        val hopLimit = if (cfgHop > 0u) cfgHop else 7u
        val encoded = MeshCBridge.nativeEncodeTextMessage(
            packetID.toInt(), toAddr, channel,
            trimmed.toByteArray(Charsets.UTF_8),
            !isBroadcast, hopLimit.toInt(), targetPacketID.toInt(), 1, // emojiFlag=1 — tapback
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования реакции"
            return
        }
        // Реестр и реакция — ДО отправки (0.15.0: broadcast не регистрируется —
        // ACK не ждёт; паритет с macOS)
        if (!isBroadcast) {
            reactionPackets[packetID] = convKey to targetPacketID
            // 0.15.0 (follow-up S6 из 0.10.1 п.1.7): личная реакция ждёт ACK —
            // таймаут 60 с (симметрично sendText)
            scheduleReactionAckTimeout(packetID, convKey, targetPacketID)
        }
        // Broadcast-реакция оптимистично «доставлено» (ACK не ждём);
        // личная — «⏳» до ACK/NAK (паритет с macOS)
        addReaction(convKey, targetPacketID,
            Reaction(emoji = trimmed, fromNode = myNodeNum, packetID = packetID,
                status = if (isBroadcast) MessageStatus.Delivered else MessageStatus.Sending))
        sendWithRateLimit(encoded, MeshEventParser.PORT_TEXT_MESSAGE,
            "Реакция в очереди — рация ограничивает частую отправку")
        Diagnostics.log("reaction: send $trimmed → target $targetPacketID ($convKey)")
        notifyChanged()
    }

    /** Агрегированные чипы: по одному на эмодзи, count — уникальные ноды */
    fun reactionChips(convKey: String, targetPacketID: UInt): List<ReactionChip> {
        synchronized(this) {
            val list = reactions[reactionStoreKey(convKey, targetPacketID)] ?: return emptyList()
            val order = mutableListOf<String>()
            val groups = mutableMapOf<String, MutablePair2>()
            for (r in list) {
                val key = reactionKey(r.emoji)
                var group = groups[key]
                if (group == null) {
                    order.add(key)
                    group = MutablePair2()
                    group.emoji = r.emoji
                    groups[key] = group
                }
                if (!group.nodes.contains(r.fromNode)) group.nodes.add(r.fromNode)
                if (r.fromNode == myNodeNum) {
                    group.mine = true
                    group.status = r.status
                }
            }
            return order.mapNotNull { key ->
                val g = groups[key] ?: return@mapNotNull null
                ReactionChip(id = key, emoji = g.emoji, count = g.nodes.size,
                    mine = g.mine, myStatus = g.status)
            }
        }
    }

    private class MutablePair2 {
        var emoji: String = ""
        val nodes = mutableListOf<UInt>()
        var mine = false
        var status: MessageStatus? = null
    }

    private fun addReaction(convKey: String, targetPacketID: UInt, reaction: Reaction) {
        val key = reactionStoreKey(convKey, targetPacketID)
        val normKey = reactionKey(reaction.emoji)
        val list = reactions.getOrPut(key) { mutableListOf() }
        // Та же нода + тот же эмодзи — заменяем запись (по одной на ноду)
        val idx = list.indexOfFirst {
            it.fromNode == reaction.fromNode && reactionKey(it.emoji) == normKey
        }
        if (idx >= 0) list[idx] = reaction else list.add(reaction)
        persist()
    }

    private fun updateReactionStatus(convKey: String, targetPacketID: UInt,
                                     packetID: UInt, status: MessageStatus) {
        val key = reactionStoreKey(convKey, targetPacketID)
        val list = reactions[key] ?: return
        val idx = list.indexOfFirst { it.packetID == packetID }
        if (idx >= 0) {
            list[idx].status = status
            persist()
        }
    }

    /** Снять свою реакцию (локально: пакета «отзыв реакции» в Meshtastic нет) */
    fun removeMyReaction(convKey: String, targetPacketID: UInt, emoji: String) {
        synchronized(this) {
            val key = reactionStoreKey(convKey, targetPacketID)
            val normKey = reactionKey(emoji)
            val list = reactions[key] ?: return
            list.removeAll { it.fromNode == myNodeNum && reactionKey(it.emoji) == normKey }
            if (list.isEmpty()) reactions.remove(key) else persist()
        }
        notifyChanged()
    }

    // MARK: Каналы (local admin через ADMIN_APP)

    /** Установить канал на рации: AdminMessage{set_channel} (from==0 — доверенный local admin) */
    fun setChannel(index: Int, name: String, psk: ByteArray, role: ChannelRole) {
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            return
        }
        val packetID = randomPacketID()
        Diagnostics.log("admin: set_channel index=$index name='$name' role=${role.raw} pskSize=${psk.size} [MeshC]")
        val encoded = MeshCBridge.nativeEncodeAdminSetChannel(
            myNodeNum.toInt(), packetID.toInt(), index, role.raw,
            if (psk.isEmpty()) null else psk, name,
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования admin-пакета"
            return
        }
        sendAdminBytes(encoded, packetID, "канал $index '$name'")
    }

    /** Создать secondary-канал на первом свободном индексе (1...7) */
    fun createChannel(name: String, psk: ByteArray) {
        val used = channels.keys.filter { it in 1..7 }.toSet()
        var index = 1
        while (index <= 7 && channels[index]?.isDisabled == false) index++
        if (index > 7) {
            lastError = "Нет свободных слотов каналов (максимум 7 secondary)"
            return
        }
        setChannel(index, name, psk, ChannelRole.Secondary)
    }

    // MARK: Настройки устройства (все через MeshC-кодеры)

    /** Имя узла (owner): AdminMessage{set_owner} */
    fun setDeviceOwnerNames(longName: String, shortName: String) {
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            return
        }
        val packetID = randomPacketID()
        val userID = nodes[myNodeNum]?.userID ?: ""
        val encoded = MeshCBridge.nativeEncodeAdminSetOwner(
            myNodeNum.toInt(), packetID.toInt(), userID, longName, shortName,
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования set_owner"
            return
        }
        sendAdminBytes(encoded, packetID, "set_owner '$longName'/'$shortName'")
    }

    /** Bluetooth: режим спаривания (+ фиксированный PIN). Bluetooth оставляем включённым. */
    fun setBluetoothPairing(mode: Int, fixedPin: UInt) {
        if (bluetoothInfo == null) {
            lastError = "Конфигурация Bluetooth ещё не загружена"
            return
        }
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            return
        }
        val packetID = randomPacketID()
        val encoded = MeshCBridge.nativeEncodeAdminSetBluetooth(
            myNodeNum.toInt(), packetID.toInt(), true, mode, fixedPin.toInt(),
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования set_config bluetooth"
            return
        }
        sendAdminBytes(encoded, packetID, "set_config bluetooth mode=$mode")
    }

    /** LoRa: регион, modem preset, hop limit — полная секция (copy-modify-send) */
    fun setLoRa(region: Int, modemPreset: Int, hopLimit: UInt) {
        val current = loraInfo ?: run {
            lastError = "Конфигурация LoRa ещё не загружена"
            return
        }
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            return
        }
        val packetID = randomPacketID()
        val encoded = MeshCBridge.nativeEncodeAdminSetLora(
            myNodeNum.toInt(), packetID.toInt(),
            current.usePreset, modemPreset,
            current.bandwidth.toInt(), current.spreadFactor.toInt(), current.codingRate.toInt(),
            current.frequencyOffset, region, hopLimit.toInt(),
            current.txEnabled, current.txPower, current.channelNum.toInt(),
            current.overrideDutyCycle, current.sx126xRxBoostedGain,
            current.overrideFrequency, current.paFanDisabled,
            IntArray(current.ignoreIncoming.size) { current.ignoreIncoming[it].toInt() },
            current.ignoreMqtt, current.configOkToMqtt, current.femLnaMode.toInt(),
            current.serialHalOnly, current.transparentMode,
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования set_config lora"
            return
        }
        sendAdminBytes(encoded, packetID, "set_config lora region=$region preset=$modemPreset hop=$hopLimit")
    }

    /** Фиксированные координаты: AdminMessage{set_fixed_position} + жёсткая локальная фиксация */
    fun setFixedPosition(latitude: Double, longitude: Double, altitude: Int?) {
        if (latitude < -90 || latitude > 90 || longitude < -180 || longitude > 180) {
            lastError = "Координаты вне диапазона (широта ±90, долгота ±180)"
            return
        }
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            return
        }
        val packetID = randomPacketID()
        val latI = Math.round(latitude * 1e7).toInt()
        val lonI = Math.round(longitude * 1e7).toInt()
        val encoded = MeshCBridge.nativeEncodeAdminSetFixedPosition(
            myNodeNum.toInt(), packetID.toInt(), latI, lonI,
            altitude != null, altitude ?: 0,
            (System.currentTimeMillis() / 1000).toInt(),
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования set_fixed_position"
            return
        }

        // Жёсткая фиксация: пока пользователь не сбросит позицию,
        // входящие broadcast-координаты своей ноды её не переопределяют
        manualPosition = ManualPosition(latitude, longitude, altitude)
        // Персистим: координаты из настроек переживают перезапуск
        // приложения/сервиса (иначе фиксация терялась после рестарта)
        persist()
        notifyChanged()

        // Оптимистично обновляем свою ноду
        nodes[myNodeNum]?.let { myNode ->
            myNode.latitude = latitude
            myNode.longitude = longitude
            myNode.altitude = altitude
            myNode.lastHeard = Date()
            nodes[myNodeNum] = myNode
        }
        Diagnostics.log("position: manual lock set → %.6f, %.6f (alt $altitude)".format(latitude, longitude))
        sendAdminBytes(encoded, packetID, "set_fixed_position %.5f,%.5f".format(latitude, longitude))

        // POSITION_APP-пакет (механизм RX_SRC_USER): рация получает пакет позиции
        // от своего клиента и сохраняет его как свою позицию (прошивка:
        // PositionModule.handleReceivedProtobuf, isFromUs → setLocalPosition) —
        // так работает официальный клиент. Прошивка 2.7 не применяет
        // AdminMessage.set_fixed_position (ACK есть, позиция не меняется —
        // проверено живьём 24.12: ping ноды показывал старую позицию после
        // ACK), поэтому пакет ещё и распространяет новую позицию в mesh-сеть.
        val posPacketID = randomPacketID()
        val cfgHop = loraInfo?.hopLimit ?: 0u
        val posHopLimit = if (cfgHop > 0u) cfgHop else 7u
        val posEncoded = encodePosition(
            posPacketID, MeshEventParser.BROADCAST_ADDR, 0u,
            latitude, longitude, altitude,
            wantAck = false, wantResponse = false,
            hopLimit = posHopLimit.toInt(),
        )
        if (posEncoded != null) {
            // Порт sendWithRateLimit (паритет с macOS): уважать 10-секундное окно
            // прошивки на POSITION_APP. При прямой отправке, если фиксация
            // позиции стоит в течение 10 с после sendPosition, прошивка
            // зарейтитит пакет — а на прошивке 2.7 это единственный механизм
            // применения позиции (packetID не в pendingAcks → NAK не
            // скоррелирован, пользователь ошибки не увидит).
            sendWithRateLimit(
                posEncoded, MeshEventParser.PORT_POSITION_APP,
                "Фиксация позиции — пакет позиции в очереди",
            )
            Diagnostics.log("position: POSITION_APP-пакет фиксации %.6f, %.6f (отправлен/в очереди)".format(latitude, longitude))
        } else {
            Diagnostics.log("position: ошибка кодирования POSITION_APP-пакета фиксации")
        }
    }

    /** Сброс фиксированных координат: AdminMessage{remove_fixed_position} */
    fun removeFixedPosition() {
        if (manualPosition != null) {
            manualPosition = null
            persist() // сброшенная позиция не восстанавливается при рестарте
            Diagnostics.log("position: manual lock released")
        }
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            return
        }
        val packetID = randomPacketID()
        val encoded = MeshCBridge.nativeEncodeAdminRemoveFixedPosition(
            myNodeNum.toInt(), packetID.toInt(),
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования remove_fixed_position"
            return
        }
        sendAdminBytes(encoded, packetID, "remove_fixed_position")
    }

    // MARK: - Быстрые сообщения (CannedMessageModule)

    /** Запросить быстрые заготовки сообщений рации:
        AdminMessage{get_canned_message_module_messages_request} через MeshC.
        Ответ — ADMIN_APP-пакет с полем 11 (строка через '|'); ACK/NAK по
        request_id — отдельный ROUTING-пакет (в adminRequests не
        регистрируем: результат — сам payload-ответ, а не статус канала).
        Страховка по таймауту — 10 секунд (порт refreshCannedMessages Swift). */
    fun refreshCannedMessages() {
        synchronized(this) {
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (cannedMessagesBusy || pendingCannedSet != null) return
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminGetCannedMessages(
                myNodeNum.toInt(), packetID.toInt(),
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования get_canned"
                notifyChanged()
                return
            }
            pendingCannedGet = packetID
            cannedMessagesBusy = true
            transport.send(encoded)
            Diagnostics.log("admin: get_canned_messages packet=$packetID [MeshC]")
            cannedGetTimeout?.invoke()
            cannedGetTimeout = scheduler.schedule(10_000) {
                synchronized(this) {
                    if (pendingCannedGet != packetID) return@synchronized
                    pendingCannedGet = null
                    cannedMessagesBusy = false
                    statusText = "Быстрые сообщения: рация не ответила"
                    Diagnostics.log("MeshSession: get_canned — таймаут ожидания ответа [MeshC]")
                }
                notifyChanged()
            }
        }
        notifyChanged()
    }

    /** Установить быстрые сообщения: join('|') →
        AdminMessage{set_canned_message_module_messages} через MeshC →
        дождаться ACK/NAK по request_id (механизм adminRequests; статус —
        свой, не «Канал сохранён»). Пустой список — явная команда «очистить»
        (энкодер всегда пишет поле 36, даже с пустой строкой).
        Config-перезапрос не нужен: canned messages не входят в config-дамп. */
    fun setCannedMessages(messages: List<String>) {
        synchronized(this) {
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (cannedMessagesBusy || pendingCannedSet != null) return
            val joined = messages.joinToString("|")
            val joinedBytes = joined.toByteArray()
            // Прошивка хранит messages в char[201]: 200 БАЙТ + NUL (ревью P1.2).
            // Строка длиннее обрезается strncpy без NUL (UB прошивки) и рвётся
            // посередине UTF-8. Жёсткий лимит на уровне сессии; UI предупреждает
            // о суммарной длине в БАЙТАХ. Порт setCannedMessages Swift.
            if (joinedBytes.size > 200) {
                lastError = "Слишком длинно: рация хранит не более 200 байт (у вас ${joinedBytes.size})"
                Diagnostics.log("MeshSession: set_canned отклонён — ${joinedBytes.size} байт > 200 [MeshC]")
                notifyChanged()
                return
            }
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminSetCannedMessages(
                myNodeNum.toInt(), packetID.toInt(), joined,
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования set_canned"
                notifyChanged()
                return
            }
            adminRequests[packetID] = "быстрые сообщения"
            pendingCannedSet = packetID
            cannedMessagesBusy = true
            transport.send(encoded)
            Diagnostics.log("admin: set_canned_messages (${messages.size} шт., " +
                "${joinedBytes.size} байт) [MeshC]")
            statusText = "Сохраняю быстрые сообщения на рации…"
            // Таймаут ACK/NAK (P3-хвост ревью 06): при потере ACK busy не виснет
            cannedSetTimeout?.invoke()
            cannedSetTimeout = scheduler.schedule(10_000) {
                synchronized(this) {
                    if (pendingCannedSet != packetID) return@synchronized
                    pendingCannedSet = null
                    cannedMessagesBusy = false
                    statusText = "Быстрые сообщения: нет подтверждения сохранения (ACK не пришёл)"
                    Diagnostics.log("MeshSession: set_canned — нет ACK за 10 с [MeshC]")
                }
                notifyChanged()
            }
        }
        notifyChanged()
    }

    /** ADMIN_APP-ответ с canned messages (AdminMessage{11}): строка через
        '|' → список; пустые элементы отбрасываются (хвостовой разделитель
        или пустой список рации). Ответ может прийти и после таймаута
        get-запроса — список всё равно обновляем (данные валидны).
        Порт applyCannedMessagesResponse Swift. */
    private fun applyCannedMessagesResponse(raw: String) {
        if (pendingCannedGet == null) {
            // Запоздалый/незапрошенный ответ (pending get нет): кэш
            // обновляется — данные валидны. Корреляция payload-ответов по
            // packet_id невозможна (AdminMessage{11} не несёт request_id):
            // запоздалый ответ может «украсть» pending нового get
            // (A-during-B — дизайн-трейдoff, ревью 06 P3; impact ограничен:
            // данные кэша валидны, busy снимается раньше таймаута).
            Diagnostics.log("MeshSession: canned-ответ без pending get — кэш обновлён (запоздалый) [MeshC]")
        }
        cannedGetTimeout?.invoke()
        cannedGetTimeout = null
        pendingCannedGet = null
        cannedMessages = raw.split('|').filter { it.isNotEmpty() }
        if (pendingCannedSet == null) {
            cannedMessagesBusy = false
            statusText = "Быстрые сообщения загружены"
        }
        Diagnostics.log("admin: быстрые сообщения загружены (${cannedMessages.size} шт.) [MeshC]")
        notifyChanged()
    }

    // MARK: - Конфигурации модулей (ModuleConfig / PositionConfig)

    /** Запросить конфиг модуля рации: для четырёх модулей —
        AdminMessage{get_module_config_request} через MeshC (ответ — полная
        секция в AdminMessage{8}); для позиции — AdminMessage{get_config_request:
        POSITION_CONFIG} (PositionConfig живёт в config.proto, ответ —
        AdminMessage{6: Config{position}}). Ответ может прийти и после
        таймаута — кэш всё равно обновляем (данные валидны). Страховка по
        таймауту — 10 секунд. Порт refreshModuleConfig Swift. */
    fun refreshModuleConfig(kind: ModuleConfigKind) {
        synchronized(this) {
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (moduleConfigBusy || pendingModuleSet != null) return
            val packetID = randomPacketID()
            val moduleType = when (kind) {
                ModuleConfigKind.TELEMETRY -> MeshCBridge.ModuleConfigType.TELEMETRY
                ModuleConfigKind.NEIGHBOR_INFO -> MeshCBridge.ModuleConfigType.NEIGHBORINFO
                ModuleConfigKind.STORE_FORWARD -> MeshCBridge.ModuleConfigType.STOREFORWARD
                ModuleConfigKind.EXTERNAL_NOTIFICATION -> MeshCBridge.ModuleConfigType.EXTNOTIF
                ModuleConfigKind.POSITION -> -1 /* отдельный энкодер */
            }
            val encoded = if (kind == ModuleConfigKind.POSITION) {
                MeshCBridge.nativeEncodeAdminGetPositionConfig(
                    myNodeNum.toInt(), packetID.toInt(),
                )
            } else {
                MeshCBridge.nativeEncodeAdminGetModuleConfig(
                    myNodeNum.toInt(), packetID.toInt(), moduleType,
                )
            }
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования get для ${kind.label}"
                notifyChanged()
                return
            }
            pendingModuleGet = packetID to kind
            moduleConfigBusy = true
            transport.send(encoded)
            Diagnostics.log("admin: get_module_config ${kind.label} packet=$packetID [MeshC]")
            moduleGetTimeout?.invoke()
            moduleGetTimeout = scheduler.schedule(10_000) {
                synchronized(this) {
                    if (pendingModuleGet?.first != packetID) return@synchronized
                    pendingModuleGet = null
                    moduleConfigBusy = false
                    statusText = "${kind.label}: рация не ответила"
                    Diagnostics.log("MeshSession: get_module_config ${kind.label} — таймаут ожидания ответа [MeshC]")
                }
                notifyChanged()
            }
        }
        notifyChanged()
    }

    /** Отправка уже закодированных байт установки конфига модуля + корреляция
        ACK/NAK (паттерн sendAdminBytes, но без scheduleConfigRefresh:
        ModuleConfig не входит в config-дамп; вместо него после ACK —
        best-effort перезапрос модуля, см. scheduleModuleSetRefresh) */
    private fun sendModuleSetBytes(encoded: ByteArray, packetID: UInt, kind: ModuleConfigKind) {
        adminRequests[packetID] = "модуль ${kind.label}"
        pendingModuleSet = packetID to kind
        moduleConfigBusy = true
        transport.send(encoded)
        Diagnostics.log("admin: set_module_config ${kind.label} packet=$packetID [MeshC]")
        statusText = "Сохраняю ${kind.label} на рации…"
        // Таймаут ACK/NAK (P3-хвост ревью 06): страховка от потерянного ACK
        // (после успешного ACK рация обычно перезагружается — pending чистит обрыв)
        moduleSetTimeout?.invoke()
        moduleSetTimeout = scheduler.schedule(10_000) {
            synchronized(this) {
                val ms = pendingModuleSet ?: return@synchronized
                if (ms.first != packetID) return@synchronized
                pendingModuleSet = null
                moduleConfigBusy = false
                statusText = "${kind.label}: нет подтверждения сохранения (ACK не пришёл)"
                Diagnostics.log("MeshSession: set_module_config ${kind.label} — нет ACK за 10 с [MeshC]")
            }
            notifyChanged()
        }
    }

    /** Установка конфига модуля телеметрии: полная TelemetryConfig-секция
        (copy-modify-send — черновик UI инициализируется из кэша сессии) →
        AdminMessage{set_module_config} → ACK/NAK по request_id. Прошивка
        заменяет секцию целиком и перезагружает рацию (~7 c после ACK;
        BLE-обрыв → авто-reconnect). Требует загруженного кэша.
        Порт setTelemetryConfig Swift. */
    fun setTelemetryConfig(cfg: ModuleTelemetryConfig) {
        synchronized(this) {
            if (telemetryConfig == null) {
                lastError = "Конфигурация телеметрии ещё не загружена — «Обновить с рации»"
                notifyChanged()
                return
            }
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (moduleConfigBusy || pendingModuleSet != null) return
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminSetTelemetry(
                myNodeNum.toInt(), packetID.toInt(),
                cfg.deviceUpdateInterval.toInt(), cfg.environmentUpdateInterval.toInt(),
                cfg.environmentMeasurementEnabled, cfg.environmentScreenEnabled,
                cfg.environmentDisplayFahrenheit, cfg.airQualityEnabled,
                cfg.airQualityInterval.toInt(), cfg.powerMeasurementEnabled,
                cfg.powerUpdateInterval.toInt(), cfg.powerScreenEnabled,
                cfg.healthMeasurementEnabled, cfg.healthUpdateInterval.toInt(),
                cfg.healthScreenEnabled, cfg.deviceTelemetryEnabled,
                cfg.airQualityScreenEnabled,
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования set telemetry"
                notifyChanged()
                return
            }
            sendModuleSetBytes(encoded, packetID, ModuleConfigKind.TELEMETRY)
        }
        notifyChanged()
    }

    /** Установка конфига «соседи» (NeighborInfoConfig). Прошивка клампит
        updateInterval < 14400 c → 21600 c (предупреждение — в UI).
        Порт setNeighborInfoConfig Swift. */
    fun setNeighborInfoConfig(cfg: ModuleNeighborInfoConfig) {
        synchronized(this) {
            if (neighborInfoConfig == null) {
                lastError = "Конфигурация Neighbor Info ещё не загружена — «Обновить с рации»"
                notifyChanged()
                return
            }
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (moduleConfigBusy || pendingModuleSet != null) return
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminSetNeighborInfo(
                myNodeNum.toInt(), packetID.toInt(),
                cfg.enabled, cfg.updateInterval.toInt(), cfg.transmitOverLora,
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования set neighbor_info"
                notifyChanged()
                return
            }
            sendModuleSetBytes(encoded, packetID, ModuleConfigKind.NEIGHBOR_INFO)
        }
        notifyChanged()
    }

    /** Установка конфига store-and-forward (StoreForwardConfig).
        Порт setStoreForwardConfig Swift. */
    fun setStoreForwardConfig(cfg: ModuleStoreForwardConfig) {
        synchronized(this) {
            if (storeForwardConfig == null) {
                lastError = "Конфигурация Store & Forward ещё не загружена — «Обновить с рации»"
                notifyChanged()
                return
            }
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (moduleConfigBusy || pendingModuleSet != null) return
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminSetStoreForward(
                myNodeNum.toInt(), packetID.toInt(),
                cfg.enabled, cfg.heartbeat, cfg.records.toInt(),
                cfg.historyReturnMax.toInt(), cfg.historyReturnWindow.toInt(), cfg.isServer,
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования set store_forward"
                notifyChanged()
                return
            }
            sendModuleSetBytes(encoded, packetID, ModuleConfigKind.STORE_FORWARD)
        }
        notifyChanged()
    }

    /** Установка конфига внешнего уведомления (ExternalNotificationConfig).
        Порт setExternalNotificationConfig Swift. */
    fun setExternalNotificationConfig(cfg: ModuleExternalNotificationConfig) {
        synchronized(this) {
            if (externalNotificationConfig == null) {
                lastError = "Конфигурация внешнего уведомления ещё не загружена — «Обновить с рации»"
                notifyChanged()
                return
            }
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (moduleConfigBusy || pendingModuleSet != null) return
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminSetExternalNotification(
                myNodeNum.toInt(), packetID.toInt(),
                cfg.enabled, cfg.outputMs.toInt(), cfg.output.toInt(), cfg.active,
                cfg.alertMessage, cfg.alertBell, cfg.usePwm,
                cfg.outputVibra.toInt(), cfg.outputBuzzer.toInt(),
                cfg.alertMessageVibra, cfg.alertMessageBuzzer,
                cfg.alertBellVibra, cfg.alertBellBuzzer,
                cfg.nagTimeout.toInt(), cfg.useI2SAsBuzzer,
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования set external_notification"
                notifyChanged()
                return
            }
            sendModuleSetBytes(encoded, packetID, ModuleConfigKind.EXTERNAL_NOTIFICATION)
        }
        notifyChanged()
    }

    /** Установка позиционных настроек (PositionConfig, config.proto):
        AdminMessage{set_config: Config{position}} — полная секция
        (copy-modify-send). Прошивка заменяет секцию и перезагружает рацию.
        Порт setPositionConfig Swift. */
    fun setPositionConfig(cfg: RadioPositionConfig) {
        synchronized(this) {
            if (positionConfig == null) {
                lastError = "Позиционные настройки ещё не загружены — «Обновить с рации»"
                notifyChanged()
                return
            }
            if (!connected || myNodeNum == 0u) {
                lastError = "Рация не подключена"
                notifyChanged()
                return
            }
            if (moduleConfigBusy || pendingModuleSet != null) return
            val packetID = randomPacketID()
            val encoded = MeshCBridge.nativeEncodeAdminSetPositionConfig(
                myNodeNum.toInt(), packetID.toInt(),
                cfg.positionBroadcastSecs.toInt(), cfg.positionBroadcastSmartEnabled,
                cfg.fixedPosition, cfg.gpsEnabled,
                cfg.gpsUpdateInterval.toInt(), cfg.gpsAttemptTime.toInt(),
                cfg.positionFlags.toInt(), cfg.rxGpio.toInt(), cfg.txGpio.toInt(),
                cfg.broadcastSmartMinimumDistance.toInt(),
                cfg.broadcastSmartMinimumIntervalSecs.toInt(),
                cfg.gpsEnGpio.toInt(), cfg.gpsMode.toInt(),
            )
            if (encoded == null) {
                lastError = "MeshC: ошибка кодирования set position_config"
                notifyChanged()
                return
            }
            sendModuleSetBytes(encoded, packetID, ModuleConfigKind.POSITION)
        }
        notifyChanged()
    }

    /** ADMIN_APP-ответ с конфигом модуля (AdminMessage{8}): секция определяется
        тегом oneof (mc_module). Кэш обновляется всегда (данные валидны, даже
        если get-таймаут уже сработал); pending и busy снимаются, если секция
        соответствует ожидавшему get. Порт applyModuleConfigResponse Swift. */
    private fun applyModuleConfigResponse(data: ModuleConfigData) {
        val kind = when (data.module) {
            MeshCBridge.ModuleConfigType.TELEMETRY -> ModuleConfigKind.TELEMETRY
            MeshCBridge.ModuleConfigType.NEIGHBORINFO -> ModuleConfigKind.NEIGHBOR_INFO
            MeshCBridge.ModuleConfigType.STOREFORWARD -> ModuleConfigKind.STORE_FORWARD
            MeshCBridge.ModuleConfigType.EXTNOTIF -> ModuleConfigKind.EXTERNAL_NOTIFICATION
            else -> {
                Diagnostics.log("admin: неизвестный модуль $data.module — кэш не обновлён [MeshC]")
                return
            }
        }
        data.telemetry?.let { telemetryConfig = it }
        data.neighborInfo?.let { neighborInfoConfig = it }
        data.storeForward?.let { storeForwardConfig = it }
        data.externalNotification?.let { externalNotificationConfig = it }
        Diagnostics.log("admin: конфиг модуля ${kind.label} загружен [MeshC]")
        if (pendingModuleGet?.second == kind) {
            // Таймер гасим ТОЛЬКО для того запроса, на который пришёл ответ
            // (ревью P1.4: безусловный cancel проглатывал таймер нового get,
            // если приходил запоздалый ответ старого — busy мог зависнуть).
            // Порт applyModuleConfigResponse Swift.
            moduleGetTimeout?.invoke()
            moduleGetTimeout = null
            pendingModuleGet = null
            moduleConfigBusy = false
            statusText = "${kind.label}: конфигурация получена"
        }
    }

    /** Ответ/дамп с PositionConfig (AdminMessage{6: Config{position}} или
        FromRadio.config): кэш обновляется всегда; pending get-запроса
        снимается, если это был именно он. fromDump=true — вызов из config-
        дампа (секция приходит без запроса): pending НЕ снимается (P3-хвост
        ревью 06 — дамп «крадёт» pending position-get; корреляция payload-
        ответов по packet_id невозможна: AdminMessage{6} не несёт request_id).
        Порт applyPositionConfigResponse Swift. */
    private fun applyPositionConfigResponse(pc: PositionConfigData, fromDump: Boolean = false) {
        positionConfig = RadioPositionConfig(
            positionBroadcastSecs = pc.positionBroadcastSecs,
            positionBroadcastSmartEnabled = pc.smartEnabled,
            fixedPosition = pc.fixedPosition,
            gpsEnabled = pc.gpsEnabled,
            gpsUpdateInterval = pc.gpsUpdateInterval,
            gpsAttemptTime = pc.gpsAttemptTime,
            positionFlags = pc.positionFlags,
            rxGpio = pc.rxGpio,
            txGpio = pc.txGpio,
            broadcastSmartMinimumDistance = pc.smartMinDistance,
            broadcastSmartMinimumIntervalSecs = pc.smartMinIntervalSecs,
            gpsEnGpio = pc.gpsEnGpio,
            gpsMode = pc.gpsMode,
        )
        Diagnostics.log("admin: позиционные настройки загружены (broadcast=${pc.positionBroadcastSecs} c) [MeshC]")
        if (fromDump) {
            if (pendingModuleGet?.second == ModuleConfigKind.POSITION) {
                Diagnostics.log("MeshSession: config-дамп — pending position get не снят (дамп не ответ на get) [MeshC]")
            }
            return
        }
        if (pendingModuleGet?.second == ModuleConfigKind.POSITION) {
            moduleGetTimeout?.invoke()
            moduleGetTimeout = null
            pendingModuleGet = null
            moduleConfigBusy = false
            statusText = "Позиционные настройки загружены"
        }
    }

    /** Best-effort перезапрос модуля после ACK установки: прошивка могла
        клампит значения; ответ обычно приходит до перезагрузки (~7 c).
        При обрыве соединения отменяется (pending чистит handleConnectionChanged). */
    private fun scheduleModuleSetRefresh(kind: ModuleConfigKind) {
        moduleSetRefresh?.invoke()
        moduleSetRefresh = scheduler.schedule(3_000) {
            synchronized(this) {
                moduleSetRefresh = null
            }
            refreshModuleConfig(kind)
        }
    }

    /** Включить/выключить показ позиционных рассылок каналов как сообщений
        в чатах каналов (Настройки → Геопозиции в чатах); персистится
        в ChatStore */
    fun setShowChannelPositions(enabled: Boolean) {
        synchronized(this) { showChannelPositions = enabled }
        persist()
        Diagnostics.log("showChannelPositions = $enabled")
        notifyChanged()
    }

    // MARK: - Алерты нод (Настройки → Алерты)

    /** Включить/выключить алерты нод; персистится в ChatStore
        (порт setAlertsEnabled macOS) */
    fun setAlertsEnabled(enabled: Boolean) {
        synchronized(this) { alertsEnabled = enabled }
        persist()
        Diagnostics.log("alerts: enabled=$enabled")
        notifyChanged()
    }

    /** Ограничить алерты избранными нодами (иначе — все, кроме своей) */
    fun setAlertsFavoritesOnly(favoritesOnly: Boolean) {
        synchronized(this) { alertsFavoritesOnly = favoritesOnly }
        persist()
        notifyChanged()
    }

    /** Порог батареи для алерта, % (5...50; сеттер клампит) */
    fun setBatteryAlertThreshold(percent: Int) {
        synchronized(this) { batteryAlertThreshold = percent.coerceIn(5, 50) }
        persist()
        notifyChanged()
    }

    /** Порог «не слышна», часов (1...168; сеттер клампит) */
    fun setNotHeardAlertHours(hours: Int) {
        synchronized(this) { notHeardAlertHours = hours.coerceIn(1, 168) }
        persist()
        notifyChanged()
    }

    /** Переключатель «новая нода в сети»: уведомление о первом NodeInfo
        незнакомой ноды после загрузки базы; персистится в ChatStore */
    fun setNotifyAboutNewNodes(enabled: Boolean) {
        synchronized(this) { notifyAboutNewNodes = enabled }
        persist()
        notifyChanged()
    }

    /** Переключатель «нода пропала (не слышна N часов)»: отдельный
        вкл/выкл алерта «не слышна»; персистится в ChatStore */
    fun setNotHeardAlertEnabled(enabled: Boolean) {
        synchronized(this) { notHeardAlertEnabled = enabled }
        persist()
        notifyChanged()
    }

    /** Оценить алерты нод: батарея ≤ порога / не слышна ≥ N часов
        (порт evaluateNodeAlerts macOS). Вызывается при изменении батареи
        (nodeinfo/telemetry) и таймером сервиса (раз в минуту).
        Дедупликация: каждое условие срабатывает один раз, перезаряжается
        при восстановлении. Своя нода не алертится; «только избранные» —
        лишь favoriteNodes. Спец-значения батареи прошивки (101 = USB,
        1001 = неизвестно) пропускаются — только реальные проценты 0...100. */
    fun evaluateNodeAlerts(now: Date = Date()) {
        val alerts = mutableListOf<Pair<MeshNode, String>>()
        synchronized(this) {
            if (!alertsEnabled || !connected) return
            for ((num, node) in nodes) {
                if (num == myNodeNum) continue
                if (alertsFavoritesOnly && !favoriteNodes.contains(num)) continue
                node.batteryLevel?.let { lvl ->
                    if (lvl <= 100u) {
                        if (lvl <= batteryAlertThreshold.toUInt()) {
                            if (alertedBattery.add(num)) {
                                alerts.add(node to "Батарея $lvl% — ниже порога $batteryAlertThreshold%")
                            }
                        } else {
                            alertedBattery.remove(num) // восстановилась — перезарядка
                        }
                    }
                }
                // «Нода пропала» — отдельный переключатель (батарея — под общим)
                if (notHeardAlertEnabled) {
                    node.lastHeard?.let { last ->
                        val hours = (now.time - last.time) / 3_600_000.0
                        if (hours >= notHeardAlertHours) {
                            if (alertedNotHeard.add(num)) {
                                alerts.add(node to "Не слышна ${hours.toLong()} ч — порог $notHeardAlertHours ч")
                            }
                        } else {
                            alertedNotHeard.remove(num) // снова слышна — перезарядка
                        }
                    }
                }
            }
        }
        alerts.forEach { fireAlert(it.first, it.second) }
    }

    private fun fireAlert(node: MeshNode, body: String) {
        Diagnostics.log("alert: ${node.displayName} — $body")
        onAlert?.invoke(node.displayName, body, node.num)
    }

    // MARK: GPS телефона для своей ноды

    /** Включить/выключить использование GPS телефона для позиции своей ноды
        (Настройки → Координаты). Локатор запускает/останавливает сервис. */
    fun setPhoneGpsEnabled(enabled: Boolean) {
        synchronized(this) {
            phoneGpsEnabled = enabled
            // Ошибку сбрасываем при любом переключении (в т.ч. ручном выкл.)
            phoneGpsError = null
            if (!enabled) {
                phoneGpsFix = null
                // При выключении GPS возвращаем своей ноде ручную позицию
                // (если задана), иначе её восстановит nodeinfo рации
                manualPosition?.let { mp ->
                    nodes[myNodeNum]?.let { myNode ->
                        myNode.latitude = mp.latitude
                        myNode.longitude = mp.longitude
                        mp.altitude?.let { myNode.altitude = it }
                    }
                }
            }
        }
        persist()
        notifyChanged()
        Diagnostics.log("MeshSession: phoneGps enabled=$enabled")
    }

    /** Фикс GPS телефона (от локатора). При включённом GPS применяется к
        своей ноде: маркер на карте, список, карточка, расстояния — все
        используют эти координаты. */
    fun updatePhoneGpsFix(latitude: Double, longitude: Double, accuracy: Float) {
        synchronized(this) {
            if (!phoneGpsEnabled) return
            phoneGpsFix = PhoneGpsFix(latitude, longitude, accuracy)
            phoneGpsError = null
            // Применяем к своей ноде (карта/список/карточка читают nodes[myNodeNum])
            nodes[myNodeNum]?.let { myNode ->
                myNode.latitude = latitude
                myNode.longitude = longitude
            }
        }
        notifyChanged()
    }

    /** Ошибка GPS телефона (нет разрешения / геолокация выключена) — для UI. */
    fun setPhoneGpsError(message: String?) {
        synchronized(this) { phoneGpsError = message }
        notifyChanged()
    }

    // MARK: Непрочитанные

    /** Число непрочитанных в разговоре (ключ "node:N" / "chan:N") */
    fun unreadCount(convKey: String): Int = synchronized(this) {
        unreadCounts[convKey] ?: 0
    }

    /** Разговор открыт в UI — сбросить его счётчик */
    fun markConversationRead(convKey: String) {
        synchronized(this) { unreadCounts.remove(convKey) }
        notifyChanged()
    }

    /** Установить/снять активный разговор (вызывается экранами чата) */
    fun setActiveConversation(convKey: String?) {
        synchronized(this) { activeConvKey = convKey }
        notifyChanged()
    }

    // MARK: Управление нодами (избранное / игнор / mute / удаление)

    /** Вид операции над нодой (корреляция ACK/NAK и откат) */
    enum class NodeOpKind(val label: String) {
        Remove("remove_by_nodenum"),
        FavAdd("set_favorite_node"),
        FavRemove("remove_favorite_node"),
        IgnAdd("set_ignored_node"),
        IgnRemove("remove_ignored_node"),
        MuteToggle("toggle_muted_node"),
    }

    fun isFavorite(nodeNum: UInt): Boolean = synchronized(this) { favoriteNodes.contains(nodeNum) }
    fun isIgnored(nodeNum: UInt): Boolean = synchronized(this) { ignoredNodes.contains(nodeNum) }
    fun isMuted(nodeNum: UInt): Boolean = synchronized(this) { mutedNodes.contains(nodeNum) }
    fun isChannelMuted(channelIndex: Int): Boolean = synchronized(this) { mutedChannels.contains(channelIndex) }

    /** Заглушить/включить уведомления канала: локальная настройка (у
        каналов нет admin-mute на рации), персист в ChatStore; сообщения
        остаются в истории и в счётчике непрочитанных — как у muted-нод */
    fun toggleChannelMuted(channelIndex: Int) {
        synchronized(this) {
            if (!mutedChannels.add(channelIndex)) mutedChannels.remove(channelIndex)
        }
        persist()
        notifyChanged()
    }

    /** Добавить/убрать ноду из избранного (избранные — первыми в списке) */
    fun toggleFavorite(nodeNum: UInt) {
        sendNodeOp(if (isFavorite(nodeNum)) NodeOpKind.FavRemove else NodeOpKind.FavAdd, nodeNum)
    }

    /** Игнорировать ноду: рация игнорирует её пакеты; UI приглушает ноду,
         уведомления не шлются */
    fun toggleIgnored(nodeNum: UInt) {
        sendNodeOp(if (isIgnored(nodeNum)) NodeOpKind.IgnRemove else NodeOpKind.IgnAdd, nodeNum)
    }

    /** Заглушить ноду: без уведомлений; сообщения остаются в истории */
    fun toggleMuted(nodeNum: UInt) {
        sendNodeOp(NodeOpKind.MuteToggle, nodeNum)
    }

    /** Удалить ноду из nodedb рации; после ACK клиент стирает кэш ноды
         и историю чата. Необратимо на стороне рации. */
    fun removeNode(nodeNum: UInt) {
        sendNodeOp(NodeOpKind.Remove, nodeNum)
    }

    private fun sendNodeOp(kind: NodeOpKind, nodeNum: UInt) {
        if (!connected || myNodeNum == 0u) {
            lastError = "Рация не подключена"
            notifyChanged()
            return
        }
        val field = when (kind) {
            NodeOpKind.Remove -> MeshCBridge.NodeOpField.REMOVE_BY_NODENUM
            NodeOpKind.FavAdd -> MeshCBridge.NodeOpField.SET_FAVORITE_NODE
            NodeOpKind.FavRemove -> MeshCBridge.NodeOpField.REMOVE_FAVORITE_NODE
            NodeOpKind.IgnAdd -> MeshCBridge.NodeOpField.SET_IGNORED_NODE
            NodeOpKind.IgnRemove -> MeshCBridge.NodeOpField.REMOVE_IGNORED_NODE
            NodeOpKind.MuteToggle -> MeshCBridge.NodeOpField.TOGGLE_MUTED_NODE
        }
        val packetID = randomPacketID()
        val encoded = MeshCBridge.nativeEncodeAdminNodeOp(
            myNodeNum.toInt(), packetID.toInt(), field, nodeNum.toInt(),
        )
        if (encoded == null) {
            lastError = "MeshC: ошибка кодирования операции над нодой"
            notifyChanged()
            return
        }
        // Оптимистичное локальное состояние (при NAK — откат, как с реакциями)
        applyNodeOpOnSend(kind, nodeNum)
        nodeOps[packetID] = kind to nodeNum
        transport.send(encoded)
        Diagnostics.log("nodeop: ${kind.label} !%08x".format(nodeNum.toLong()) + " pid=$packetID [MeshC]")
        statusText = "Отправляю операцию над нодой на рацию…"
        notifyChanged()
    }

    /** Оптимистичное состояние при отправке */
    private fun applyNodeOpOnSend(kind: NodeOpKind, nodeNum: UInt) {
        when (kind) {
            NodeOpKind.FavAdd -> favoriteNodes.add(nodeNum)
            NodeOpKind.FavRemove -> favoriteNodes.remove(nodeNum)
            NodeOpKind.IgnAdd -> ignoredNodes.add(nodeNum)
            NodeOpKind.IgnRemove -> ignoredNodes.remove(nodeNum)
            NodeOpKind.MuteToggle -> if (!mutedNodes.add(nodeNum)) mutedNodes.remove(nodeNum)
            NodeOpKind.Remove -> {} // без оптимизации — состояние меняется по ACK
        }
        persist()
    }

    /** NAK: откат оптимистичного состояния */
    private fun rollbackNodeOp(kind: NodeOpKind, nodeNum: UInt) {
        when (kind) {
            NodeOpKind.FavAdd -> favoriteNodes.remove(nodeNum)
            NodeOpKind.FavRemove -> favoriteNodes.add(nodeNum)
            NodeOpKind.IgnAdd -> ignoredNodes.remove(nodeNum)
            NodeOpKind.IgnRemove -> ignoredNodes.add(nodeNum)
            NodeOpKind.MuteToggle -> if (!mutedNodes.add(nodeNum)) mutedNodes.remove(nodeNum)
            NodeOpKind.Remove -> {}
        }
        persist()
    }

    // MARK: Вспомогательное

    private fun sendAdminBytes(data: ByteArray, packetID: UInt, description: String) {
        adminRequests[packetID] = description
        transport.send(data)
        Diagnostics.log("admin: $description [MeshC]")
        statusText = "Сохраняю настройки на рации…"
        scheduleConfigRefresh()
        notifyChanged()
    }

    /** Входящий POSITION_APP от другой ноды → сообщение геопозиции в чат:
        личное сообщение — личный чат с отправителем, broadcast — чат
        канала. Позиция отправителя обновляется ВСЕГДА (карта, расстояния —
        broadcast-позиции нод основной источник координат mesh, как в
        официальном клиенте). Сообщения: личные — всегда; рассылки каналов —
        только при включённой настройке showChannelPositions (по умолчанию
        выключено — авто-рассылки прошивки не заспамляют чаты каналов).
        Дедупликация: та же нода с теми же координатами в течение 5 минут
        пропускается — дублирующая доставка (MQTT+LoRa) не спамят чат.
        (0,0) = GPS без фикса — пропускается (единая проверка hasValidPosition) */
    /** Входящая геопозиция. suppressChat — позиция-ответ на ping-запрос
        уровня приёма: позиция ноды обновляется (как всегда), но сообщение в
        чат не добавляется, непрочитанные/уведомления не начисляются и
        дедуп-трекер не пишется (последующая штатная рассылка той же позиции
        покажется в чате как обычное сообщение; порт appendPositionMessage
        Swift) */
    private fun appendPositionMessage(pkt: MeshEvent.MeshPacketEvent, suppressChat: Boolean = false) {
        val latI = pkt.posLatitudeI ?: return
        val lonI = pkt.posLongitudeI ?: return
        val lat = latI / 1e7
        val lon = lonI / 1e7
        if (lat == 0.0 && lon == 0.0) return
        val isBroadcast = pkt.to == MeshEventParser.BROADCAST_ADDR

        // Позиция отправителя — всегда (независимо от настройки показа
        // сообщений): нода уже есть в базе (источник имени — node_info).
        // Новый экземпляр (copy) — мутация того же не перерисует открытую
        // карточку (Compose strong skipping)
        synchronized(this) {
            nodes[pkt.from]?.let { base ->
                nodes[pkt.from] = base.copy(
                    latitude = lat,
                    longitude = lon,
                    altitude = pkt.posAltitude ?: base.altitude,
                    lastHeard = Date(),
                )
            }
        }

        // Позиция-ответ ping-запроса: позиция обновлена — в чат не идём
        if (suppressChat) {
            Diagnostics.log("position: ответ-позиция ping-запроса от ${pkt.from} → позиция ноды обновлена, в чат не добавляется [MeshC]")
            return
        }

        // Рассылки каналов: сообщение — только при включённой настройке
        if (isBroadcast && !showChannelPositions) {
            Diagnostics.log("position: broadcast от ${pkt.from} → позиция ноды обновлена, сообщение скрыто (настройка)")
            return
        }
        synchronized(this) {
            val last = lastPositionMessages[pkt.from]
            if (last != null && last.first == latI && last.second == lonI &&
                System.currentTimeMillis() - last.third.time < 300_000
            ) {
                Diagnostics.log("position: дубликат от ${pkt.from} пропущен (дедуп 5 мин)")
                return
            }
            lastPositionMessages[pkt.from] = Triple(latI, lonI, Date())
        }
        val alt = pkt.posAltitude
        val msg = ChatMessage(
            packetID = pkt.id, fromNode = pkt.from,
            text = locationText(lat, lon, alt),
            isIncoming = true, status = MessageStatus.Delivered,
            channelIndex = pkt.channel.toInt(),
            latitude = lat, longitude = lon, altitude = alt,
        )
        if (isBroadcast) {
            appendChannelMessage(msg, pkt.channel.toInt())
        } else {
            appendMessage(msg, pkt.from)
        }
        val convKey = if (isBroadcast) "chan:${pkt.channel.toInt()}" else "node:${pkt.from}"
        Diagnostics.log("position: сообщение от ${pkt.from} → $convKey (${msg.text}) [MeshC]")
        // Непрочитанные: считаем, если разговор не открыт в UI
        if (convKey != activeConvKey) {
            unreadCounts[convKey] = (unreadCounts[convKey] ?: 0) + 1
            Diagnostics.log("unread: $convKey → ${unreadCounts[convKey]}")
        }
        onIncomingMessage?.invoke(msg, convKey)
    }

    private fun appendMessage(message: ChatMessage, nodeNum: UInt) {
        val list = conversations.getOrPut(nodeNum) { mutableListOf() }
        list.add(message)
        // Кап памяти: с пагинацией (0.16.0 §1) список в памяти может превышать
        // окно (пользователь грузит страницы) — трим не должен съедать
        // загруженные сообщения: выпавший диапазон rowid'ов становится
        // недостижим до рестарта (курсор не перепривязывается — ревью 30.12,
        // P2-1). 5000 — страховка от патологических сессий, не рабочий лимит.
        // Полный фикс (перепривязка курсора при триме) — беклог
        if (list.size > 5000) {
            conversations[nodeNum] = list.takeLast(5000).toMutableList()
        }
        persist()
    }

    private fun appendChannelMessage(message: ChatMessage, channel: Int) {
        val list = channelMessages.getOrPut(channel) { mutableListOf() }
        list.add(message)
        // Кап памяти — см. appendMessage (ревью 30.12, P2-1)
        if (list.size > 5000) {
            channelMessages[channel] = list.takeLast(5000).toMutableList()
        }
        persist()
    }

    /** Запланировать таймаут ACK для пакета (долг S6): если ACK/NAK не пришёл
        за ACK_TIMEOUT_MS — помечаем Failed («нет подтверждения доставки»).
        Самоочистка при срабатывании (если pendingAcks уже снят ACK/NAK/удалением
        — молча выходим). Отменяется при ACK/NAK и удалении сообщения. */
    private fun scheduleAckTimeout(packetID: UInt, nodeNum: UInt) {
        ackTimeouts[packetID]?.invoke()
        ackTimeouts[packetID] = scheduler.schedule(ACK_TIMEOUT_MS) {
            synchronized(this) {
                ackTimeouts.remove(packetID)
                if (pendingAcks[packetID] != null) {
                    pendingAcks.remove(packetID)
                    updateMessageStatus(packetID, nodeNum, MessageStatus.Failed,
                        "нет подтверждения доставки (ACK не пришёл за ${ACK_TIMEOUT_MS / 1000} с)")
                    Diagnostics.log("ack-timeout: пакет $packetID → node:$nodeNum — нет подтверждения, failed [MeshC]")
                }
            }
        }
    }

    /** Отменить таймаут ACK пакета (пришёл ACK/NAK / сообщение удалено). */
    private fun cancelAckTimeout(packetID: UInt) {
        ackTimeouts[packetID]?.invoke()
        ackTimeouts.remove(packetID)
    }

    /** Запланировать таймаут ACK для ЛИЧНОЙ реакции (0.15.0, follow-up S6 из
        0.10.1 п.1.7): если ACK/NAK не пришёл за ACK_TIMEOUT_MS — Failed
        («нет подтверждения доставки»). Тот же шаблон, что у scheduleAckTimeout:
        самоочистка через реестр reactionPackets (ACK/обрыв уже сняли запись —
        молча выходим); общий реестр ackTimeouts — обрыв гасит весь реестр
        (failPendingOnDisconnect). Broadcast-реакции таймаут не получают
        (ACK не ждут по политике — паритет с macOS scheduleReactionAckTimeout). */
    private fun scheduleReactionAckTimeout(packetID: UInt, convKey: String, targetPacketID: UInt) {
        ackTimeouts[packetID]?.invoke()
        ackTimeouts[packetID] = scheduler.schedule(ACK_TIMEOUT_MS) {
            synchronized(this) {
                ackTimeouts.remove(packetID)
                if (reactionPackets[packetID] != null) {
                    reactionPackets.remove(packetID)
                    updateReactionStatus(convKey, targetPacketID, packetID, MessageStatus.Failed)
                    Diagnostics.log("reaction-timeout: реакция $packetID ($convKey) — нет подтверждения, failed [MeshC]")
                }
            }
        }
    }

    private fun updateMessageStatus(packetID: UInt, nodeNum: UInt,
                                    status: MessageStatus, note: String? = null) {
        val messages = conversations[nodeNum] ?: return
        val idx = messages.indexOfLast { it.packetID == packetID && !it.isIncoming }
        if (idx >= 0) {
            messages[idx].status = status
            persist()
        }
        if (note != null && status == MessageStatus.Failed) {
            Diagnostics.log("message $packetID failed: $note")
        }
    }

    private fun persist() {
        store?.let { s ->
            synchronized(this) {
                val archive = ChatStore.Archive()
                archive.direct.putAll(conversations)
                archive.channels.putAll(channelMessages)
                archive.reactions.putAll(reactions)
                archive.unread.putAll(unreadCounts)
                archive.favorites.addAll(favoriteNodes)
                archive.ignored.addAll(ignoredNodes)
                archive.muted.addAll(mutedNodes)
                archive.channelMuted.addAll(mutedChannels)
                archive.alertsEnabled = alertsEnabled
                archive.alertsFavoritesOnly = alertsFavoritesOnly
                archive.batteryAlertThreshold = batteryAlertThreshold
                archive.notHeardAlertHours = notHeardAlertHours
                archive.notifyAboutNewNodes = notifyAboutNewNodes
                archive.notHeardAlertEnabled = notHeardAlertEnabled
                archive.knownNodes.addAll(knownNodes)
                archive.notes.putAll(nodeNotes)
                archive.manualPosition = manualPosition
                archive.phoneGpsEnabled = phoneGpsEnabled
                archive.showChannelPositions = showChannelPositions
                // Снимок нод (имена/позиции/lastHeard) — порт macOS persist nodes
                archive.nodes = nodes.toMap()
                // Конфигурация каналов — только при готовом конфиге (во время
                // дампа/после обрыва таблицу channels не трогаем: сохранённые
                // записи переживают переподключение — порт macOS persist)
                archive.channelInfos = if (configReady) channels.toMap() else null
                // Горячий путь записи: дебаунс (600 мс, паритет с macOS 0.6 с)
                // + ОДИН поток chatstore-write — всплеск сообщений/ACK/реакций
                // пакетуется в одну запись, main-поток разгружен (ROADMAP
                // техдолг, ревью 0.11.0 finding 4). Явный save() — синхронный.
                s.scheduleSave(archive)
            }
        }
    }

    // MARK: Заметки и расстояния нод (порт macOS setNodeNote/distanceText)

    /** Локальная заметка ноды (null — нет заметки) */
    fun nodeNote(nodeNum: UInt): String? = synchronized(this) { nodeNotes[nodeNum] }

    /** Все заметки (снимок для списка нод) */
    fun notesSnapshot(): Map<UInt, String> = synchronized(this) { nodeNotes.toMap() }

    /** Установить локальную заметку ноды (пустой текст удаляет заметку);
        персистится в ChatStore */
    fun setNodeNote(note: String, nodeNum: UInt) {
        val trimmed = note.trim()
        synchronized(this) {
            if (trimmed.isEmpty()) nodeNotes.remove(nodeNum) else nodeNotes[nodeNum] = trimmed
        }
        persist()
        notifyChanged()
        Diagnostics.log("node note !%08x: «$trimmed»".format(nodeNum.toLong()))
    }

    /** Наша эффективная позиция: GPS телефона (если включён и есть фикс)
        имеет приоритет над ручной позицией и позицией рации — та же
        семантика, что у карты: Pair(широта, долгота) */
    fun effectivePosition(): Pair<Double, Double>? = synchronized(this) {
        if (phoneGpsEnabled) {
            phoneGpsFix?.let { return@synchronized Pair(it.latitude, it.longitude) }
        }
        manualPosition?.let { Pair(it.latitude, it.longitude) }
            ?: nodes[myNodeNum]?.let { my ->
                if (my.latitude != null && my.longitude != null) {
                    Pair(my.latitude!!, my.longitude!!)
                } else {
                    null
                }
            }
    }

    /** Расстояние до ноды (км, haversine). null — нет координат (ноды или нас) */
    fun distanceKm(nodeNum: UInt): Double? {
        val from = effectivePosition() ?: return null
        val node = synchronized(this) { nodes[nodeNum] } ?: return null
        if (!node.hasValidPosition) return null // «null island» — координат нет
        val lat = node.latitude!!
        val lon = node.longitude!!
        return GeoMath.distanceKm(lat1 = from.first, lon1 = from.second, lat2 = lat, lon2 = lon)
    }

    /** Расстояние и пеленг до ноды («12.4 км, ЮВ»). null — нет координат */
    fun distanceText(nodeNum: UInt): String? {
        val from = effectivePosition() ?: return null
        val node = synchronized(this) { nodes[nodeNum] } ?: return null
        if (!node.hasValidPosition) return null
        val lat = node.latitude!!
        val lon = node.longitude!!
        val km = GeoMath.distanceKm(lat1 = from.first, lon1 = from.second, lat2 = lat, lon2 = lon)
        val bearing = GeoMath.bearingDeg(lat1 = from.first, lon1 = from.second, lat2 = lat, lon2 = lon)
        return "${GeoMath.distanceText(km)}, ${GeoMath.compassRussian(bearing)}"
    }

    /** Короткий текст расстояния для списка нод («12.4 km»). null — нет координат */
    fun distanceShortText(nodeNum: UInt): String? =
        distanceKm(nodeNum)?.let { GeoMath.distanceText(it) }

    private fun randomPacketID(): UInt {
        var id = Random.nextBits(32).toUInt()
        while (id == 0u) id = Random.nextBits(32).toUInt()
        return id
    }

    // MARK: Подписи (порты int-based label-функций Swift-сессии)

    private fun pairingModeLabel(raw: Int): String = when (raw) {
        0 -> "Random PIN (показывается на экране рации)"
        1 -> "Fixed PIN"
        2 -> "No PIN — открытый API (Just Works)"
        else -> "Неизвестный режим ($raw)"
    }

    private fun firmwareEditionLabel(raw: Int): String = when (raw) {
        0 -> "Vanilla (официальная)"
        1 -> "Smart Citizen"
        16 -> "Open Sauce"
        17 -> "DefCon"
        18 -> "Burning Man"
        19 -> "Hamvention"
        else -> "Выпуск $raw"
    }

    private fun roleLabel(raw: Int): String = when (raw) {
        0 -> "Client"
        1 -> "Client (mute)"
        2 -> "Router"
        3 -> "Router (client)"
        4 -> "Repeater"
        5 -> "Tracker"
        6 -> "Sensor"
        7 -> "TAK"
        8 -> "Client (hidden)"
        9 -> "Lost & Found"
        10 -> "TAK Tracker"
        11 -> "Router (late)"
        else -> "Неизвестная ($raw)"
    }

    /** Тексты ошибок маршрутизации (порт routingErrorText) */
    /** Тексты Routing.Error (mesh.proto) — паритет с routingErrorText
        (Models.swift, macOS). internal — виден JVM-тестам. Прежняя таблица
        была смещена на единицу (1→TOO_LARGE вместо NO_ROUTE и т.д.) —
        исправлено по актуальному enum. */
    internal fun routingErrorText(code: Int): String = when (code) {
        1 -> "нет маршрута"
        2 -> "получен NAK"
        3 -> "таймаут"
        4 -> "нет интерфейса"
        5 -> "исчерпан лимит ретрансляций"
        6 -> "канал отключён"
        7 -> "пакет слишком большой"
        8 -> "нет ответа"
        9 -> "лимит duty cycle"
        32 -> "запрос отклонён прошивкой"
        33 -> "нет авторизации"
        34 -> "ошибка PKC-ключа"
        35 -> "неизвестный публичный ключ"
        36 -> "неверный admin-ключ сессии"
        38 -> "частая отправка — рация ограничивает"
        else -> "Ошибка $code"
    }

    companion object {
        /** Запас drain-таймера rate-limit (S9): фиксация отправки — до записи
            в рацию (~0.45 с), окно прошивки начинается в момент обработки
            пакета; drain на точной границе окна может получить NAK-38 от
            прошивки. Живой тест 2026-12-23 (порт rateLimitDrainMargin macOS). */
        const val RATE_LIMIT_DRAIN_MARGIN_MS = 500L

        /** Таймаут ACK (долг S6): если ACK/NAK не пришёл за это время — помечаем
            сообщение Failed («нет подтверждения доставки») вместо вечного Sending
            (подтверждение может потеряться на сети; прошивка молчит для
            oversized-пакетов — живой тест 2026-12-23). Отменяется при ACK/NAK
            и удалении сообщения. Порт ackTimeoutSeconds (macOS). */
        const val ACK_TIMEOUT_MS = 60_000L

        /** Лимит длины текста сообщения в UTF-8 байтах (порт maxTextBytes macOS).
            Пакет LoRa: предел текста ~215 байт (255 − 16 заголовок − накладные
            MeshPacket/Data); консервативный порог 200 — блокируем до отправки
            (oversized-пакеты прошивка игнорирует молча — живая находка 2026-12-23). */
        const val MAX_TEXT_BYTES = 200

        /** Таймаут traceroute масштабируется размером сети (порт
            tracerouteTimeoutSeconds macOS): база 30 с (малая сеть) +
            0.25 с на ноду, максимум 90 с — 145 нод → 66 с, 250+ нод →
            90 с вместо прежних 30 с (в большой сети многоhop-маршрут
            ищется дольше: ретраи, длинный путь). */
        fun tracerouteTimeoutMs(nodeCount: Int): Long =
            (30_000L + nodeCount.toLong() * 250L).coerceIn(30_000L, 90_000L)

        /** Максимум попыток построения маршрута (первая + повторы) */
        const val TRACEROUTE_MAX_ATTEMPTS = 2

        /** Таймаут ответа уровня приёма масштабируется размером сети (порт
            rxLevelTimeoutSeconds macOS; та же формула, что у
            tracerouteTimeoutMs): в большой сети multi-hop обмен с ретраями
            и duty-cycle-задержками идёт дольше (162 ноды → ~70 с). Прямой
            (1-hop) цели отвечают за секунды — запас здесь страховка. */
        fun rxLevelTimeoutMs(nodeCount: Int): Long =
            (30_000L + nodeCount.toLong() * 250L).coerceIn(30_000L, 90_000L)

        /** Максимум попыток запроса уровня приёма (первая + один повтор):
            после первого implicit ACK наша рация прекращает ретрансляции
            (прошивка: «ретрансляция услышана = пакет пошёл в mesh»),
            поэтому волна, погибшая на промежуточном хопе, автоматически не
            повторяется — вторая попытка даёт второй flood-волне шанс дойти
            до multi-hop цели (та же семантика, что у traceroute) */
        const val RX_LEVEL_MAX_ATTEMPTS = 2
    }
}
