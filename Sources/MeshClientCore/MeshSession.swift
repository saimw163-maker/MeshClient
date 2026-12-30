import AppKit
import Combine
import Foundation
import MeshC

/// Протокольная сессия Meshtastic поверх BLE-транспорта.
///
/// Жизненный цикл подключения:
///  1. GATT готов → шлём ToRadio{wantConfigID: N}
///  2. Рация отдаёт поток FromRadio: myInfo, nodeInfo*, channel*, configCompleteID=N
///  3. Дальше — живём: входящие пакеты приходят как FromRadio.packet
///
/// Шифрование каналов выполняет прошивка: мы шлём decoded.payload открытым
/// текстом, а рация сама шифрует под PSK канала и расшифровывает входящие.
@MainActor
public final class MeshSession: ObservableObject {

    // MARK: Published state

    @Published public var state: BLEState = .off
    @Published public var devices: [DiscoveredDevice] = []
    @Published public var isScanning = false

    @Published public var myNodeNum: UInt32 = 0
    @Published public var nodes: [UInt32: MeshNode] = [:]
    @Published public var channels: [Int32: ChannelInfo] = [:]
    @Published public var conversations: [UInt32: [ChatMessage]] = [:]
    @Published public var configReady = false
    /// Идёт принудительный перезапрос базы узлов с рации (кнопка «Обновить»)
    @Published public var refreshingNodes = false
    /// Идёт загрузка/обновление базы узлов с рации: первичная синхронизация
    /// после подключения (до config_complete) или ручной перезапрос
    /// (refreshNodes). UI показывает «Идет обновление» с крутящимся
    /// индикатором в строке сводки списка нод (ContentView).
    public var nodesSyncInProgress: Bool {
        (state == .connected && !configReady) || refreshingNodes
    }
    @Published public var statusText = "Bluetooth недоступен"

    /// Локализация (0.16.0 §3): тик смены языка — надёжный путь propagation
    /// внутри контента WindowGroup: инкремент даёт objectWillChange →
    /// перерисовку вью, читающих session через @EnvironmentObject (так же
    /// работают обновления списка нод). @AppStorage в контенте WindowGroup
    /// НЕ срабатывает (находка 29.12). Сам язык хранится в UserDefaults
    /// (L10n); тик — только триггер перерисовки
    @Published public private(set) var languageTick: Int = 0

    /// Установить язык UI (Настройки → Язык): запись в UserDefaults +
    /// триггер перерисовки
    public func setLanguage(_ preference: L10n.Preference) {
        L10n.preference = preference
        languageTick += 1
    }
    /// Текущий выбранный чат: личный (узел) или групповой (канал)
    @Published public var selection: ChatSelection? {
        didSet {
            // Сброс бейджа при открытии разговора (ROADMAP 1.5): счётчик
            // непрочитанных обнуляется, когда разговор открыт в правой панели
            // — иначе бейдж висел, даже когда пользователь уже видит сообщения.
            // Входящие при открытом разговоре не считаются (guard
            // isConversationOpen в обработчиках), так что бейдж остаётся 0.
            guard let sel = selection, sel != oldValue else { return }
            let key: String
            switch sel {
            case .node(let num): key = "node:\(num)"
            case .channel(let index): key = "chan:\(index)"
            case .device, .map: return
            }
            if unreadCounts[key] != nil {
                unreadCounts[key] = nil
                persist()
            }
        }
    }
    /// Сообщения групповых чатов по каналам (индекс канала → сообщения)
    @Published public var channelMessages: [Int32: [ChatMessage]] = [:]
    /// Счётчики непрочитанных: "node:N" / "chan:N" → число входящих,
    /// полученных пока чат был закрыт. Сбрасывается при открытии чата.
    @Published public var unreadCounts: [String: Int] = [:]
    /// Курсоры пагинации истории (0.16.0 §1): conv_key → rowid самой старой
    /// загруженной строки (окно load() + страницы loadOlderMessages); не
    /// персистятся — восстанавливаются из LoadedArchive.messageCursors
    private var messageCursors: [String: Int64] = [:]
    /// Пользовательские настройки нод (персистятся + зеркалируются на рацию
    /// admin-операциями favorite/ignored/muted)
    @Published public private(set) var favoriteNodes: Set<UInt32> = []
    /// Локальные заметки нод (номер → текст): метки «чья это нода» в сети
    /// на сотни нод. Персистятся в ChatStore (как избранное/игнор)
    @Published public private(set) var nodeNotes: [UInt32: String] = [:]
    @Published public private(set) var ignoredNodes: Set<UInt32> = []
    @Published public private(set) var mutedNodes: Set<UInt32> = []
    /// Заглушённые каналы (локальная настройка + персист в ChatStore):
    /// без уведомлений, сообщения остаются в истории и непрочитанных.
    /// У каналов нет admin-mute на рации — в отличие от mutedNodes
    @Published public private(set) var mutedChannels: Set<Int32> = []
    /// Настройки алертов нод (Настройки → Алерты): батарея ниже порога /
    /// нода не слышна N часов. Персистятся в ChatStore
    @Published public private(set) var alertsEnabled = true
    @Published public private(set) var alertsFavoritesOnly = true
    @Published public private(set) var batteryAlertThreshold = 20
    @Published public private(set) var notHeardAlertHours = 24
    /// Уведомлять о новых нодах в сети («появилась»): первый NodeInfo после
    /// завершения загрузки базы. knownNodes персистится между сессиями —
    /// дамп базы при переподключении молчит, шторма уведомлений нет
    @Published public private(set) var notifyAboutNewNodes = true
    /// Уведомлять о пропавших нодах («не слышна N часов»): отдельный
    /// переключатель алерта «не слышна» (батарея — под общим вкл/выкл)
    @Published public private(set) var notHeardAlertEnabled = true
    /// Ноды с активным алертом (батарея / не слышна): дедупликация —
    /// повторный алерт только после «перезарядки» условия (восстановления)
    private var alertedBattery: Set<UInt32> = []
    private var alertedNotHeard: Set<UInt32> = []
    /// Номера нод, замеченные за все сессии (дедупликация «появилась»)
    private var knownNodes: Set<UInt32> = []
    /// За дамп базы добавлены незнакомые ноды — персистить knownNodes
    /// на config_complete (одна запись на дамп, без шторма на первую загрузку)
    private var knownNodesDirty = false
    /// Периодическая проверка алертов (раз в минуту, пока подключение)
    private var alertTimerTask: Task<Void, Never>?
    /// Tapback-реакции: ключ "<convKey>|<targetPacketID>" → список реакций
    @Published public var reactions: [String: [Reaction]] = [:]
    @Published public var lastError: String?
    /// Имя последнего (или текущего) устройства для авто-reconnect
    @Published public private(set) var connectedDeviceName: String?
    /// Режим спаривания Bluetooth рации (из config.bluetooth.mode)
    @Published public var pairingModeText: String?
    /// true, если режим NO_PIN — открытый BLE API (предупреждение в UI)
    @Published public var pairingIsOpen = false
    /// Версия прошивки (из DeviceMetadata)
    @Published public var firmwareVersion: String?
    /// Быстрые заготовки сообщений рации (CannedMessageModule): список,
    /// распарсенный из строки через '|' (админ-поле рации, лимит ~200
    /// символов). Кнопка «быстрый ответ» в чатах; редактирование — настройки
    /// устройства. Кэш сессии: загружается get-запросом по требованию
    @Published public private(set) var cannedMessages: [String] = []
    /// Идёт загрузка/установка быстрых сообщений (UI: индикатор, блокировка)
    @Published public private(set) var cannedMessagesBusy = false
    /// Кэши конфигов модулей рации (AdminMessage{get_module_config_response}):
    /// телеметрия / соседи / store-forward / внешнее уведомление. Загружаются
    /// по требованию (refreshModuleConfig); сбрасываются при подключении
    /// (config-дамп содержит только Config, не ModuleConfig). Редактирование —
    /// copy-modify-send: set отправляет полную секцию (прошивка заменяет её
    /// целиком и перезагружает рацию ~7 c после ACK)
    @Published public private(set) var telemetryConfig: ModuleTelemetryConfig?
    @Published public private(set) var neighborInfoConfig: ModuleNeighborInfoConfig?
    @Published public private(set) var storeForwardConfig: ModuleStoreForwardConfig?
    @Published public private(set) var externalNotificationConfig: ModuleExternalNotificationConfig?
    /// Позиционные настройки (PositionConfig, config.proto): приходят из
    /// config-дампа при подключении и из ответа get_config{position};
    /// сбрасываются при подключении (дампа заполняет заново)
    @Published public private(set) var positionConfig: RadioPositionConfig?
    /// Идёт get/set конфига модуля (UI: индикатор, блокировка)
    @Published public private(set) var moduleConfigBusy = false
    /// Сводная информация о подключённой рации (для панели «Устройство»)
    @Published public var deviceInfo = DeviceInfo()
    /// Узел, на который нужно отцентрировать карту (nil — вписать все узлы)
    @Published public var mapFocusNodeNum: UInt32?
    /// Точка на карте (тап по пузырю геопозиции): карта центрируется на ней
    /// и рисует маркер «Геопозиция»; имеет приоритет над фокусом-нодой
    /// (фокус-нода при этом сбрасывается вызывающей стороной)
    @Published public var mapFocusPoint: MapPoint?
    /// Вручную заданная позиция своей ноды: жёсткий приоритет на карте,
    /// пока не сброшена через removeFixedPosition()
    @Published public var manualPosition: ManualPosition?
    /// Показывать позиционные рассылки каналов как сообщения в чатах
    /// каналов. По умолчанию выключено: broadcast-позиции нод только
    /// обновляют их позицию на карте (как в официальном клиенте Meshtastic) —
    /// авто-рассылки прошивки не заспамляют чаты каналов. Личные позиции
    /// (POSITION_APP в личный чат) показываются всегда. Персистится в ChatStore
    @Published public private(set) var showChannelPositions: Bool = false
    /// Нода, подсвеченная в sidebar: выделение сохраняется при открытии карты
    @Published public var highlightedNodeNum: UInt32?
    /// Текущие секции конфигурации рации (заполняются из MeshC-событий/fallback)
    @Published public var bluetoothInfo: RadioBluetoothInfo?
    @Published public var loraInfo: RadioLoraInfo?
    @Published public var positionFixed: Bool?
    /// Диагностика: модель железа своей ноды уже залогирована (однократно)
    private var ownHwLogged = false
    // Полные proto-секции для copy-modify-send в настройках (не для UI)
    /// Счётчик принятых пакетов во время дампа конфигурации (для прогресса)
    @Published public var configPacketsReceived = 0

    /// Основной канал для отправки (primary, index 0)
    private let sendChannelIndex: UInt32 = 0

    /// Broadcast-адрес Meshtastic: сообщение видят все ноды канала
    public static let broadcastAddr: UInt32 = 0xFFFFFFFF

    // MARK: Internals

    private let ble: MeshtasticTransport
    private let store: ChatStore
    /// Планировщик отложенных задач сессии (B8: шов для тестов таймаутов —
    /// паритет с Android DelayScheduler). Дефолт — Task.sleep на главном
    /// акторе (прежние таймеры 1:1); в тестах — ManualScheduler.
    private let scheduler: SessionScheduler
    private var wantConfigID: UInt32 = 0
    private var nodeInfoCount = 0
    private var configRetryTask: Task<Void, Never>?
    private var configRefreshTask: Task<Void, Never>?
    /// Идущие traceroute-запросы: packetID → номер ноды
    private var pendingTraceroutes: [UInt32: UInt32] = [:]
    /// Идущие запросы уровня приёма («ping»): packetID → номер ноды
    private var pendingRxLevels: [UInt32: UInt32] = [:]
    /// Таймауты запросов уровня приёма: нода → задача
    private var rxLevelTimeoutTasks: [UInt32: Task<Void, Never>] = [:]
    /// Попытки запроса уровня приёма на ноду (авто-повтор при таймауте):
    /// в загруженной mesh-сети запрос/ответ могут потеряться на промежуточном
    /// хопе — вторая волна flooding повышает шанс доставки multi-hop цели
    private var rxLevelAttempts: [UInt32: Int] = [:]
    /// Ноды, чей ping-пакет засвидетельствован в эфире (implicit ACK нашей
    /// рации — пакет ретранслирован): для диагностики сообщения таймаута
    /// («пакет пошёл, но нода не ответила» vs «нода, похоже, офлайн»)
    private var rxLevelPropagationSeen: Set<UInt32> = []
    /// Попытки отправки traceroute на ноду (авто-повтор при таймауте):
    /// в загруженной mesh-сети однократная доставка ненадёжна — implicit
    /// ACK рации останавливает её ретрансляции после первого ретранслированного
    /// узла, а ответ цели ретранслируется лишь ограниченное число раз,
    /// поэтому и запрос, и ответ могут теряться целиком
    private var tracerouteAttempts: [UInt32: Int] = [:]
    /// Максимум попыток построения маршрута (первая + повторы)
    static let tracerouteMaxAttempts = 2
    /// Таймауты traceroute: нода → задача (масштабированный таймаут без
    /// ответа — нода офлайн, см. tracerouteTimeoutSeconds)
    private var tracerouteTimeoutTasks: [UInt32: Task<Void, Never>] = [:]
    /// packetID → номер узла собеседника (для обновления статуса доставки)
    private var pendingAcks: [UInt32: UInt32] = [:]
    /// Дедупликация входящих POSITION_APP: нода → (lat_i, lon_i, время).
    /// Авто-рассылки позиции прошивки и дублирующая доставка (MQTT+LoRa)
    /// не должны заспамить чат: та же нода с теми же координатами в течение
    /// 5 минут в чат повторно не добавляется
    private var lastPositionMessages: [UInt32: (Int32, Int32, Date)] = [:]
    /// packetID → описание админ-запроса (для корреляции ACK/NAK на set_channel и пр.)
    private var adminRequests: [UInt32: String] = [:]
    /// packetID ожидающего ответа get_canned (корреляция ADMIN_APP-ответа)
    private var pendingCannedGet: UInt32?
    /// Таймаут ожидания ответа на get_canned (страховка: рация может не
    /// ответить — старая прошивка без модуля; UI не должен висеть в «загрузке»).
    /// B8: canceller через SessionScheduler (шов для тестов)
    private var cannedGetTimeoutCancel: (@MainActor () -> Void)?
    /// packetID установки быстрых сообщений (ожидание ACK/NAK в adminRequests)
    private var pendingCannedSet: UInt32?
    /// Таймаут ожидания ACK/NAK установки быстрых сообщений (P3-хвост
    /// ревью 06: при потере ACK busy повисал бы навсегда — 10 с, симметрично
    /// таймауту get; рация могла применить set, поэтому статус — «нет
    /// подтверждения», а не «рация не ответила»). B8: canceller через
    /// SessionScheduler (шов для тестов)
    private var cannedSetTimeoutCancel: (@MainActor () -> Void)?
    /// packetID ожидающего ответа get_module_config/get_config (корреляция
    /// ADMIN_APP-ответа по kind секции; один get одновременно)
    private var pendingModuleGet: (packetID: UInt32, kind: ModuleConfigKind)?
    /// Таймер ожидания ответа на get конфига модуля (страховка: рация может
    /// не ответить — UI не должен висеть в «загрузке»)
    /// B8: canceller через SessionScheduler (шов для тестов)
    private var moduleGetTimeoutCancel: (@MainActor () -> Void)?
    /// packetID ожидания ACK/NAK установки конфига модуля (в adminRequests)
    private var pendingModuleSet: (packetID: UInt32, kind: ModuleConfigKind)?
    /// Таймаут ожидания ACK/NAK установки конфига модуля (P3-хвост ревью 06:
    /// страховка от потерянного ACK — обычно после ACK рация перезагружается
    /// и обрыв чистит pending; 10 с, симметрично таймауту get)
    private var moduleSetTimeoutCancel: (@MainActor () -> Void)?
    /// Отложенный best-effort перезапрос модуля после ACK: прошивка может
    /// клампит значения (neighbor_info < 4 ч → 6 ч); ответ обычно приходит
    /// до перезагрузки (~7 c). При обрыве — отменяется
    /// B8: canceller через SessionScheduler (шов для тестов)
    private var moduleSetRefreshCancel: (@MainActor () -> Void)?
    /// packetID реакции → (ключ разговора, id целевого сообщения) — доставка
    private var reactionPackets: [UInt32: (convKey: String, targetID: UInt32)] = [:]
    // MARK: Rate-limit исходящих (S9)
    //
    // Прошивка троттлит исходящие ToRadio-пакеты с телефона per portnum
    // (TEXT 2 с / POSITION 10 с / TRACEROUTE 30 с; превышение — NAK
    // RATE_LIMIT_EXCEEDED=38). Текст/реакции/позиция: очередь с отложенной
    // отправкой (сообщение не теряется, статус честный); traceroute и
    // rx-level ping: отказ со статусом (интерактивная семантика — измерение
    // и маршрут актуальны в момент запроса). rateGate переживает
    // переподключения: состояние лимитера прошивки (PhoneAPI) тоже не
    // сбрасывается reconnect'ом.
    private var rateGate = SendRateGate()
    /// Очередь отложенных отправок per portnum (drain ждёт окна прошивки)
    private var deferredSends: [UInt32: [(data: Data, onFailure: ((String) -> Void)?)]] = [:]
    /// Очередь отправки в офлайне (0.13.0 §2): сообщение уже в чате
    /// (sending/delivered), закодированный ToRadio ждёт соединения. При
    /// подключении проходит обычным путём (rate gate S9). НЕ регистрируется
    /// в pendingAcks — failPendingOnDisconnect не валит очередь (в этом смысл
    /// фичи). v1: только в памяти, переживает рестарт приложения нет.
    private struct OfflineSend {
        let packetID: UInt32
        let nodeNum: UInt32          // для pendingAcks при flush (личный текст)
        let channelIndex: Int32      // канал для текста канала (-1 — личный) —
                                     // 0.15.0 §3: персист очереди (conv_id)
        let needsAck: Bool           // личный текст — да; broadcast канала — нет
        let portnum: UInt32
        let data: Data
        let queueNote: String
        let onFailure: ((String) -> Void)?
    }
    private var offlineSends: [OfflineSend] = []
    /// Число сообщений в офлайн-очереди (UI + снапшот паритета)
    @Published public private(set) var offlineQueueCount: Int = 0
    /// Drain-задача на portnum (одна на portnum; гаснет при пустой очереди)
    private var rateLimitDrainTasks: [UInt32: Task<Void, Never>] = [:]
    /// Запас drain-таймера: фиксация отправки происходит ДО записи ToRadio в
    /// рацию (наблюдённая задержка ~0.45 с), а окно прошивки начинается в
    /// момент обработки пакета — drain точно на границе окна может попасть
    /// внутрь окна прошивки (NAK RATE_LIMIT_EXCEEDED). Запас гарантирует,
    /// что окно прошивки уже прошло (живой тест 2026-12-23: очередь S9).
    private static let rateLimitDrainMargin: TimeInterval = 0.5
    /// Таймаут ACK (долг S6): если ACK/NAK не пришёл за это время — помечаем
    /// сообщение failed («нет подтверждения доставки») вместо вечного «⏳» —
    /// подтверждение может потеряться на сети, а прошивка молчит для
    /// oversized-пакетов (живой тест 2026-12-23: доставленное сообщение с ⏳;
    /// oversized — silence). Отменяется при ACK/NAK, сбое записи, удалении
    /// сообщения и обрыве соединения.
    private static let ackTimeoutSeconds: TimeInterval = 60
    private var ackTimeoutTasks: [UInt32: (@MainActor () -> Void)] = [:]
    /// Лимит длины текста сообщения (UTF-8 байты). Пакет LoRa: предел текста
    /// ~215 байт (255 − 16 заголовок − накладные MeshPacket/Data); консервативный
    /// порог 200 — блокируем до отправки (oversized-пакеты прошивка игнорирует
    /// молча — живая находка 2026-12-23). Порт MAX_TEXT_BYTES (Android).
    private static let maxTextBytes = 200
    /// Эффективный hop_limit для исходящих MeshPacket: настроенный в рации
    /// LoRa hop_limit; если конфиг ещё не получен — fallback 7 (hop_limit=0 в
    /// mesh.proto означает «только прямым соседям», multi-hop не дойдёт).
    /// Раньше был зашит 3 — уже, чем настраивает рация (ROADMAP 1.5; тот же
    /// паттерн, что у traceroute).
    private var effectiveHopLimit: UInt32 {
        let cfg = loraInfo?.hopLimit ?? 0
        return cfg > 0 ? cfg : 7
    }
    /// packetID операции над нодой → (kind, узел): rollback/commit по ACK/NAK
    private var nodeOps: [UInt32: (kind: NodeOpKind, nodeNum: UInt32)] = [:]
    private var reconnectTask: Task<Void, Never>?
    /// Watchdog дампа конфигурации: «время с последнего пакета» вместо
    /// фиксированного таймаута (см. beginDumpWatchdog)
    private var dumpActive = false
    private var dumpStartedAt: Date?
    private var lastDumpPacketAt: Date?
    private var dumpRetries = 0
    /// Попытки авто-reconnect (бэкoff 3→60 с; сброс при успешном подключении)
    private var reconnectAttempts = 0
    /// Счётчик пакетов FromRadio, отброшенных из-за ошибки разбора MeshC
    private var fromRadioDecodeFailures = 0
    private var lastConnectedDevice: DiscoveredDevice?
    private var cancellables = Set<AnyCancellable>()

    /// Боевой конструктор (приложение): реальный BLE-транспорт + обычный стор.
    public convenience init() {
        self.init(store: ChatStore(), ble: MeshtasticBLE())
    }

    /// store/ble инъектируются (ble обязателен — дефолт с internal
    /// MeshtasticBLE в публичной сигнатуре не выносится): шов для
    /// юнит-тестов пайплайна сессии (B2: FakeTransport + изолированный
    /// ChatStore в Tests/MeshCTests), паритет с Android pipeline-тестами.
    public init(store: ChatStore = ChatStore(),
                ble: MeshtasticTransport,
                scheduler: SessionScheduler = SystemSessionScheduler()) {
        self.store = store
        self.ble = ble
        self.scheduler = scheduler
        let archive = store.load()
        conversations = archive.direct
        channelMessages = archive.channels
        reactions = archive.reactions
        unreadCounts = archive.unread
        messageCursors = archive.messageCursors
        favoriteNodes = archive.nodePrefs.favorites
        nodeNotes = archive.nodePrefs.notes
        ignoredNodes = archive.nodePrefs.ignored
        mutedNodes = archive.nodePrefs.muted
        mutedChannels = archive.mutedChannels
        alertsEnabled = archive.alertsEnabled
        alertsFavoritesOnly = archive.alertsFavoritesOnly
        batteryAlertThreshold = archive.batteryAlertThreshold
        notHeardAlertHours = archive.notHeardAlertHours
        notifyAboutNewNodes = archive.notifyAboutNewNodes
        notHeardAlertEnabled = archive.notHeardAlertEnabled
        knownNodes = archive.knownNodes
        // Ручная позиция переживает перезапуск приложения: координаты из
        // настроек остаются в силе (жёсткая фиксация и позиции для списка/
        // карты/расстояний — без ожидания broadcast-пакетов рации);
        // к своей ноде применяется при получении my_info (см. applyEvent)
        manualPosition = archive.manualPosition
        showChannelPositions = archive.showChannelPositions
        // Ноды с известными позициями из БД (таблица nodes) — доступны ещё
        // до подключения к рации; дамп node_info при подключении обновляет их
        nodes = archive.nodes
        // Конфигурация каналов из БД (0.13.1): имена/роли без PSK — список
        // каналов доступен до подключения; при подключении очищается (новый
        // дамп — паритет с nodes: состояние другой рации не наследуем)
        channels = Dictionary(uniqueKeysWithValues: archive.channelInfos.map { ($0.index, $0) })

        // Офлайн-очередь отправки (0.15.0 §3): переживает рестарт приложения —
        // восстанавливаем из стора; при подключении flush обычным путём
        // (rate gate S9; личный текст — pendingAcks + ACK-таймаут). Статусы
        // сообщений («sending»/«delivered») уже в архиве — очередь хранит
        // только закодированные пакеты и цель восстановления
        let restoredSends = archive.offlineSends
        if !restoredSends.isEmpty {
            offlineSends = restoredSends.map { rec in
                let nodeNum: UInt32 = rec.convKind == "node" ? (UInt32(exactly: rec.convID) ?? 0) : 0
                let channelIdx: Int32 = rec.convKind == "chan" ? (Int32(exactly: rec.convID) ?? 0) : -1
                return OfflineSend(
                    packetID: rec.packetID,
                    nodeNum: nodeNum,
                    channelIndex: channelIdx,
                    needsAck: rec.needsAck,
                    portnum: rec.portnum,
                    data: rec.data,
                    queueNote: rec.queueNote,
                    onFailure: restoredSendFailure(packetID: rec.packetID, nodeNum: nodeNum,
                                                  channelIndex: channelIdx, needsAck: rec.needsAck))
            }
            offlineQueueCount = offlineSends.count
            statusText = "В очереди: \(offlineSends.count) сообщ. (после перезапуска) — отправлю при подключении"
            Diagnostics.log("offline: очередь восстановлена — \(offlineSends.count) [MeshC]")
        }

        // Выделение в sidebar отдельно от правой панели:
        // .node → подсветить ноду; .map → сохранить подсветку ноды;
        // .channel/.device → снять подсветку
        $selection
            .removeDuplicates()
            .sink { [weak self] newValue in
                guard let self else { return }
                switch newValue {
                case .node(let num):
                    self.highlightedNodeNum = num
                    // Открыли личный чат — его непрочитанные обнулены
                    self.unreadCounts["node:\(num)"] = nil
                    // Персистим: иначе при рестарте счётчики вернутся из файла
                    self.persist()
                case .channel(let index):
                    // Открыли групповой чат канала
                    self.unreadCounts["chan:\(index)"] = nil
                    self.persist()
                case .map:
                    break // карта открыта — выделение ноды сохраняем
                default:
                    self.highlightedNodeNum = nil
                }
            }
            .store(in: &cancellables)

        // Тап по уведомлению → открыть соответствующий чат
        Notifier.shared.onOpenConversation = { [weak self] selection in
            Task { @MainActor in self?.selection = selection }
        }

        // Быстрый ответ из уведомления (инлайн-поле «Ответить»): отправить
        // текст в чат уведомления и сбросить непрочитанные — пользователь
        // ответил, значит сообщение прочитано (порт Android RemoteInput)
        Notifier.shared.onQuickReply = { [weak self] selection, text in
            Task { @MainActor in self?.quickReply(selection: selection, text: text) }
        }

        ble.onStateChanged = { [weak self] newState in
            Task { @MainActor in self?.handleStateChange(newState) }
        }
        ble.onDiscovered = { [weak self] list in
            Task { @MainActor in
                guard let self else { return }
                self.devices = list
                self.isScanning = self.state == .scanning
            }
        }
        ble.onConnectionChanged = { [weak self] connected in
            Task { @MainActor in self?.handleConnectionChanged(connected) }
        }
        ble.onFromRadioData = { [weak self] data in
            Task { @MainActor in self?.handleFromRadioBytes(data) }
        }
        ble.onError = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.lastError = message
                self.statusText = message
            }
        }
    }

    // MARK: Public API

    public func start() {
        ble.start()
        statusText = "Включаю Bluetooth…"
    }

    public func scan() {
        reconnectTask?.cancel()
        reconnectAttempts = 0
        ble.startScanning()
        isScanning = true
        statusText = "Сканирую устройства…"
    }

    public func stopScanning() {
        ble.stopScanning()
        isScanning = false
    }

    public func connect(_ device: DiscoveredDevice) {
        lastConnectedDevice = device
        connectedDeviceName = device.name
        reconnectTask?.cancel()
        reconnectAttempts = 0
        statusText = "Подключаюсь к \(device.name)…"
        ble.connect(device)
    }

    public func disconnect() {
        lastConnectedDevice = nil
        connectedDeviceName = nil
        reconnectTask?.cancel()
        ble.disconnect()
        configReady = false
        statusText = "Отключено"
        deviceInfo.connectedAt = nil
    }

    /// Отправить личное сообщение; `replyToID` — id пакета сообщения,
    /// на который это ответ (Data.reply_id)
    // MARK: Rate-limit исходящих (S9)

    /// Отправить ToRadio-байты с учётом rate-limit прошивки. Окно открыто —
    /// запись в рацию сразу + фиксация времени; иначе — очередь (drain-задача
    /// ждёт окна и отправляет по порядку, каждый следующий — после открытия
    /// окна предыдущего). Возвращает true, если отправлено сразу.
    private func sendWithRateLimit(_ data: Data, portnum: UInt32, queueNote: String,
                                   onFailure: ((String) -> Void)? = nil) -> Bool {
        let remaining = rateGate.remaining(portnum)
        guard remaining > 0 else {
            rateGate.record(portnum)
            ble.send(data, onFailure: onFailure)
            return true
        }
        deferredSends[portnum, default: []].append((data, onFailure))
        let secs = Int(ceil(remaining + Self.rateLimitDrainMargin))
        statusText = "\(queueNote) (через ~\(secs) с)"
        Diagnostics.log("rate-limit: portnum \(portnum) — отправка отложена на \(String(format: "%.1f", remaining)) с (в очереди \(deferredSends[portnum]?.count ?? 0)) [MeshC]")
        startRateLimitDrain(portnum)
        return false
    }

    /// Drain-задача очереди portnum: ждёт открытия окна, отправляет голову
    /// очереди, повторяет для остальных (окно открывается на каждый пакет).
    /// Одна задача на portnum; гаснет при пустой очереди или обрыве.
    private func startRateLimitDrain(_ portnum: UInt32) {
        guard rateLimitDrainTasks[portnum] == nil else { return }
        rateLimitDrainTasks[portnum] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = await MainActor.run { self.rateGate.remaining(portnum) }
                if remaining > 0 {
                    // Ждём остаток окна прошивки + запас (см. rateLimitDrainMargin)
                    try? await Task.sleep(nanoseconds:
                        UInt64((remaining + Self.rateLimitDrainMargin) * 1_000_000_000))
                    continue
                }
                let sent = await MainActor.run { self.drainOneRateLimited(portnum) }
                if sent { continue } // отправлен — ждём следующего окна и продолжаем
                // Очередь пуста или обрыв — выходим. Перед выходом чистим ссылку
                // и перепроверяем очередь атомарно (одним MainActor.run): если
                // предмет появился между drainOne и выходом, sendWithRateLimit
                // видел нашу ссылку и не запустил новую задачу — запустим сами
                await MainActor.run {
                    self.rateLimitDrainTasks[portnum] = nil
                    if let queue = self.deferredSends[portnum], !queue.isEmpty {
                        self.startRateLimitDrain(portnum)
                    }
                }
                return
            }
        }
    }

    /// Отправить голову очереди portnum (один пакет за вызов). false — очередь
    /// пуста или обрыв соединения (задача гаснет); true — отправлен (цикл
    /// повторит и сам выждет следующее окно).
    private func drainOneRateLimited(_ portnum: UInt32) -> Bool {
        guard state == .connected else { return false }
        guard var queue = deferredSends[portnum], !queue.isEmpty else { return false }
        guard rateGate.remaining(portnum) <= 0 else { return true } // гонка: окно не открыто — повтор
        let item = queue.removeFirst()
        deferredSends[portnum] = queue
        rateGate.record(portnum)
        ble.send(item.data, onFailure: item.onFailure)
        Diagnostics.log("rate-limit: portnum \(portnum) — отложенная отправка выполнена (осталось в очереди \(queue.count)) [MeshC]")
        return true
    }

    public func sendText(to nodeNum: UInt32, text: String, replyToID: UInt32? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Diagnostics.log("sendText(to=\(nodeNum)) dropped: пустой текст")
            return
        }
        // Лимит длины (находка живого теста 2026-12-23: oversized-пакеты
        // прошивка не подтверждает — сообщение висло бы «⏳»). Консервативный
        // порог — блокируем до отправки с явной ошибкой.
        let textByteCount = trimmed.utf8.count
        guard textByteCount <= Self.maxTextBytes else {
            lastError = "Сообщение слишком длинное: \(textByteCount) байт (лимит \(Self.maxTextBytes)) — сократите текст"
            Diagnostics.log("sendText(to=\(nodeNum)) rejected: \(textByteCount) bytes > \(Self.maxTextBytes) [MeshC]")
            return
        }
        let channel = sendChannelFor(nodeNum: nodeNum)
        let packetID = UInt32.random(in: 1...UInt32.max)
        // Сообщение себе (личный чат своей ноды — карточка «своей» ноды из
        // списка): рация не подтверждает такой пакет эхом (входящий дубль
        // from==myNodeNum отбрасывается), поэтому want_ack=false и статус
        // сразу «доставлено» — как у broadcast, иначе «⏳» висел бы навсегда
        let isSelf = myNodeNum != 0 && nodeNum == myNodeNum
        Diagnostics.log("sendText(to=\(nodeNum), канал \(channel), \(trimmed.count) chars, reply=\(replyToID.map(String.init) ?? "nil")) [MeshC]")

        // Кодирование через MeshC (C-ядро + asm varint)
        let textBytes = Array(trimmed.utf8)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = textBytes.withUnsafeBufferPointer { bytes -> Int in
            var msg = MeshcTextMessage()
            msg.packet_id = packetID
            msg.to = nodeNum
            msg.channel = channel
            msg.text = bytes.baseAddress
            msg.text_len = bytes.count
            msg.want_ack = !isSelf
            msg.hop_limit = effectiveHopLimit
            msg.reply_id = replyToID ?? 0
            msg.has_reply_id = replyToID != nil
            return buf.withUnsafeMutableBufferPointer {
                Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования сообщения"
            return
        }
        let data = Data(buf.prefix(n))
        // Сообщение в чат — общее для онлайн- и офлайн-ветвей (0.13.0 §2):
        // onFailure асинхронный и должен найти уже добавленное сообщение
        appendMessage(ChatMessage(packetID: packetID,
                                  fromNode: myNodeNum,
                                  text: trimmed,
                                  date: Date(),
                                  isIncoming: false,
                                  status: isSelf ? .delivered : .sending,
                                  channelIndex: Int32(channel),
                                  replyID: replyToID),
                      to: nodeNum)
        let onFailure: ((String) -> Void)? = isSelf ? nil : { [weak self] reason in
            Task { @MainActor in
                self?.pendingAcks.removeValue(forKey: packetID)
                self?.updateMessageStatus(packetID, to: nodeNum, status: .failed, note: reason)
            }
        }
        if state != .connected {
            // Офлайн-очередь (0.13.0 §2): сообщение себе не нужно в очереди —
            // статус уже «доставлено» (рация не подтверждает эхом)
            if !isSelf {
                enqueueOfflineSend(OfflineSend(
                    packetID: packetID, nodeNum: nodeNum,
                    channelIndex: -1,
                    needsAck: true,
                    portnum: UInt32(MESHC_PORT_TEXT_MESSAGE), data: data,
                    queueNote: "Сообщение в очереди — рация ограничивает частую отправку",
                    onFailure: onFailure))
            }
            return
        }
        // Онлайн: реестры — ДО отправки (onFailure асинхронный)
        if !isSelf {
            pendingAcks[packetID] = nodeNum
            scheduleAckTimeout(packetID, nodeNum: nodeNum)
        }
        sendWithRateLimit(data, portnum: UInt32(MESHC_PORT_TEXT_MESSAGE),
                          queueNote: "Сообщение в очереди — рация ограничивает частую отправку",
                          onFailure: onFailure)
    }

    /// Кодирование POSITION_APP-пакета через MeshC (общее для личного чата
    /// и канала): Data{POSITION_APP, Position{latitude_i, longitude_i,
    /// altitude, time}}. nil — ошибка кодирования
    private func encodePositionMessage(packetID: UInt32, to: UInt32, channel: UInt32,
                                       lat: Double, lon: Double, alt: Int32?,
                                       wantAck: Bool) -> Data? {
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer {
            var msg = MeshcPositionMessage()
            msg.packet_id = packetID
            msg.to = to
            msg.channel = channel
            msg.latitude_i = Int32((lat * 1e7).rounded())
            msg.longitude_i = Int32((lon * 1e7).rounded())
            msg.has_altitude = alt != nil
            msg.altitude = alt ?? 0
            msg.time = UInt32(Date().timeIntervalSince1970)
            msg.want_ack = wantAck
            msg.hop_limit = effectiveHopLimit
            return Int(meshc_enc_position_message($0.baseAddress!, $0.count, &msg))
        }
        guard n > 0 else { return nil }
        return Data(buf.prefix(n))
    }

    /// Отправить свою геопозицию сообщением (POSITION_APP) в личный чат
    /// ноды. Позиция: effectivePosition — ручная координата имеет приоритет
    /// над позицией рации (та же семантика, что у карты и расстояний).
    /// Возвращает false и ставит lastError, если позиции нет
    @discardableResult
    public func sendPosition(to nodeNum: UInt32) -> Bool {
        guard state == .connected else {
            lastError = "Рация не подключена"
            return false
        }
        guard let pos = effectivePosition else {
            lastError = "Нет геопозиции — задайте координаты в настройках устройства"
            Diagnostics.log("sendPosition(to=\(nodeNum)) dropped: no position")
            return false
        }
        let channel = sendChannelFor(nodeNum: nodeNum)
        let packetID = UInt32.random(in: 1...UInt32.max)
        // Сообщение себе: рация не подтверждает эхом — статус сразу
        // «доставлено» (та же семантика, что у sendText)
        let isSelf = myNodeNum != 0 && nodeNum == myNodeNum
        let alt = manualPosition?.altitude ?? nodes[myNodeNum]?.altitude
        Diagnostics.log("sendPosition(to=\(nodeNum), канал \(channel), \(String(format: "%.6f, %.6f", pos.lat, pos.lon))) [MeshC]")

        guard let data = encodePositionMessage(packetID: packetID, to: nodeNum, channel: channel,
                                               lat: pos.lat, lon: pos.lon, alt: alt,
                                               wantAck: !isSelf) else {
            lastError = "MeshC: ошибка кодирования геопозиции"
            return false
        }
        // Реестры и сообщение — ДО отправки: onFailure асинхронный
        if !isSelf {
            pendingAcks[packetID] = nodeNum
            scheduleAckTimeout(packetID, nodeNum: nodeNum)
        }
        appendMessage(ChatMessage(packetID: packetID,
                                  fromNode: myNodeNum,
                                  text: Self.locationText(lat: pos.lat, lon: pos.lon, alt: alt),
                                  date: Date(),
                                  isIncoming: false,
                                  status: isSelf ? .delivered : .sending,
                                  channelIndex: Int32(channel),
                                  latitude: pos.lat,
                                  longitude: pos.lon,
                                  altitude: alt),
                      to: nodeNum)
        sendWithRateLimit(data, portnum: UInt32(MESHC_PORT_POSITION_APP),
                          queueNote: "Позиция в очереди — рация ограничивает частую отправку",
                          onFailure: isSelf ? nil : { [weak self] reason in
            Task { @MainActor in
                self?.pendingAcks.removeValue(forKey: packetID)
                self?.updateMessageStatus(packetID, to: nodeNum, status: .failed, note: reason)
            }
        })
        return true
    }

    /// Отправить свою геопозицию в групповой чат канала (broadcast; без ACK —
    /// подтверждения от всех нод затопили бы сеть, как у текста канала)
    @discardableResult
    public func sendPosition(toChannel channelIndex: Int32) -> Bool {
        guard state == .connected else {
            lastError = "Рация не подключена"
            return false
        }
        guard let pos = effectivePosition else {
            lastError = "Нет геопозиции — задайте координаты в настройках устройства"
            Diagnostics.log("sendPosition(chan=\(channelIndex)) dropped: no position")
            return false
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        let alt = manualPosition?.altitude ?? nodes[myNodeNum]?.altitude
        Diagnostics.log("sendPosition(chan=\(channelIndex), \(String(format: "%.6f, %.6f", pos.lat, pos.lon))) [MeshC]")

        guard let data = encodePositionMessage(packetID: packetID, to: MESHC_BROADCAST_ADDR,
                                               channel: UInt32(max(0, channelIndex)),
                                               lat: pos.lat, lon: pos.lon, alt: alt,
                                               wantAck: false) else {
            lastError = "MeshC: ошибка кодирования геопозиции"
            return false
        }
        // Сообщение — ДО отправки: onFailure асинхронный
        appendChannelMessage(ChatMessage(packetID: packetID,
                                         fromNode: myNodeNum,
                                         text: Self.locationText(lat: pos.lat, lon: pos.lon, alt: alt),
                                         date: Date(),
                                         isIncoming: false,
                                         status: .delivered,
                                         channelIndex: channelIndex,
                                         latitude: pos.lat,
                                         longitude: pos.lon,
                                         altitude: alt),
                             channel: channelIndex)
        sendWithRateLimit(data, portnum: UInt32(MESHC_PORT_POSITION_APP),
                          queueNote: "Позиция канала в очереди — рация ограничивает частую отправку",
                          onFailure: { [weak self] reason in
            Task { @MainActor in
                self?.markChannelSendFailed(packetID, channel: channelIndex, reason: reason)
            }
        })
        return true
    }

    /// Человекочитаемый текст сообщения геопозиции («📍 55.75234, 37.61567 · 120 м»):
    /// пишется в ChatMessage.text — поиск, копирование, пересылка и
    /// уведомления работают как обычно
    static func locationText(lat: Double, lon: Double, alt: Int32?) -> String {
        var s = String(format: "📍 %.5f, %.5f", lat, lon)
        if let alt { s += " · \(alt) м" }
        return s
    }

    // MARK: Удаление сообщений (локальная история)

    /// Удалить сообщение из истории личного чата. Удаление ЛОКАЛЬНОЕ:
    /// протокол Meshtastic не передаёт удаления (пакет уже был передан
    /// в эфир) — на других устройствах сообщение останется. Заодно стираются
    /// привязанные к сообщению реакции и трек ACK (если оно ещё отправляется)
    public func deleteMessage(_ message: ChatMessage, to nodeNum: UInt32) {
        guard var list = conversations[nodeNum] else { return }
        // Точечное удаление: именно то сообщение, что тапнуто (id включает
        // fromNode+packetID+date; removeAll снёс бы и дубли доставки)
        guard let idx = list.firstIndex(where: { $0.id == message.id }) else { return }
        list.remove(at: idx)
        conversations[nodeNum] = list
        // Инкрементальная запись (0.16.0 §1): строка удаляется явно (полная
        // замена больше не стирает строки)
        store.deleteMessageRow(convKey: "node:\(nodeNum)", message)
        reactions.removeValue(forKey: reactionStoreKey("node:\(nodeNum)", message.packetID))
        pendingAcks.removeValue(forKey: message.packetID)
        persist()
        Diagnostics.log("deleteMessage: \(message.id) из node:\(nodeNum) (локально)")
    }

    /// Удалить сообщение из истории группового чата канала (локально;
    /// семантика та же, что у deleteMessage(to:))
    public func deleteMessage(_ message: ChatMessage, toChannel channelIndex: Int32) {
        guard var list = channelMessages[channelIndex] else { return }
        // Точечное удаление (см. deleteMessage(to:))
        guard let idx = list.firstIndex(where: { $0.id == message.id }) else { return }
        list.remove(at: idx)
        channelMessages[channelIndex] = list
        store.deleteMessageRow(convKey: "chan:\(channelIndex)", message)
        reactions.removeValue(forKey: reactionStoreKey("chan:\(channelIndex)", message.packetID))
        persist()
        Diagnostics.log("deleteMessage: \(message.id) из chan:\(channelIndex) (локально)")
    }

    /// Очистить историю личного чата (локально): стираются сообщения,
    /// реакции разговора и счётчик непрочитанных
    public func clearConversation(nodeNum: UInt32) {
        conversations.removeValue(forKey: nodeNum)
        // Строки удаляются явно, включая сообщения вне загруженного окна
        // (0.16.0 §1); курсор выбрасывается вместе с чатом
        store.deleteConversationRows(convKey: "node:\(nodeNum)")
        messageCursors.removeValue(forKey: "node:\(nodeNum)")
        let prefix = "node:\(nodeNum)|"
        reactions = reactions.filter { !$0.key.hasPrefix(prefix) }
        unreadCounts.removeValue(forKey: "node:\(nodeNum)")
        persist()
        Diagnostics.log("clearConversation: node:\(nodeNum) (локально)")
    }

    /// Очистить историю группового чата канала (локально; семантика та же,
    /// что у clearConversation(nodeNum:))
    public func clearConversation(channelIndex: Int32) {
        channelMessages.removeValue(forKey: channelIndex)
        store.deleteConversationRows(convKey: "chan:\(channelIndex)")
        messageCursors.removeValue(forKey: "chan:\(channelIndex)")
        let prefix = "chan:\(channelIndex)|"
        reactions = reactions.filter { !$0.key.hasPrefix(prefix) }
        unreadCounts.removeValue(forKey: "chan:\(channelIndex)")
        persist()
        Diagnostics.log("clearConversation: chan:\(channelIndex) (локально)")
    }

    // MARK: Пагинация истории (0.16.0 §1)

    /// Есть ли в истории личного чата более старые сообщения вне загруженного
    /// окна (кнопка «загрузить более старые» в UI)
    public func hasMoreHistory(nodeNum: UInt32) -> Bool {
        store.hasMoreMessages(convKey: "node:\(nodeNum)", beforeID: messageCursors["node:\(nodeNum)"])
    }

    /// Есть ли в истории группового чата канала более старые сообщения вне
    /// загруженного окна (семантика как у hasMoreHistory(nodeNum:))
    public func hasMoreHistory(channelIndex: Int32) -> Bool {
        store.hasMoreMessages(convKey: "chan:\(channelIndex)", beforeID: messageCursors["chan:\(channelIndex)"])
    }

    /// Загружает следующую страницу более старых сообщений в начало истории
    /// личного чата (ставится перед загруженным окном; возвращает число
    /// сообщений, 0 — история исчерпана)
    @discardableResult
    public func loadOlderMessages(nodeNum: UInt32) -> Int {
        loadOlderPage(convKey: "node:\(nodeNum)") { [weak self] msgs in
            guard let self else { return }
            if var list = self.conversations[nodeNum] {
                list.insert(contentsOf: msgs, at: 0)
                self.conversations[nodeNum] = list
            } else {
                self.conversations[nodeNum] = msgs
            }
        }
    }

    /// Загружает следующую страницу более старых сообщений в начало истории
    /// группового чата канала (семантика как у loadOlderMessages(nodeNum:))
    @discardableResult
    public func loadOlderMessages(channelIndex: Int32) -> Int {
        loadOlderPage(convKey: "chan:\(channelIndex)") { [weak self] msgs in
            guard let self else { return }
            if var list = self.channelMessages[channelIndex] {
                list.insert(contentsOf: msgs, at: 0)
                self.channelMessages[channelIndex] = list
            } else {
                self.channelMessages[channelIndex] = msgs
            }
        }
    }

    /// Общая часть: страница из стора по курсору + обновление курсора +
    /// преппенд в историю чата
    private func loadOlderPage(convKey: String, prepend: ([ChatMessage]) -> Void) -> Int {
        guard let cursor = messageCursors[convKey] else { return 0 }
        let page = store.messagesPage(convKey: convKey, beforeID: cursor)
        guard !page.messages.isEmpty else { return 0 }
        messageCursors[convKey] = page.oldestLoadedID
        prepend(page.messages)
        Diagnostics.log("loadOlderMessages: \(convKey) +\(page.messages.count) (пагинация истории)")
        return page.messages.count
    }

    /// Полная выборка сообщений личного чата из БД (экспорт — оконная
    /// загрузка сессии на полные выборки не влияет, 0.16.0 §1)
    public func allMessages(nodeNum: UInt32) -> [ChatMessage] {
        store.allMessages(convKey: "node:\(nodeNum)")
    }

    /// Полная выборка сообщений группового чата канала из БД (экспорт —
    /// семантика как у allMessages(nodeNum:))
    public func allMessages(channelIndex: Int32) -> [ChatMessage] {
        store.allMessages(convKey: "chan:\(channelIndex)")
    }

    /// Канал для личного сообщения: канал получателя (если известен и включён),
    /// иначе primary-канал (например, LongFast), иначе любой включённый, иначе 0
    private func sendChannelFor(nodeNum: UInt32) -> UInt32 {
        if let nodeChannel = nodes[nodeNum]?.channel, nodeChannel > 0,
           let info = channels[Int32(nodeChannel)], !info.isDisabled {
            return nodeChannel
        }
        if let primary = channels.values.first(where: { $0.isPrimary && !$0.isDisabled }) {
            return UInt32(max(0, primary.index))
        }
        if let any = channels.values.first(where: { !$0.isDisabled }) {
            return UInt32(max(0, any.index))
        }
        return sendChannelIndex
    }

    // MARK: Заметки и расстояния нод

    /// Установить локальную заметку ноды (пустой текст удаляет заметку);
    /// персистится в ChatStore
    public func setNodeNote(_ note: String, for nodeNum: UInt32) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            nodeNotes.removeValue(forKey: nodeNum)
        } else {
            nodeNotes[nodeNum] = trimmed
        }
        persist()
        Diagnostics.log("node note !\(String(format: "%08x", nodeNum)): «\(trimmed)»")
    }

    /// Включить/выключить показ позиционных рассылок каналов как сообщений
    /// в чатах каналов (Настройки → Чаты); персистится в ChatStore
    public func setShowChannelPositions(_ enabled: Bool) {
        showChannelPositions = enabled
        persist()
        Diagnostics.log("showChannelPositions = \(enabled)")
    }

    // MARK: - Алерты нод (Настройки → Алерты)

    /// Включить/выключить алерты нод; персистится в ChatStore
    public func setAlertsEnabled(_ enabled: Bool) {
        alertsEnabled = enabled
        persist()
        Diagnostics.log("alerts: enabled=\(enabled)")
    }

    /// Ограничить алерты избранными нодами (иначе — все, кроме своей)
    public func setAlertsFavoritesOnly(_ favoritesOnly: Bool) {
        alertsFavoritesOnly = favoritesOnly
        persist()
    }

    /// Порог батареи для алерта, % (5...50; сеттер клампит)
    public func setBatteryAlertThreshold(_ percent: Int) {
        batteryAlertThreshold = min(50, max(5, percent))
        persist()
    }

    /// Порог «не слышна», часов (1...168; сеттер клампит)
    public func setNotHeardAlertHours(_ hours: Int) {
        notHeardAlertHours = min(168, max(1, hours))
        persist()
    }

    /// Переключатель «новая нода в сети»: уведомление о первом NodeInfo
    /// незнакомой ноды после загрузки базы; персистится в ChatStore
    public func setNotifyAboutNewNodes(_ enabled: Bool) {
        notifyAboutNewNodes = enabled
        persist()
    }

    /// Переключатель «нода пропала (не слышна N часов)»: отдельный
    /// вкл/выкл алерта «не слышна»; персистится в ChatStore
    public func setNotHeardAlertEnabled(_ enabled: Bool) {
        notHeardAlertEnabled = enabled
        persist()
    }

    /// Оценить алерты нод: батарея ≤ порога / не слышна ≥ N часов.
    /// Вызывается при изменении батареи (nodeinfo/telemetry) и
    /// периодическим таймером (раз в минуту, пока подключение) — условие
    /// «не слышна» возникает со временем, а не из пакетов. Дедупликация:
    /// каждое условие срабатывает один раз, перезаряжается при
    /// восстановлении (батарея выше порога / ноду снова слышно). Своя
    /// нода не алертится; «только избранные» — лишь favoriteNodes.
    /// Спец-значения батареи прошивки (101 = USB, 1001 = неизвестно)
    /// пропускаются — только реальные проценты 0...100.
    public func evaluateNodeAlerts(now: Date = Date()) {
        // configReady — иначе шторм алертов по данным первого дампа:
        // ноды добавляются пачками, батареи «поехали» от старых значений
        guard alertsEnabled, configReady, state == .connected else { return }
        for (num, node) in nodes {
            if num == myNodeNum { continue }
            if alertsFavoritesOnly && !favoriteNodes.contains(num) { continue }
            if let lvl = node.batteryLevel, lvl <= 100 {
                if lvl <= UInt32(max(0, batteryAlertThreshold)) {
                    if !alertedBattery.contains(num) {
                        alertedBattery.insert(num)
                        fireAlert(node: node,
                                  body: "Батарея \(lvl)% — ниже порога \(batteryAlertThreshold)%")
                    }
                } else {
                    alertedBattery.remove(num) // восстановилась — перезарядка
                }
            }
            // «Нода пропала» — отдельный переключатель (батарея — под общим)
            if notHeardAlertEnabled, let last = node.lastHeard {
                let hours = now.timeIntervalSince(last) / 3600
                if hours >= Double(notHeardAlertHours) {
                    if !alertedNotHeard.contains(num) {
                        alertedNotHeard.insert(num)
                        fireAlert(node: node,
                                  body: "Не слышна \(Int(hours)) ч — порог \(notHeardAlertHours) ч")
                    }
                } else {
                    alertedNotHeard.remove(num) // снова слышна — перезарядка
                }
            }
        }
    }

    private func fireAlert(node: MeshNode, body: String) {
        Diagnostics.log("alert: \(node.displayName) — \(body)")
        Notifier.shared.notifyAlert(nodeName: node.displayName, body: body, nodeNum: node.num)
    }

    /// Периодическая проверка алертов (раз в минуту, пока подключение)
    private func startAlertTimer() {
        alertTimerTask?.cancel()
        alertTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.evaluateNodeAlerts()
                }
            }
        }
    }

    /// Наша эффективная позиция (ручная позиция имеет приоритет — та же
    /// семантика, что у карты). Используется для расчёта расстояний
    public var effectivePosition: (lat: Double, lon: Double)? {
        if let mp = manualPosition { return (mp.latitude, mp.longitude) }
        // hasValidPosition отсекает (0,0) «null island» — GPS без фикса
        if let my = nodes[myNodeNum], my.hasValidPosition,
           let lat = my.latitude, let lon = my.longitude {
            return (lat, lon)
        }
        return nil
    }

    /// Расстояние до ноды (км, haversine). nil — нет координат (ноды или нас)
    public func distanceKm(to nodeNum: UInt32) -> Double? {
        guard let from = effectivePosition,
              let node = nodes[nodeNum],
              node.hasValidPosition,
              let lat = node.latitude, let lon = node.longitude else { return nil }
        return GeoMath.distanceKm(lat1: from.lat, lon1: from.lon, lat2: lat, lon2: lon)
    }

    /// Расстояние и пеленг до ноды («12.4 км, ЮВ»). nil — нет координат
    public func distanceText(to nodeNum: UInt32) -> String? {
        guard let from = effectivePosition,
              let node = nodes[nodeNum],
              node.hasValidPosition,
              let lat = node.latitude, let lon = node.longitude else { return nil }
        let km = GeoMath.distanceKm(lat1: from.lat, lon1: from.lon, lat2: lat, lon2: lon)
        let bearing = GeoMath.bearingDeg(lat1: from.lat, lon1: from.lon, lat2: lat, lon2: lon)
        return "\(GeoMath.distanceText(km)), \(GeoMath.compassRussian(bearing))"
    }

    /// Короткий и полный текст расстояния за ОДИН проход (UI: значение в
    /// списке + тултип): один расчёт haversine/bearing вместо двух
    public func distanceDetail(to nodeNum: UInt32) -> (short: String, full: String)? {
        guard let from = effectivePosition,
              let node = nodes[nodeNum],
              node.hasValidPosition,
              let lat = node.latitude, let lon = node.longitude else { return nil }
        let km = GeoMath.distanceKm(lat1: from.lat, lon1: from.lon, lat2: lat, lon2: lon)
        let short = GeoMath.distanceText(km)
        let bearing = GeoMath.bearingDeg(lat1: from.lat, lon1: from.lon, lat2: lat, lon2: lon)
        return (short, "\(short), \(GeoMath.compassRussian(bearing))")
    }

    /// Короткий текст расстояния для списка нод («12.4 km»). nil — нет координат
    public func distanceShortText(to nodeNum: UInt32) -> String? {
        guard let km = distanceKm(to: nodeNum) else { return nil }
        return GeoMath.distanceText(km)
    }

    // MARK: Channel editing (local admin via ADMIN_APP)

    /// Установить канал на рации: AdminMessage{set_channel} локальному узлу.
    /// Прямое BLE-подключение = доверенный local admin (from == 0), passkey не нужен.
    public func setChannel(index: Int32, name: String, psk: Data, role: ChannelRole) {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }

        let packetID = UInt32.random(in: 1...UInt32.max)
        Diagnostics.log("admin: set_channel index=\(index) name='\(name)' role=\(role.rawValue) pskSize=\(psk.count) [MeshC]")

        // Кодирование AdminMessage{set_channel} через MeshC
        let nameBytes = Array(name.utf8)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let roleRaw = Int32(role.rawValue)
        let n = nameBytes.withUnsafeBufferPointer { nameBuf -> Int in
            psk.withUnsafeBytes { pskBytes -> Int in
                var ch = MeshcAdminChannel()
                ch.packet_id = packetID
                ch.index = index
                ch.name = nameBuf.baseAddress
                ch.name_len = nameBuf.count
                ch.psk = pskBytes.bindMemory(to: UInt8.self).baseAddress
                ch.psk_len = pskBytes.count
                ch.role = roleRaw
                return buf.withUnsafeMutableBufferPointer {
                    Int(meshc_enc_admin_set_channel($0.baseAddress!, $0.count, myNodeNum, &ch))
                }
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования admin-пакета"
            return
        }

        adminRequests[packetID] = "канал \(index) '\(name)'"
        ble.send(Data(buf.prefix(n)))
        statusText = "Сохраняю канал на рации…"
        scheduleConfigRefresh()
    }

    /// Создать новый secondary-канал на первом свободном индексе (1...7)
    public func createChannel(name: String, psk: Data) {
        let used = Set(channels.keys.filter { index in
            index > 0 && channels[index]?.isDisabled == false
        })
        var index: Int32 = 1
        while index <= 7 && used.contains(index) { index += 1 }
        guard index <= 7 else {
            lastError = "Нет свободных слотов каналов (максимум 7 secondary)"
            return
        }
        setChannel(index: index, name: name, psk: psk, role: .secondary)
    }

    /// После изменения каналов перезапросить конфигурацию, чтобы рация
    /// прислала обновлённый список каналов
    private func scheduleConfigRefresh() {
        configRefreshTask?.cancel()
        configRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.state == .connected else { return }
                self.requestConfig()
            }
        }
    }

    // MARK: Device settings (set_owner / set_config)

    /// Отправка уже закодированных ToRadio-байт (admin через MeshC) +
    /// корреляция ACK/NAK + отложенное обновление конфигурации.
    private func sendAdminBytes(_ data: Data, packetID: UInt32, description: String) {
        adminRequests[packetID] = description
        ble.send(data)
        Diagnostics.log("admin: \(description) [MeshC]")
        statusText = "Сохраняю настройки на рации…"
        scheduleConfigRefresh()
    }

    /// Имя узла (owner): AdminMessage{set_owner} через MeshC. Текущий id без изменений.
    public func setDeviceOwnerNames(longName: String, shortName: String) {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        let userID = nodes[myNodeNum]?.userID ?? ""
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = longName.withCString { longPtr in
            shortName.withCString { shortPtr in
                userID.withCString { idPtr in
                    var owner = MeshcAdminOwner()
                    owner.packet_id = packetID
                    owner.my_node_num = myNodeNum
                    owner.user_id = idPtr
                    owner.user_id_len = userID.utf8.count
                    owner.long_name = longPtr
                    owner.long_name_len = longName.utf8.count
                    owner.short_name = shortPtr
                    owner.short_name_len = shortName.utf8.count
                    return buf.withUnsafeMutableBufferPointer {
                        meshc_enc_admin_set_owner($0.baseAddress!, $0.count, &owner)
                    }
                }
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set_owner"
            return
        }
        sendAdminBytes(Data(buf.prefix(n)), packetID: packetID,
                       description: "set_owner '\(longName)'/'\(shortName)'")
    }

    /// Bluetooth: режим спаривания (+ фиксированный PIN) через MeshC.
    /// Bluetooth оставляем включённым.
    public func setBluetoothPairing(mode: Int32, fixedPin: UInt32) {
        guard bluetoothInfo != nil else {
            lastError = "Конфигурация Bluetooth ещё не загружена"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var bt = MeshcAdminBluetooth()
            bt.packet_id = packetID
            bt.my_node_num = myNodeNum
            bt.enabled = true
            bt.mode = UInt32(max(0, mode))
            bt.fixed_pin = fixedPin
            return meshc_enc_admin_set_bluetooth(ptr.baseAddress!, ptr.count, &bt)
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set_config bluetooth"
            return
        }
        sendAdminBytes(Data(buf.prefix(n)), packetID: packetID,
                       description: "set_config bluetooth mode=\(mode)")
    }

    /// LoRa: регион, modem preset, hop limit — полная секция через MeshC
    /// (copy-modify-send: set_config заменяет секцию целиком).
    public func setLoRa(region: Int32, modemPreset: Int32, hopLimit: UInt32) {
        guard let current = loraInfo else {
            lastError = "Конфигурация LoRa ещё не загружена"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var lora = MeshcAdminLora()
            lora.packet_id = packetID
            lora.my_node_num = myNodeNum
            lora.use_preset = current.usePreset
            lora.modem_preset = UInt32(max(0, modemPreset))
            lora.bandwidth = current.bandwidth
            lora.spread_factor = current.spreadFactor
            lora.coding_rate = current.codingRate
            lora.frequency_offset = current.frequencyOffset
            lora.region = UInt32(max(0, region))
            lora.hop_limit = hopLimit
            lora.tx_enabled = current.txEnabled
            lora.tx_power = current.txPower
            lora.channel_num = current.channelNum
            lora.override_duty_cycle = current.overrideDutyCycle
            lora.sx126x_rx_boosted_gain = current.sx126xRxBoostedGain
            lora.override_frequency = current.overrideFrequency
            lora.ignore_mqtt = current.ignoreMqtt
            lora.serial_hal_only = current.serialHalOnly
            lora.transparent_mode = current.transparentMode
            lora.pa_fan_disabled = current.paFanDisabled
            lora.fem_lna_mode = current.femLnaMode
            lora.config_ok_to_mqtt = current.configOkToMqtt
            return current.ignoreIncoming.withUnsafeBufferPointer { iiPtr in
                lora.ignore_incoming = iiPtr.baseAddress
                lora.ignore_incoming_count = UInt8(min(iiPtr.count, 4))
                return meshc_enc_admin_set_lora(ptr.baseAddress!, ptr.count, &lora)
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set_config lora"
            return
        }
        sendAdminBytes(Data(buf.prefix(n)), packetID: packetID,
                       description: "set_config lora region=\(region) preset=\(modemPreset) hop=\(hopLimit)")
    }

    /// Фиксированные координаты рации: AdminMessage{set_fixed_position} через MeshC.
    /// Прошивка включает fixed_position и распространяет новую позицию в mesh-сеть.
    public func setFixedPosition(latitude: Double, longitude: Double, altitude: Int32?) {
        guard latitude >= -90, latitude <= 90,
              longitude >= -180, longitude <= 180 else {
            lastError = "Координаты вне диапазона (широта ±90, долгота ±180)"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        let latI = Int32((latitude * 1e7).rounded())
        let lonI = Int32((longitude * 1e7).rounded())
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            meshc_enc_admin_set_fixed_position(ptr.baseAddress!, ptr.count,
                                               packetID, myNodeNum,
                                               latI, lonI,
                                               altitude != nil, altitude ?? 0,
                                               UInt32(Date().timeIntervalSince1970))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set_fixed_position"
            return
        }

        // Жёсткая фиксация: пока пользователь не сбросит позицию,
        // входящие broadcast-координаты своей ноды её не переопределяют
        manualPosition = ManualPosition(latitude: latitude, longitude: longitude, altitude: altitude)
        // Персистим: координаты из настроек переживают перезапуск
        // приложения (иначе фиксация терялась после рестарта)
        persist()

        // Оптимистично обновляем свою ноду — карта отреагирует сразу
        if myNodeNum != 0, var myNode = nodes[myNodeNum] {
            myNode.latitude = latitude
            myNode.longitude = longitude
            myNode.altitude = altitude
            myNode.lastHeard = Date()
            nodes[myNodeNum] = myNode
        }
        Diagnostics.log(String(format: "position: manual lock set → %.6f, %.6f (alt %@)",
                               latitude, longitude, altitude.map { String($0) } ?? "nil"))
        sendAdminBytes(Data(buf.prefix(n)), packetID: packetID,
                       description: String(format: "set_fixed_position %.5f,%.5f", latitude, longitude))

        // POSITION_APP-пакет (механизм RX_SRC_USER): рация получает пакет позиции
        // от своего клиента и сохраняет его как свою позицию (прошивка:
        // PositionModule.handleReceivedProtobuf, isFromUs → setLocalPosition) —
        // так работает официальный клиент. Прошивка 2.7 не применяет
        // AdminMessage.set_fixed_position (ACK есть, позиция не меняется —
        // проверено живьём 24.12: ping ноды показывал старую позицию после
        // ACK), поэтому пакет ещё и распространяет новую позицию в mesh-сеть.
        let posPacketID = UInt32.random(in: 1...UInt32.max)
        if let posData = encodePositionMessage(packetID: posPacketID, to: MESHC_BROADCAST_ADDR,
                                               channel: 0, lat: latitude, lon: longitude,
                                               alt: altitude, wantAck: false) {
            sendWithRateLimit(posData, portnum: UInt32(MESHC_PORT_POSITION_APP),
                              queueNote: "Фиксация позиции — пакет позиции в очереди",
                              onFailure: nil)
            Diagnostics.log(String(format: "position: POSITION_APP-пакет отправлен для фиксации %.6f, %.6f",
                                   latitude, longitude))
        } else {
            Diagnostics.log("position: ошибка кодирования POSITION_APP-пакета фиксации")
        }
    }

    /// Сброс фиксированных координат: AdminMessage{remove_fixed_position} через MeshC
    public func removeFixedPosition() {
        // Снимаем жёсткую локальную фиксацию — снова принимаем broadcast-позиции
        if manualPosition != nil {
            manualPosition = nil
            persist() // сброшенная позиция не восстанавливается при рестарте
            Diagnostics.log("position: manual lock released")
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            meshc_enc_admin_remove_fixed_position(ptr.baseAddress!, ptr.count, packetID, myNodeNum)
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования remove_fixed_position"
            return
        }
        sendAdminBytes(Data(buf.prefix(n)), packetID: packetID,
                       description: "remove_fixed_position")
    }

    // MARK: Быстрые сообщения (CannedMessageModule)

    /// Запросить быстрые заготовки сообщений рации:
    /// AdminMessage{get_canned_message_module_messages_request} через MeshC.
    /// Ответ — ADMIN_APP-пакет с полем 11 (строка через '|'); ACK/NAK по
    /// request_id приходит отдельным ROUTING-пакетом (в adminRequests не
    /// регистрируем: результат — сам payload-ответ, а не статус канала).
    /// Страховка по таймауту — 10 секунд (рация может не ответить).
    public func refreshCannedMessages() {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !cannedMessagesBusy, pendingCannedSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            Int(meshc_enc_admin_get_canned_messages(ptr.baseAddress!, ptr.count,
                                                    packetID, myNodeNum))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования get_canned"
            return
        }
        pendingCannedGet = packetID
        cannedMessagesBusy = true
        ble.send(Data(buf.prefix(n)))
        Diagnostics.log("admin: get_canned_messages packet=\(packetID) [MeshC]")
        cannedGetTimeoutCancel?()
        cannedGetTimeoutCancel = scheduler.schedule(after: 10) { [weak self] in
            guard let self, self.pendingCannedGet == packetID else { return }
            self.pendingCannedGet = nil
            self.cannedMessagesBusy = false
            self.statusText = "Быстрые сообщения: рация не ответила"
            Diagnostics.log("MeshSession: get_canned — таймаут ожидания ответа [MeshC]")
        }
    }

    /// Установить быстрые сообщения: join('|') →
    /// AdminMessage{set_canned_message_module_messages} через MeshC →
    /// дождаться ACK/NAK по request_id (механизм adminRequests; статус —
    /// свой, не «Канал сохранён»). Пустой список — явная команда «очистить»
    /// (энкодер всегда пишет поле 36, даже с пустой строкой).
    /// Config-перезапрос не нужен: canned messages не входят в config-дамп.
    public func setCannedMessages(_ messages: [String]) {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !cannedMessagesBusy, pendingCannedSet == nil else { return }
        let joined = messages.joined(separator: "|")
        let packetID = UInt32.random(in: 1...UInt32.max)
        let bytes = Array(joined.utf8)
        // Прошивка хранит messages в char[201]: 200 БАЙТ + NUL (ревью P1.2).
        // Строка длиннее обрезается strncpy без NUL (UB прошивки) и рвётся
        // посередине UTF-8. Жёсткий лимит на уровне сессии; UI предупреждает
        // о суммарной длине в БАЙТАХ.
        guard bytes.count <= 200 else {
            lastError = "Слишком длинно: рация хранит не более 200 байт (у вас \(bytes.count))"
            Diagnostics.log("MeshSession: set_canned отклонён — \(bytes.count) байт > 200 [MeshC]")
            return
        }
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = bytes.withUnsafeBufferPointer { msgBuf -> Int in
            buf.withUnsafeMutableBufferPointer { ptr -> Int in
                Int(meshc_enc_admin_set_canned_messages(ptr.baseAddress!, ptr.count,
                                                        packetID, myNodeNum,
                                                        msgBuf.baseAddress, msgBuf.count))
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set_canned"
            return
        }
        adminRequests[packetID] = "быстрые сообщения"
        pendingCannedSet = packetID
        cannedMessagesBusy = true
        ble.send(Data(buf.prefix(n)))
        Diagnostics.log("admin: set_canned_messages (\(messages.count) шт., \(bytes.count) байт) [MeshC]")
        statusText = "Сохраняю быстрые сообщения на рации…"
        // Таймаут ACK/NAK (P3-хвост ревью 06): при потере ACK busy не виснет
        cannedSetTimeoutCancel?()
        cannedSetTimeoutCancel = scheduler.schedule(after: 10) { [weak self] in
            guard let self, self.pendingCannedSet == packetID else { return }
            self.pendingCannedSet = nil
            self.cannedMessagesBusy = false
            self.statusText = "Быстрые сообщения: нет подтверждения сохранения (ACK не пришёл)"
            Diagnostics.log("MeshSession: set_canned — нет ACK за 10 с [MeshC]")
        }
    }

    /// ADMIN_APP-ответ с canned messages (AdminMessage{11: string}):
    /// строка через '|' → список; пустые элементы отбрасываются (хвостовой
    /// разделитель или пустой список рации). Ответ может прийти и после
    /// таймаута get-запроса — список всё равно обновляем (данные валидны).
    private func applyCannedMessagesResponse(_ evt: MeshcFromRadioEvent) {
        var e = evt // изменяемая копия для C-аксессора
        if pendingCannedGet == nil {
            // Запоздалый/незапрошенный ответ (pending get нет): кэш
            // обновляется — данные валидны. Корреляция payload-ответов по
            // packet_id невозможна (AdminMessage{11} не несёт request_id):
            // запоздалый ответ может «украсть» pending нового get
            // (A-during-B — дизайн-трейдoff, ревью 06 P3; impact ограничен:
            // данные кэша валидны, busy снимается раньше таймаута).
            Diagnostics.log("MeshSession: canned-ответ без pending get — кэш обновлён (запоздалый) [MeshC]")
        }
        cannedGetTimeoutCancel?()
        cannedGetTimeoutCancel = nil
        pendingCannedGet = nil
        let raw = cString(Int(MESHC_MAX_CANNED_LEN)) {
            meshc_evt_canned_messages(&e, $0, Int(MESHC_MAX_CANNED_LEN))
        }
        cannedMessages = raw.split(separator: "|", omittingEmptySubsequences: true)
            .map(String.init)
        if pendingCannedSet == nil {
            cannedMessagesBusy = false
            statusText = "Быстрые сообщения загружены"
        }
        Diagnostics.log("admin: быстрые сообщения загружены (\(cannedMessages.count) шт.) [MeshC]")
    }

    // MARK: Конфигурации модулей (ModuleConfig / PositionConfig)

    /// Запросить конфиг модуля рации: для четырёх модулей —
    /// AdminMessage{get_module_config_request} через MeshC (ответ — полная
    /// секция в AdminMessage{8}); для позиции — AdminMessage{get_config_request:
    /// POSITION_CONFIG} (PositionConfig живёт в config.proto, ответ —
    /// AdminMessage{6: Config{position}}). Ответ может прийти и после
    /// таймаута — кэш всё равно обновляем (данные валидны). Страховка по
    /// таймауту — 10 секунд (рация может не ответить).
    public func refreshModuleConfig(_ kind: ModuleConfigKind) {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !moduleConfigBusy, pendingModuleSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            switch kind {
            case .telemetry:
                return Int(meshc_enc_admin_get_module_config(ptr.baseAddress!, ptr.count,
                                                             packetID, myNodeNum,
                                                             MESHC_MC_TELEMETRY_CONFIG))
            case .neighborInfo:
                return Int(meshc_enc_admin_get_module_config(ptr.baseAddress!, ptr.count,
                                                             packetID, myNodeNum,
                                                             MESHC_MC_NEIGHBORINFO_CONFIG))
            case .storeForward:
                return Int(meshc_enc_admin_get_module_config(ptr.baseAddress!, ptr.count,
                                                             packetID, myNodeNum,
                                                             MESHC_MC_STOREFORWARD_CONFIG))
            case .externalNotification:
                return Int(meshc_enc_admin_get_module_config(ptr.baseAddress!, ptr.count,
                                                             packetID, myNodeNum,
                                                             MESHC_MC_EXTNOTIF_CONFIG))
            case .position:
                return Int(meshc_enc_admin_get_position_config(ptr.baseAddress!, ptr.count,
                                                               packetID, myNodeNum))
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования get для \(kind.label)"
            return
        }
        pendingModuleGet = (packetID, kind)
        moduleConfigBusy = true
        ble.send(Data(buf.prefix(n)))
        Diagnostics.log("admin: get_module_config \(kind.label) packet=\(packetID) [MeshC]")
        moduleGetTimeoutCancel?()
        moduleGetTimeoutCancel = scheduler.schedule(after: 10) { [weak self] in
            guard let self, self.pendingModuleGet?.packetID == packetID else { return }
            self.pendingModuleGet = nil
            self.moduleConfigBusy = false
            self.statusText = "\(kind.label): рация не ответила"
            Diagnostics.log("MeshSession: get_module_config \(kind.label) — таймаут ожидания ответа [MeshC]")
        }
    }

    /// Отправка уже закодированных байт установки конфига модуля + корреляция
    /// ACK/NAK (паттерн sendAdminBytes, но без scheduleConfigRefresh:
    /// ModuleConfig не входит в config-дамп; вместо него после ACK —
    /// best-effort перезапрос модуля, см. scheduleModuleSetRefresh)
    private func sendModuleSetBytes(_ data: Data, packetID: UInt32, kind: ModuleConfigKind) {
        adminRequests[packetID] = "модуль \(kind.label)"
        pendingModuleSet = (packetID, kind)
        moduleConfigBusy = true
        ble.send(data)
        Diagnostics.log("admin: set_module_config \(kind.label) packet=\(packetID) [MeshC]")
        statusText = "Сохраняю \(kind.label) на рации…"
        // Таймаут ACK/NAK (P3-хвост ревью 06): страховка от потерянного ACK
        // (после успешного ACK рация обычно перезагружается — pending чистит обрыв)
        moduleSetTimeoutCancel?()
        moduleSetTimeoutCancel = scheduler.schedule(after: 10) { [weak self] in
            guard let self, let ms = self.pendingModuleSet, ms.packetID == packetID else { return }
            self.pendingModuleSet = nil
            self.moduleConfigBusy = false
            self.statusText = "\(ms.kind.label): нет подтверждения сохранения (ACK не пришёл)"
            Diagnostics.log("MeshSession: set_module_config \(ms.kind.label) — нет ACK за 10 с [MeshC]")
        }
    }

    /// Установка конфига модуля: полная секция (copy-modify-send — черновик
    /// UI инициализируется из кэша сессии) → AdminMessage{set_module_config}
    /// → ACK/NAK по request_id. Прошивка заменяет секцию целиком и
    /// перезагружает рацию (~7 c после ACK; BLE-обрыв → авто-reconnect).
    /// Требует загруженного кэша (иначе сеттер не может собрать полную секцию).
    public func setTelemetryConfig(_ cfg: ModuleTelemetryConfig) {
        guard telemetryConfig != nil else {
            lastError = "Конфигурация телеметрии ещё не загружена — «Обновить с рации»"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !moduleConfigBusy, pendingModuleSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var t = MeshcAdminTelemetry()
            t.packet_id = packetID
            t.my_node_num = myNodeNum
            t.device_update_interval = cfg.deviceUpdateInterval
            t.environment_update_interval = cfg.environmentUpdateInterval
            t.environment_measurement_enabled = cfg.environmentMeasurementEnabled
            t.environment_screen_enabled = cfg.environmentScreenEnabled
            t.environment_display_fahrenheit = cfg.environmentDisplayFahrenheit
            t.air_quality_enabled = cfg.airQualityEnabled
            t.air_quality_interval = cfg.airQualityInterval
            t.power_measurement_enabled = cfg.powerMeasurementEnabled
            t.power_update_interval = cfg.powerUpdateInterval
            t.power_screen_enabled = cfg.powerScreenEnabled
            t.health_measurement_enabled = cfg.healthMeasurementEnabled
            t.health_update_interval = cfg.healthUpdateInterval
            t.health_screen_enabled = cfg.healthScreenEnabled
            t.device_telemetry_enabled = cfg.deviceTelemetryEnabled
            t.air_quality_screen_enabled = cfg.airQualityScreenEnabled
            return Int(meshc_enc_admin_set_telemetry(ptr.baseAddress!, ptr.count, &t))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set telemetry"
            return
        }
        sendModuleSetBytes(Data(buf.prefix(n)), packetID: packetID, kind: .telemetry)
    }

    /// Установка конфига «соседи» (NeighborInfoConfig). Прошивка клампит
    /// updateInterval < 14400 c → 21600 c (предупреждение — в UI).
    public func setNeighborInfoConfig(_ cfg: ModuleNeighborInfoConfig) {
        guard neighborInfoConfig != nil else {
            lastError = "Конфигурация Neighbor Info ещё не загружена — «Обновить с рации»"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !moduleConfigBusy, pendingModuleSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var ni = MeshcAdminNeighborInfo()
            ni.packet_id = packetID
            ni.my_node_num = myNodeNum
            ni.enabled = cfg.enabled
            ni.update_interval = cfg.updateInterval
            ni.transmit_over_lora = cfg.transmitOverLora
            return Int(meshc_enc_admin_set_neighbor_info(ptr.baseAddress!, ptr.count, &ni))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set neighbor_info"
            return
        }
        sendModuleSetBytes(Data(buf.prefix(n)), packetID: packetID, kind: .neighborInfo)
    }

    /// Установка конфига store-and-forward (StoreForwardConfig)
    public func setStoreForwardConfig(_ cfg: ModuleStoreForwardConfig) {
        guard storeForwardConfig != nil else {
            lastError = "Конфигурация Store & Forward ещё не загружена — «Обновить с рации»"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !moduleConfigBusy, pendingModuleSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var sf = MeshcAdminStoreForward()
            sf.packet_id = packetID
            sf.my_node_num = myNodeNum
            sf.enabled = cfg.enabled
            sf.heartbeat = cfg.heartbeat
            sf.records = cfg.records
            sf.history_return_max = cfg.historyReturnMax
            sf.history_return_window = cfg.historyReturnWindow
            sf.is_server = cfg.isServer
            return Int(meshc_enc_admin_set_store_forward(ptr.baseAddress!, ptr.count, &sf))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set store_forward"
            return
        }
        sendModuleSetBytes(Data(buf.prefix(n)), packetID: packetID, kind: .storeForward)
    }

    /// Установка конфига внешнего уведомления (ExternalNotificationConfig)
    public func setExternalNotificationConfig(_ cfg: ModuleExternalNotificationConfig) {
        guard externalNotificationConfig != nil else {
            lastError = "Конфигурация внешнего уведомления ещё не загружена — «Обновить с рации»"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !moduleConfigBusy, pendingModuleSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var en = MeshcAdminExternalNotification()
            en.packet_id = packetID
            en.my_node_num = myNodeNum
            en.enabled = cfg.enabled
            en.output_ms = cfg.outputMs
            en.output = cfg.output
            en.active = cfg.active
            en.alert_message = cfg.alertMessage
            en.alert_bell = cfg.alertBell
            en.use_pwm = cfg.usePwm
            en.output_vibra = cfg.outputVibra
            en.output_buzzer = cfg.outputBuzzer
            en.alert_message_vibra = cfg.alertMessageVibra
            en.alert_message_buzzer = cfg.alertMessageBuzzer
            en.alert_bell_vibra = cfg.alertBellVibra
            en.alert_bell_buzzer = cfg.alertBellBuzzer
            en.nag_timeout = cfg.nagTimeout
            en.use_i2s_as_buzzer = cfg.useI2SAsBuzzer
            return Int(meshc_enc_admin_set_external_notification(ptr.baseAddress!, ptr.count, &en))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set external_notification"
            return
        }
        sendModuleSetBytes(Data(buf.prefix(n)), packetID: packetID, kind: .externalNotification)
    }

    /// Установка позиционных настроек (PositionConfig, config.proto):
    /// AdminMessage{set_config: Config{position}} — полная секция
    /// (copy-modify-send). Прошивка заменяет секцию и перезагружает рацию.
    public func setPositionConfig(_ cfg: RadioPositionConfig) {
        guard positionConfig != nil else {
            lastError = "Позиционные настройки ещё не загружены — «Обновить с рации»"
            return
        }
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard !moduleConfigBusy, pendingModuleSet == nil else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            var p = MeshcAdminPositionConfig()
            p.packet_id = packetID
            p.my_node_num = myNodeNum
            p.position_broadcast_secs = cfg.positionBroadcastSecs
            p.position_broadcast_smart_enabled = cfg.positionBroadcastSmartEnabled
            p.fixed_position = cfg.fixedPosition
            p.gps_enabled = cfg.gpsEnabled
            p.gps_update_interval = cfg.gpsUpdateInterval
            p.gps_attempt_time = cfg.gpsAttemptTime
            p.position_flags = cfg.positionFlags
            p.rx_gpio = cfg.rxGpio
            p.tx_gpio = cfg.txGpio
            p.broadcast_smart_minimum_distance = cfg.broadcastSmartMinimumDistance
            p.broadcast_smart_minimum_interval_secs = cfg.broadcastSmartMinimumIntervalSecs
            p.gps_en_gpio = cfg.gpsEnGpio
            p.gps_mode = cfg.gpsMode
            return Int(meshc_enc_admin_set_position_config(ptr.baseAddress!, ptr.count, &p))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования set position_config"
            return
        }
        sendModuleSetBytes(Data(buf.prefix(n)), packetID: packetID, kind: .position)
    }

    /// ADMIN_APP-ответ с конфигом модуля (AdminMessage{8: ModuleConfig}):
    /// секция определяется тегом oneof (evt.mc_module). Кэш обновляется
    /// всегда (данные валидны, даже если get-таймаут уже сработал); pending
    /// и busy снимаются, если секция соответствует ожидавшему get.
    private func applyModuleConfigResponse(_ evt: MeshcFromRadioEvent) {
        let kind: ModuleConfigKind
        switch evt.mc_module {
        case Int32(MESHC_MC_TELEMETRY_CONFIG):
            telemetryConfig = ModuleTelemetryConfig(
                deviceUpdateInterval: evt.mc_tel_device_update_interval == UInt32.max ? 0 : evt.mc_tel_device_update_interval,
                environmentUpdateInterval: evt.mc_tel_environment_update_interval == UInt32.max ? 0 : evt.mc_tel_environment_update_interval,
                environmentMeasurementEnabled: evt.mc_tel_environment_measurement_enabled,
                environmentScreenEnabled: evt.mc_tel_environment_screen_enabled,
                environmentDisplayFahrenheit: evt.mc_tel_environment_display_fahrenheit,
                airQualityEnabled: evt.mc_tel_air_quality_enabled,
                airQualityInterval: evt.mc_tel_air_quality_interval == UInt32.max ? 0 : evt.mc_tel_air_quality_interval,
                powerMeasurementEnabled: evt.mc_tel_power_measurement_enabled,
                powerUpdateInterval: evt.mc_tel_power_update_interval == UInt32.max ? 0 : evt.mc_tel_power_update_interval,
                powerScreenEnabled: evt.mc_tel_power_screen_enabled,
                healthMeasurementEnabled: evt.mc_tel_health_measurement_enabled,
                healthUpdateInterval: evt.mc_tel_health_update_interval == UInt32.max ? 0 : evt.mc_tel_health_update_interval,
                healthScreenEnabled: evt.mc_tel_health_screen_enabled,
                deviceTelemetryEnabled: evt.mc_tel_device_telemetry_enabled,
                airQualityScreenEnabled: evt.mc_tel_air_quality_screen_enabled)
            kind = .telemetry
        case Int32(MESHC_MC_NEIGHBORINFO_CONFIG):
            neighborInfoConfig = ModuleNeighborInfoConfig(
                enabled: evt.mc_ni_enabled,
                updateInterval: evt.mc_ni_update_interval == UInt32.max ? 0 : evt.mc_ni_update_interval,
                transmitOverLora: evt.mc_ni_transmit_over_lora)
            kind = .neighborInfo
        case Int32(MESHC_MC_STOREFORWARD_CONFIG):
            storeForwardConfig = ModuleStoreForwardConfig(
                enabled: evt.mc_sf_enabled,
                heartbeat: evt.mc_sf_heartbeat,
                records: evt.mc_sf_records == UInt32.max ? 0 : evt.mc_sf_records,
                historyReturnMax: evt.mc_sf_history_return_max == UInt32.max ? 0 : evt.mc_sf_history_return_max,
                historyReturnWindow: evt.mc_sf_history_return_window == UInt32.max ? 0 : evt.mc_sf_history_return_window,
                isServer: evt.mc_sf_is_server)
            kind = .storeForward
        case Int32(MESHC_MC_EXTNOTIF_CONFIG):
            externalNotificationConfig = ModuleExternalNotificationConfig(
                enabled: evt.mc_en_enabled,
                outputMs: evt.mc_en_output_ms == UInt32.max ? 0 : evt.mc_en_output_ms,
                output: evt.mc_en_output == UInt32.max ? 0 : evt.mc_en_output,
                active: evt.mc_en_active,
                alertMessage: evt.mc_en_alert_message,
                alertBell: evt.mc_en_alert_bell,
                usePwm: evt.mc_en_use_pwm,
                outputVibra: evt.mc_en_output_vibra == UInt32.max ? 0 : evt.mc_en_output_vibra,
                outputBuzzer: evt.mc_en_output_buzzer == UInt32.max ? 0 : evt.mc_en_output_buzzer,
                alertMessageVibra: evt.mc_en_alert_message_vibra,
                alertMessageBuzzer: evt.mc_en_alert_message_buzzer,
                alertBellVibra: evt.mc_en_alert_bell_vibra,
                alertBellBuzzer: evt.mc_en_alert_bell_buzzer,
                nagTimeout: evt.mc_en_nag_timeout == UInt32.max ? 0 : evt.mc_en_nag_timeout,
                useI2SAsBuzzer: evt.mc_en_use_i2s_as_buzzer)
            kind = .externalNotification
        default:
            return /* неизвестный модуль — кэш не трогаем */
        }
        Diagnostics.log("admin: конфиг модуля \(kind.label) загружен [MeshC]")
        if pendingModuleGet?.kind == kind {
            // Таймер гасим ТОЛЬКО для того запроса, на который пришёл ответ
            // (ревью P1.4: безусловный cancel проглатывал таймер нового get,
            // если приходил запоздалый ответ старого — busy мог зависнуть)
            moduleGetTimeoutCancel?()
            moduleGetTimeoutCancel = nil
            pendingModuleGet = nil
            moduleConfigBusy = false
            statusText = "\(kind.label): конфигурация получена"
        }
    }

    /// Ответ/дамп с PositionConfig (AdminMessage{6: Config{position}} или
    /// FromRadio.config): кэш обновляется всегда; pending get-запроса
    /// снимается, если это был именно он. fromDump=true — вызов из config-
    /// дампа (секция приходит без запроса): pending НЕ снимается (P3-хвост
    /// ревью 06 — дамп «крадёт» pending position-get; корреляция payload-
    /// ответов по packet_id невозможна: AdminMessage{6} не несёт request_id).
    private func applyPositionConfigResponse(_ evt: MeshcFromRadioEvent, fromDump: Bool = false) {
        positionConfig = RadioPositionConfig(
            positionBroadcastSecs: evt.pos_cfg_broadcast_secs == UInt32.max ? 0 : evt.pos_cfg_broadcast_secs,
            positionBroadcastSmartEnabled: evt.pos_cfg_smart_enabled,
            fixedPosition: evt.pos_cfg_fixed_position,
            gpsEnabled: evt.pos_cfg_gps_enabled,
            gpsUpdateInterval: evt.pos_cfg_gps_update_interval == UInt32.max ? 0 : evt.pos_cfg_gps_update_interval,
            gpsAttemptTime: evt.pos_cfg_gps_attempt_time == UInt32.max ? 0 : evt.pos_cfg_gps_attempt_time,
            positionFlags: evt.pos_cfg_position_flags == UInt32.max ? 0 : evt.pos_cfg_position_flags,
            rxGpio: evt.pos_cfg_rx_gpio == UInt32.max ? 0 : evt.pos_cfg_rx_gpio,
            txGpio: evt.pos_cfg_tx_gpio == UInt32.max ? 0 : evt.pos_cfg_tx_gpio,
            broadcastSmartMinimumDistance: evt.pos_cfg_smart_min_distance == UInt32.max ? 0 : evt.pos_cfg_smart_min_distance,
            broadcastSmartMinimumIntervalSecs: evt.pos_cfg_smart_min_interval_secs == UInt32.max ? 0 : evt.pos_cfg_smart_min_interval_secs,
            gpsEnGpio: evt.pos_cfg_gps_en_gpio == UInt32.max ? 0 : evt.pos_cfg_gps_en_gpio,
            gpsMode: evt.pos_cfg_gps_mode == UInt32.max ? 0 : evt.pos_cfg_gps_mode)
        Diagnostics.log("admin: позиционные настройки загружены (broadcast=\(positionConfig?.positionBroadcastSecs ?? 0) c) [MeshC]")
        if fromDump {
            if pendingModuleGet?.kind == .position {
                Diagnostics.log("MeshSession: config-дамп — pending position get не снят (дамп не ответ на get) [MeshC]")
            }
            return
        }
        if pendingModuleGet?.kind == .position {
            moduleGetTimeoutCancel?()
            moduleGetTimeoutCancel = nil
            pendingModuleGet = nil
            moduleConfigBusy = false
            statusText = "Позиционные настройки загружены"
        }
    }

    /// Best-effort перезапрос модуля после ACK установки: прошивка могла
    /// клампит значения; ответ обычно приходит до перезагрузки (~7 c).
    /// При обрыве соединения отменяется (pending чистит failPendingOnDisconnect).
    private func scheduleModuleSetRefresh(_ kind: ModuleConfigKind) {
        moduleSetRefreshCancel?()
        moduleSetRefreshCancel = scheduler.schedule(after: 3) { [weak self] in
            guard let self else { return }
            self.moduleSetRefreshCancel = nil
            self.refreshModuleConfig(kind)
        }
    }

    // MARK: Управление нодами (избранное / игнор / mute / удаление)

    /// Вид операции над нодой (для корреляции ACK/NAK и отката)
    private enum NodeOpKind {
        case remove, favAdd, favRemove, ignAdd, ignRemove, muteToggle

        var label: String {
            switch self {
            case .remove: return "remove_by_nodenum"
            case .favAdd: return "set_favorite_node"
            case .favRemove: return "remove_favorite_node"
            case .ignAdd: return "set_ignored_node"
            case .ignRemove: return "remove_ignored_node"
            case .muteToggle: return "toggle_muted_node"
            }
        }
    }

    /// Удалить ноду из nodedb рации. Необратимо на стороне рации;
    /// после ACK клиент дополнительно стирает кэш ноды и историю чата.
    public func removeNode(_ nodeNum: UInt32) {
        sendNodeOp(.remove, nodeNum)
    }

    /// Добавить/убрать ноду из избранного (избранные — первыми в списке)
    public func toggleFavorite(_ nodeNum: UInt32) {
        sendNodeOp(favoriteNodes.contains(nodeNum) ? .favRemove : .favAdd, nodeNum)
    }

    /// Игнорировать ноду: рация игнорирует её пакеты; клиент приглушает её
    /// в списке и не шлёт уведомления
    public func toggleIgnored(_ nodeNum: UInt32) {
        sendNodeOp(ignoredNodes.contains(nodeNum) ? .ignRemove : .ignAdd, nodeNum)
    }

    /// Заглушить ноду: без уведомлений, сообщения остаются в истории
    public func toggleMuted(_ nodeNum: UInt32) {
        sendNodeOp(.muteToggle, nodeNum)
    }

    /// Заглушить/включить уведомления канала: локальная настройка (у
    /// каналов нет admin-mute на рации), персист в ChatStore; сообщения
    /// остаются в истории и в счётчике непрочитанных — как у muted-нод
    public func toggleChannelMuted(_ channelIndex: Int32) {
        if mutedChannels.contains(channelIndex) { mutedChannels.remove(channelIndex) }
        else { mutedChannels.insert(channelIndex) }
        persist()
    }

    public func isChannelMuted(_ channelIndex: Int32) -> Bool {
        mutedChannels.contains(channelIndex)
    }

    /// Быстрый ответ из уведомления: отправить текст в разговор и сбросить
    /// непрочитанные (sendText сам добавляет сообщение в историю и
    /// персистит; отдельный persist — для изменения непрочитанных)
    private func quickReply(selection: ChatSelection, text: String) {
        switch selection {
        case .node(let num):
            sendText(to: num, text: text)
            unreadCounts["node:\(num)"] = nil
        case .channel(let index):
            sendText(toChannel: index, text: text)
            unreadCounts["chan:\(index)"] = nil
        case .device, .map:
            return // уведомления о них не бывают
        }
        persist()
    }

    private func sendNodeOp(_ kind: NodeOpKind, _ nodeNum: UInt32) {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            switch kind {
            case .remove:
                return Int(meshc_enc_admin_remove_by_nodenum(ptr.baseAddress!, ptr.count, packetID, myNodeNum, nodeNum))
            case .favAdd:
                return Int(meshc_enc_admin_set_favorite_node(ptr.baseAddress!, ptr.count, packetID, myNodeNum, nodeNum))
            case .favRemove:
                return Int(meshc_enc_admin_remove_favorite_node(ptr.baseAddress!, ptr.count, packetID, myNodeNum, nodeNum))
            case .ignAdd:
                return Int(meshc_enc_admin_set_ignored_node(ptr.baseAddress!, ptr.count, packetID, myNodeNum, nodeNum))
            case .ignRemove:
                return Int(meshc_enc_admin_remove_ignored_node(ptr.baseAddress!, ptr.count, packetID, myNodeNum, nodeNum))
            case .muteToggle:
                return Int(meshc_enc_admin_toggle_muted_node(ptr.baseAddress!, ptr.count, packetID, myNodeNum, nodeNum))
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования операции над нодой"
            return
        }
        // Оптимистичное локальное состояние (при NAK — откат, как с реакциями)
        applyNodeOpOnSend(kind, nodeNum)
        nodeOps[packetID] = (kind, nodeNum)
        ble.send(Data(buf.prefix(n)))
        statusText = "Отправляю операцию над нодой \(String(format: "!%08x", nodeNum)) на рацию…"
        Diagnostics.log("nodeop: \(kind.label) \(String(format: "!%08x", nodeNum)) pid=\(packetID) [MeshC]")
    }

    /// Оптимистичное состояние при отправке
    private func applyNodeOpOnSend(_ kind: NodeOpKind, _ nodeNum: UInt32) {
        switch kind {
        case .favAdd: favoriteNodes.insert(nodeNum)
        case .favRemove: favoriteNodes.remove(nodeNum)
        case .ignAdd: ignoredNodes.insert(nodeNum)
        case .ignRemove: ignoredNodes.remove(nodeNum)
        case .muteToggle:
            if mutedNodes.contains(nodeNum) { mutedNodes.remove(nodeNum) }
            else { mutedNodes.insert(nodeNum) }
        case .remove: break // без оптимизации — состояние меняется по ACK
        }
        persist()
    }

    /// NAK: откат оптимистичного состояния
    private func rollbackNodeOp(_ kind: NodeOpKind, _ nodeNum: UInt32) {
        switch kind {
        case .favAdd: favoriteNodes.remove(nodeNum)
        case .favRemove: favoriteNodes.insert(nodeNum)
        case .ignAdd: ignoredNodes.remove(nodeNum)
        case .ignRemove: ignoredNodes.insert(nodeNum)
        case .muteToggle:
            if mutedNodes.contains(nodeNum) { mutedNodes.remove(nodeNum) }
            else { mutedNodes.insert(nodeNum) }
        case .remove: break
        }
        persist()
    }

    /// ACK: для remove — стираем кэш ноды и историю чата на клиенте
    private func commitNodeOpOnAck(_ kind: NodeOpKind, _ nodeNum: UInt32) {
        guard kind == .remove else { return } // остальные уже в оптимистичном состоянии
        nodes.removeValue(forKey: nodeNum)
        conversations.removeValue(forKey: nodeNum)
        // Инкрементальная запись (0.16.0 §1): строки чата стираются явно —
        // полная замена больше не сотрёт их (иначе история переживёт в БД
        // и вернётся при следующем load(), вопреки документации removeNode)
        store.deleteConversationRows(convKey: "node:\(nodeNum)")
        messageCursors.removeValue(forKey: "node:\(nodeNum)")
        persist()
    }


    /// Отправить сообщение в групповой чат канала (broadcast всем участникам канала);
    /// `replyToID` — id пакета сообщения, на который это ответ
    public func sendText(toChannel channelIndex: Int32, text: String, replyToID: UInt32? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Diagnostics.log("sendText(channel=\(channelIndex)) dropped: пустой текст")
            return
        }
        // Лимит длины (см. sendText(to:) — oversized прошивка игнорирует молча)
        let textByteCount = trimmed.utf8.count
        guard textByteCount <= Self.maxTextBytes else {
            lastError = "Сообщение слишком длинное: \(textByteCount) байт (лимит \(Self.maxTextBytes)) — сократите текст"
            Diagnostics.log("sendText(channel=\(channelIndex)) rejected: \(textByteCount) bytes > \(Self.maxTextBytes) [MeshC]")
            return
        }
        let packetID = UInt32.random(in: 1...UInt32.max)
        Diagnostics.log("sendText(channel=\(channelIndex), \(trimmed.count) chars, reply=\(replyToID.map(String.init) ?? "nil")) [MeshC]")

        // Broadcast без ACK: подтверждения от всех нод затопили бы сеть
        let textBytes = Array(trimmed.utf8)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = textBytes.withUnsafeBufferPointer { bytes -> Int in
            var msg = MeshcTextMessage()
            msg.packet_id = packetID
            msg.to = MESHC_BROADCAST_ADDR
            msg.channel = UInt32(max(0, channelIndex))
            msg.text = bytes.baseAddress
            msg.text_len = bytes.count
            msg.want_ack = false
            msg.hop_limit = effectiveHopLimit
            msg.reply_id = replyToID ?? 0
            msg.has_reply_id = replyToID != nil
            return buf.withUnsafeMutableBufferPointer {
                Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования сообщения"
            return
        }
        let data = Data(buf.prefix(n))
        // Сообщение в чат — общее для онлайн- и офлайн-ветвей (0.13.0 §2)
        appendChannelMessage(ChatMessage(packetID: packetID,
                                         fromNode: myNodeNum,
                                         text: trimmed,
                                         date: Date(),
                                         isIncoming: false,
                                         status: .delivered,
                                         channelIndex: channelIndex,
                                         replyID: replyToID),
                             channel: channelIndex)
        let onFailure: (String) -> Void = { [weak self] reason in
            Task { @MainActor in
                self?.markChannelSendFailed(packetID, channel: channelIndex, reason: reason)
            }
        }
        if state != .connected {
            // Офлайн-очередь (0.13.0 §2): broadcast — статус «доставлено»
            // (ACK нет), но пакет отправится при подключении
            enqueueOfflineSend(OfflineSend(
                packetID: packetID, nodeNum: 0,
                channelIndex: channelIndex,
                needsAck: false,
                portnum: UInt32(MESHC_PORT_TEXT_MESSAGE), data: data,
                queueNote: "Сообщение канала в очереди — рация ограничивает частую отправку",
                onFailure: onFailure))
            return
        }
        sendWithRateLimit(data, portnum: UInt32(MESHC_PORT_TEXT_MESSAGE),
                          queueNote: "Сообщение канала в очереди — рация ограничивает частую отправку",
                          onFailure: onFailure)
    }

    // MARK: Офлайн-очередь отправки (0.13.0 §2)

    /// Постановка в офлайн-очередь + состояние UI (паритет с Android
    /// enqueueOfflineSend). Сообщения себе в очередь не попадают (статус
    /// уже «доставлено» — рация не подтверждает эхом).
    private func enqueueOfflineSend(_ item: OfflineSend) {
        offlineSends.append(item)
        offlineQueueCount = offlineSends.count
        statusText = "В очереди: \(offlineSends.count) сообщ. (офлайн) — отправлю при подключении"
        // 0.15.0 §3: персист — сообщение переживает рестарт приложения
        store.addOfflineSend(ChatStore.OfflineSendRecord(
            packetID: item.packetID,
            convKind: item.needsAck ? "node" : "chan",
            convID: item.needsAck ? Int64(item.nodeNum) : Int64(max(0, item.channelIndex)),
            needsAck: item.needsAck,
            portnum: item.portnum,
            data: item.data,
            queueNote: item.queueNote,
            ts: Int64(Date().timeIntervalSince1970)))
        Diagnostics.log("offline: отправка в очереди (размер \(offlineSends.count)) [MeshC]")
    }

    /// Обработчик сбоя для восстановленной записи офлайн-очереди (0.15.0 §3)
    /// — пересоздаёт onFailure-замыкания sendText/sendChannelText (статус
    /// сообщения → Failed с причиной сбоя записи). Паритет с Android
    /// (там персист без onFailure — transport.send fire-and-forget)
    private func restoredSendFailure(packetID: UInt32, nodeNum: UInt32,
                                     channelIndex: Int32, needsAck: Bool) -> (String) -> Void {
        if needsAck {
            return { [weak self] reason in
                Task { @MainActor in
                    self?.pendingAcks.removeValue(forKey: packetID)
                    self?.updateMessageStatus(packetID, to: nodeNum, status: .failed, note: reason)
                }
            }
        }
        return { [weak self] reason in
            Task { @MainActor in
                self?.markChannelSendFailed(packetID, channel: channelIndex, reason: reason)
            }
        }
    }

    /// Сброс офлайн-очереди при подключении (0.13.0 §2): пакеты идут обычным
    /// путём (rate gate S9 — при закрытом окне попадут в deferredSends).
    /// pendingAcks регистрируется на flush — следующий обрыв failPendingOnDisconnect
    /// уже повалит их (сообщение ушло в рацию, подтверждения не дождались).
    private func flushOfflineQueue() {
        guard !offlineSends.isEmpty else { return }
        let items = offlineSends
        offlineSends.removeAll()
        offlineQueueCount = 0
        // 0.15.0 §3: сброшенные записи удаляются из персиста
        store.removeOfflineSends(items.map { $0.packetID })
        Diagnostics.log("offline: сброс очереди — \(items.count) отправ. [MeshC]")
        for item in items {
            if item.needsAck {
                pendingAcks[item.packetID] = item.nodeNum
                scheduleAckTimeout(item.packetID, nodeNum: item.nodeNum)
            }
            sendWithRateLimit(item.data, portnum: item.portnum,
                              queueNote: item.queueNote, onFailure: item.onFailure)
        }
    }

    // MARK: Event handlers

    private func handleStateChange(_ newState: BLEState) {
        state = newState
        isScanning = newState == .scanning
        switch newState {
        case .off:
            statusText = "Bluetooth выключен или недоступен"
        case .poweredOn:
            if statusText == "Включаю Bluetooth…" { statusText = "Готов к сканированию" }
        case .scanning:
            statusText = "Сканирую устройства…"
        case .connecting:
            statusText = "Подключение…"
        case .connected:
            statusText = "BLE подключён, запрошиваю конфигурацию…"
        case .disconnected:
            statusText = "Соединение потеряно"
        }
    }

    private func handleConnectionChanged(_ connected: Bool) {
        if connected {
            configReady = false
            refreshingNodes = false
            reconnectTask?.cancel()
            reconnectAttempts = 0
            lastError = nil
            Notifier.shared.requestAuthorizationIfNeeded()
            pairingModeText = nil
            pairingIsOpen = false
            firmwareVersion = nil
            configPacketsReceived = 0
            nodeInfoCount = 0
            nodes.removeAll()
            // Конфигурация каналов — сброс (паритет с nodes: дамп новой
            // рации наполнит заново; восстановленные из БД записи — только
            // до подключения, pskKnown=false)
            channels.removeAll()
            deviceInfo = DeviceInfo(name: connectedDeviceName ?? "Meshtastic",
                                    connectedAt: Date())
            bluetoothInfo = nil
            loraInfo = nil
            positionFixed = nil
            // Кэши конфигов модулей — сброс (как bluetooth/lora: состояние
            // другой рации не наследуем; positionConfig дампа заполнит
            // заново, модульные — по требованию UI)
            telemetryConfig = nil
            neighborInfoConfig = nil
            storeForwardConfig = nil
            externalNotificationConfig = nil
            positionConfig = nil
            moduleConfigBusy = false
            pendingModuleGet = nil
            moduleGetTimeoutCancel?()
            moduleGetTimeoutCancel = nil
            pendingModuleSet = nil
            moduleSetTimeoutCancel?()
            moduleSetTimeoutCancel = nil
            moduleSetRefreshCancel?()
            moduleSetRefreshCancel = nil
            // Кэш быстрых сообщений — сброс (как модульные: состояние другой
            // рации не наследуем; UI перезапросит список по требованию, P2.7)
            cannedMessages = []
            ownHwLogged = false
            requestConfig()
            statusText = "Подключено. Запрашиваю базу узлов…"
            // Офлайн-очередь (0.13.0 §2): сообщения, набранные без связи,
            // уходят при подключении (rate gate S9 применится на flush).
            // После statusText — иначе заметка rate-limit flush перетирается
            flushOfflineQueue()
            beginDumpWatchdog()
            startAlertTimer()
        } else {
            // Явный лог разрыва на уровне сессии: BLE-слой логирует свою
            // половину, но переходы вроде poweredOff Bluetooth были тихими
            Diagnostics.log("MeshSession: соединение разорвано (handleConnectionChanged=false)")
            endDumpWatchdog()
            alertTimerTask?.cancel()
            // Сбросить отложенную запись чатов (debounce ChatStore), чтобы
            // последнее состояние не потерялось в окне debounce
            store.flushNow()
            configReady = false
            refreshingNodes = false
            // Пакеты, ждавшие ACK, уже не дождутся его — помечаем failed,
            // чтобы «⏳» не висел навсегда; чистим реестры корреляции
            failPendingOnDisconnect()
            // Авто-reconnect: пробует переподключиться к последнему устройству
            scheduleReconnect()
        }
    }

    /// Отправить want_config_id — рация ответит полной базой узлов и config_complete_id
    private func requestConfig() {
        wantConfigID = UInt32.random(in: 1...UInt32.max)
        var buf = [UInt8](repeating: 0, count: 32)
        let n = buf.withUnsafeMutableBufferPointer {
            Int(meshc_enc_want_config_id($0.baseAddress!, $0.count, wantConfigID))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования want_config_id"
            return
        }
        Diagnostics.log("MeshSession: want_config_id=\(wantConfigID) [MeshC]")
        ble.send(Data(buf.prefix(n)))
    }

    /// Принудительный перезапрос базы узлов с рации (кнопка «Обновить
    /// список»): рация пришлёт полный дамп (my_info + все node_info +
    /// каналы + config_complete). Повторный запрос игнорируется, пока идёт
    /// первый; страховка — общий watchdog дампа (см. beginDumpWatchdog):
    /// фиксированные 30 с ложились ложным таймаутом на большой базе.
    public func refreshNodes() {
        guard state == .connected, !refreshingNodes else { return }
        refreshingNodes = true
        statusText = "Обновляю базу узлов…"
        Diagnostics.log("MeshSession: ручной перезапрос базы узлов [MeshC]")
        requestConfig()
        beginDumpWatchdog()
    }

    /// Watchdog дампа конфигурации. Дамп большой базы (162 ноды = сотни
    /// пакетов) честно длится десятки секунд, а фиксированный таймаут 8 с
    /// ложно срабатывал и перезапускал дамп с начала (по 4 дампа на
    /// подключение + ложная тревога в UI). Поэтому следим за «тишиной»:
    /// нет ни одного пакета 15 секунд — повторяем запрос (максимум 2 раза);
    /// дамп не завершился за 180 секунд — считаем конфигурацию загруженной
    /// частично (узлы и каналы всё равно копятся из потока).
    private func beginDumpWatchdog() {
        configRetryTask?.cancel()
        dumpActive = true
        dumpStartedAt = Date()
        lastDumpPacketAt = Date()
        dumpRetries = 0
        configRetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.dumpActive, self.state == .connected else { return }
                    let now = Date()
                    let last = self.lastDumpPacketAt ?? self.dumpStartedAt ?? now
                    let stale = now.timeIntervalSince(last)
                    let overall = self.dumpStartedAt.map { now.timeIntervalSince($0) } ?? 0
                    if overall > Self.dumpOverallTimeout {
                        self.finishDump(partial: true)
                    } else if stale > Self.dumpStaleTimeout {
                        if self.dumpRetries < Self.dumpMaxRetries {
                            self.dumpRetries += 1
                            self.lastDumpPacketAt = now
                            Diagnostics.log("MeshSession: дамп базы молчит \(Int(stale)) с — повтор \(self.dumpRetries)/\(Self.dumpMaxRetries)")
                            self.statusText = "Рация не присылает базу узлов… (повтор \(self.dumpRetries)/\(Self.dumpMaxRetries))"
                            self.requestConfig()
                        } else {
                            self.finishDump(partial: true)
                        }
                    }
                }
            }
        }
    }

    private static let dumpStaleTimeout: TimeInterval = 15
    private static let dumpOverallTimeout: TimeInterval = 180
    private static let dumpMaxRetries = 2

    /// Дамп завершился (config_complete) или watchdog снят
    private func endDumpWatchdog() {
        dumpActive = false
        configRetryTask?.cancel()
    }

    /// Partial-фолбэк: не вешать UI навсегда — конфигурацию считаем
    /// загруженной частично (узлы/каналы копятся из потока и так)
    private func finishDump(partial: Bool) {
        endDumpWatchdog()
        guard partial else { return }
        if refreshingNodes {
            refreshingNodes = false
            statusText = "База узлов: рация не ответила (дамп не завершён)"
        } else if !configReady {
            configReady = true
            statusText = "Готов к работе (конфигурация загружена частично)"
        }
        Diagnostics.log("MeshSession: дамп конфигурации не завершён — partial (nodes=\(nodes.count), channels=\(channels.count))")
    }

    private func scheduleReconnect() {
        guard let device = lastConnectedDevice else { return }
        reconnectTask?.cancel()
        // Экспоненциальный бэкoff 3 → 6 → 12 → … → 60 с (раньше: жёсткие
        // 3 с без бэкoffа — шторм подключений при недоступной рации; после
        // выкл. Bluetooth попытки молча Исчезали — теперь ждём включения).
        // Счётчик попыток живёт в reconnectAttempts (сброс — при успехе/
        // ручном подключении/сканировании), переживает перепланировки.
        reconnectTask = Task { [weak self] in
            while !Task.isCancelled {
                let attempt: Int = await MainActor.run { self?.reconnectAttempts ?? 0 }
                let delay = min(60.0, 3.0 * pow(2.0, Double(attempt)))
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.lastConnectedDevice != nil else { return }
                    switch self.state {
                    case .off:
                        // Bluetooth выключен — попытку не тратим, ждём включения
                        self.statusText = "Bluetooth выключен — переподключусь после включения"
                    case .scanning, .connecting, .connected:
                        break // пользователь сканирует / подключение уже идёт
                    case .poweredOn, .disconnected:
                        self.reconnectAttempts += 1
                        let n = self.reconnectAttempts
                        self.statusText = n > 3
                            ? "Переподключаюсь к \(device.name)… (попытка \(n), далее — раз в минуту)"
                            : "Переподключаюсь к \(device.name)…"
                        self.ble.connect(device)
                    }
                }
            }
        }
    }

    /// Основной путь: MeshC (C-ядро) разбирает FromRadio в событие.
    /// При ошибке разбора пакет отбрасывается с логом и hex-дампом;
    /// fallback на SwiftProtobuf отсутствует (MeshClientCore не зависит от
    /// MeshtasticProto — см. Package.swift), счётчик — fromRadioDecodeFailures.
    private func handleFromRadioBytes(_ data: Data) {
        // Любой пакет во время дампа — признак жизни (watchdog дампа)
        if dumpActive { lastDumpPacketAt = Date() }
        var evt = MeshcFromRadioEvent()
        let ok = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return meshc_dec_from_radio(base, data.count, &evt)
        }
        if ok {
            // Диагностика: сырой hex Routing-кадров для идущих traceroute-
            // запросов — кто шлёт ACK/NAK и что внутри пакета (скрытые
            // поля: hop_limit, channel, priority…)
            if evt.type == MESHC_EVT_MESH_PACKET,
               evt.pkt_portnum == UInt32(MESHC_PORT_ROUTING),
               pendingTraceroutes[evt.pkt_request_id] != nil {
                let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
                Diagnostics.log("MeshC: traceroute routing frame (\(data.count) bytes, from=!\(String(format: "%08x", evt.pkt_from)), to=!\(String(format: "%08x", evt.pkt_to))): \(hex)")
            }
            if !configReady {
                configPacketsReceived += 1
                statusText = "Загружаю базу узлов… (\(configPacketsReceived) пакетов)"
            }
            applyEvent(evt)
            return
        }
        fromRadioDecodeFailures += 1
        Diagnostics.log("MeshC: decode failed (\(data.count) bytes) — пакет отброшен (всего: \(fromRadioDecodeFailures))")
        // Hex-дамп сбойного пакета — для диагностики парсера
        let hex = data.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
        Diagnostics.log("MeshC: failed packet hex: \(hex)")
    }

    // MARK: MeshC-события (основной путь разбора)

    private func loraIgnoreIncoming(_ evt: MeshcFromRadioEvent) -> [UInt32] {
        var e = evt // изменяемая копия для C-аксессора
        var buf = [UInt32](repeating: 0, count: 4)
        let n = buf.withUnsafeMutableBufferPointer {
            meshc_evt_lora_ignore_incoming(&e, $0.baseAddress!, 4)
        }
        return Array(buf.prefix(Int(n)))
    }

    private func cString(_ cap: Int, _ body: (UnsafeMutablePointer<CChar>) -> Int) -> String {
        var buf = [Int8](repeating: 0, count: cap)
        let n = buf.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
        return n > 0 ? String(cString: buf) : ""
    }

    private func applyEvent(_ event: MeshcFromRadioEvent) {
        var evt = event // изменяемая копия для C-аксессоров
        switch evt.type {
        case MESHC_EVT_MY_INFO:
            Diagnostics.log("MeshSession: my_info, my_node_num=\(evt.my_node_num) [MeshC]")
            myNodeNum = evt.my_node_num
            deviceInfo.nodeNum = evt.my_node_num
            deviceInfo.rebootCount = evt.reboot_count
            deviceInfo.nodedbCount = evt.nodedb_count
            if evt.device_id_len > 0 {
                var hexBuf = [Int8](repeating: 0, count: 33)
                _ = hexBuf.withUnsafeMutableBufferPointer {
                    meshc_evt_device_id_hex(&evt, $0.baseAddress!, 33)
                }
                let hex = String(cString: hexBuf)
                if !hex.isEmpty { deviceInfo.deviceID = hex }
            }
            if evt.firmware_edition >= 0 {
                deviceInfo.firmwareEdition = Self.firmwareEditionLabel(evt.firmware_edition)
            }
            if nodes[myNodeNum] == nil {
                nodes[myNodeNum] = MeshNode(num: myNodeNum, longName: "", shortName: "",
                                            userID: String(format: "!%08x", myNodeNum), lastHeard: nil)
            }
            // Ручная позиция (настройки → «Координаты») применяется к своей
            // ноде при каждом подключении: если у рации нет GPS-фикса,
            // координаты берутся только отсюда — список нод, карта,
            // расстояния и карточка работают сразу после переподключения
            if let mp = manualPosition, var myNode = nodes[myNodeNum] {
                myNode.latitude = mp.latitude
                myNode.longitude = mp.longitude
                if let alt = mp.altitude { myNode.altitude = alt }
                nodes[myNodeNum] = myNode
            }

        case MESHC_EVT_NODE_INFO:
            var node = nodes[evt.node_num] ?? MeshNode(num: evt.node_num, longName: "", shortName: "",
                                                       userID: String(format: "!%08x", evt.node_num),
                                                       lastHeard: nil)
            let longName = cString(64) { meshc_evt_long_name(&evt, $0, 64) }
            let shortName = cString(16) { meshc_evt_short_name(&evt, $0, 16) }
            let userID = cString(40) { meshc_evt_user_id(&evt, $0, 40) }
            if !longName.isEmpty { node.longName = longName }
            if !shortName.isEmpty { node.shortName = shortName }
            if !userID.isEmpty { node.userID = userID }
            if evt.last_heard > 0 {
                node.lastHeard = Date(timeIntervalSince1970: TimeInterval(evt.last_heard))
            }
            if evt.node_channel > 0 { node.channel = evt.node_channel }
            // Жёсткая блокировка ручной позиции своей ноды
            let ownLocked = (evt.node_num == myNodeNum && manualPosition != nil)
            if evt.has_latitude, evt.has_longitude, !ownLocked {
                let newLat = Double(evt.latitude_i) / 1e7
                let newLon = Double(evt.longitude_i) / 1e7
                if newLat == 0 && newLon == 0 {
                    // (0,0) = GPS без фикса — не затираем известную позицию
                    // «null island» (единая семантика с appendPositionMessage
                    // и MeshNode.hasValidPosition)
                    if evt.node_num == myNodeNum {
                        Diagnostics.log("nodeinfo: own node position (0,0) — без фикса, игнорирую [MeshC]")
                    }
                } else {
                    node.latitude = newLat
                    node.longitude = newLon
                    if evt.node_num == myNodeNum {
                        Diagnostics.log(String(format: "nodeinfo: own node position → %.6f, %.6f [MeshC]",
                                               newLat, newLon))
                    } else if let old = nodes[evt.node_num],
                              old.latitude == newLat, old.longitude == newLon {
                        // координаты не изменились — не засоряем лог
                    } else {
                        // Диагностика: обновление координат удалённой ноды —
                        // проверка связки «нода A вещает → рация B слышит →
                        // клиент B показывает» (например, 4hbb → hbb → macOS)
                        Diagnostics.log(String(format: "nodeinfo: %@ (!%08x) position → %.6f, %.6f [MeshC]",
                                               node.displayName, evt.node_num, newLat, newLon))
                    }
                }
            } else if ownLocked, evt.has_latitude, evt.has_longitude {
                Diagnostics.log("nodeinfo: own node position IGNORED (manual lock)")
            }
            if evt.has_altitude, !ownLocked { node.altitude = evt.altitude }
            if evt.snr != 0 { node.snr = evt.snr }
            if evt.node_hops_away >= 0 { node.hopsAway = UInt32(evt.node_hops_away) }
            node.viaMqtt = evt.via_mqtt
            if evt.has_device_metrics {
                if evt.battery_level != UInt32.max { node.batteryLevel = evt.battery_level }
                if !evt.voltage.isNaN { node.voltage = evt.voltage }
                if !evt.channel_utilization.isNaN, evt.channel_utilization > 0 {
                    node.channelUtilization = evt.channel_utilization
                }
                if !evt.air_util_tx.isNaN, evt.air_util_tx > 0 { node.airUtilTx = evt.air_util_tx }
                if evt.has_uptime_seconds { node.uptimeSeconds = evt.uptime_seconds }
            }
            if evt.hw_model >= 0 { node.hwModelText = HardwareModelLabels.label(evt.hw_model) }
            // Диагностика: железо своей ноды (есть ли GPS-модуль) — однократно
            if evt.node_num == myNodeNum, !ownHwLogged, let hw = node.hwModelText {
                ownHwLogged = true
                Diagnostics.log("MeshSession: own node hw=\(hw) [MeshC]")
            }
            if evt.role >= 0 { node.roleText = Self.roleLabel(evt.role) }
            nodes[evt.node_num] = node
            nodeInfoCount += 1
            // База нод обновлена — проверить алерты (батарея / «не слышна»):
            // после коммита в карту, иначе evaluateNodeAlerts видит старую ноду
            evaluateNodeAlerts()
            // «Появилась»: первый NodeInfo ноды за все сессии (knownNodes
            // персистится). Во время дампа базы — молча (шторма уведомлений
            // нет; персист на config_complete); после — уведомление +
            // немедленный персист. Новые ноды уведомляются вне зависимости от
            // «только избранные» — новая нода ещё не может быть избранной
            if knownNodes.insert(evt.node_num).inserted {
                if configReady, alertsEnabled, notifyAboutNewNodes, evt.node_num != myNodeNum {
                    fireAlert(node: node, body: "Новая нода в сети")
                    persist()
                } else {
                    knownNodesDirty = true
                }
            }

        case MESHC_EVT_CHANNEL:
            let name = cString(48) { meshc_evt_channel_name(&evt, $0, 48) }
            var pskBuf = [UInt8](repeating: 0, count: 32)
            let pskLen = pskBuf.withUnsafeMutableBufferPointer {
                meshc_evt_psk(&evt, $0.baseAddress!, 32)
            }
            // Пустое имя primary-канала (индекс 0) — дефолтное имя прошивки
            // «LongFast» (паритет с Android MeshSession); остальные — «channel N»
            let channelName = name.isEmpty
                ? (evt.ch_index == 0 ? "LongFast" : "channel \(evt.ch_index)")
                : name
            channels[evt.ch_index] = ChannelInfo(index: evt.ch_index,
                                                 name: channelName,
                                                 uplinkEnabled: true,
                                                 roleRaw: evt.ch_role,
                                                 pskSize: pskLen,
                                                 psk: Data(pskBuf.prefix(pskLen)))
            Diagnostics.log("MeshSession: channel \(evt.ch_index) '\(name)' role=\(evt.ch_role) pskSize=\(pskLen) [MeshC]")

        case MESHC_EVT_CONFIG_COMPLETE:
            if evt.config_complete_id != wantConfigID {
                Diagnostics.log("MeshSession: config_complete_id=\(evt.config_complete_id) != ожидали \(wantConfigID) — возможно, дамп от предыдущего запроса")
            }
            Diagnostics.log("MeshSession: config_complete_id=\(evt.config_complete_id), ожидали \(wantConfigID), узлов=\(nodes.count), nodeInfo=\(nodeInfoCount), каналов=\(channels.count) [MeshC]")
            configReady = true
            endDumpWatchdog()
            if refreshingNodes {
                refreshingNodes = false
                statusText = "База узлов обновлена (\(nodes.count) узлов)"
            } else {
                statusText = "Готов к работе"
            }
            // Дамп завершён — персист одной записью: knownNodes (незнакомые
            // ноды) и снимок nodes (имена/позиции/lastHeard обновляются каждым
            // дампом; раньше persist шёл только если во время дампа были
            // новые ноды — тихая mesh-сеть не персистила позиции)
            knownNodesDirty = false
            persist()
            lastError = nil

        case MESHC_EVT_CONFIG:
            if evt.bluetooth_mode >= 0 {
                let fixedPin = evt.bluetooth_fixed_pin == UInt32.max ? 0 : evt.bluetooth_fixed_pin
                bluetoothInfo = RadioBluetoothInfo(modeRaw: evt.bluetooth_mode,
                                                   fixedPin: fixedPin,
                                                   enabled: true)
                pairingModeText = Self.pairingModeLabel(evt.bluetooth_mode)
                pairingIsOpen = (evt.bluetooth_mode == 2)
                deviceInfo.pairingModeText = pairingModeText
                deviceInfo.pairingIsOpen = pairingIsOpen
                Diagnostics.log("MeshSession: config bluetooth, mode=\(evt.bluetooth_mode) fixedPin=\(fixedPin) [MeshC]")
            }
            if evt.lora_region >= 0 || evt.lora_modem_preset >= 0 || evt.lora_hop_limit != UInt32.max {
                loraInfo = RadioLoraInfo(
                    regionRaw: max(0, evt.lora_region),
                    modemPresetRaw: max(0, evt.lora_modem_preset),
                    hopLimit: evt.lora_hop_limit == UInt32.max ? 0 : evt.lora_hop_limit,
                    usePreset: evt.lora_use_preset,
                    bandwidth: evt.lora_bandwidth,
                    spreadFactor: evt.lora_spread_factor,
                    codingRate: evt.lora_coding_rate,
                    frequencyOffset: evt.lora_frequency_offset.isNaN ? 0 : evt.lora_frequency_offset,
                    txEnabled: evt.lora_tx_enabled,
                    txPower: evt.lora_tx_power,
                    channelNum: evt.lora_channel_num,
                    overrideDutyCycle: evt.lora_override_duty_cycle,
                    sx126xRxBoostedGain: evt.lora_sx126x_rx_boosted_gain,
                    overrideFrequency: evt.lora_override_frequency.isNaN ? 0 : evt.lora_override_frequency,
                    ignoreMqtt: evt.lora_ignore_mqtt,
                    serialHalOnly: evt.lora_serial_hal_only,
                    transparentMode: evt.lora_transparent_mode,
                    paFanDisabled: evt.lora_pa_fan_disabled,
                    femLnaMode: evt.lora_fem_lna_mode,
                    ignoreIncoming: loraIgnoreIncoming(evt),
                    configOkToMqtt: evt.lora_config_ok_to_mqtt)
                Diagnostics.log("MeshSession: config lora, region=\(loraInfo?.regionRaw ?? -1) preset=\(loraInfo?.modemPresetRaw ?? -1) hopLimit=\(loraInfo?.hopLimit ?? 0) txPower=\(loraInfo?.txPower ?? 0) [MeshC]")
            }
            if evt.position_fixed >= 0 {
                positionFixed = (evt.position_fixed != 0)
                // Диагностика: включён ли fixed_position у рации (почему не
                // вещает позицию: нет GPS-источника и/или fixed_position
                // выключен)
                Diagnostics.log("MeshSession: config position, fixed=\(evt.position_fixed != 0) [MeshC]")
            }
            // PositionConfig из дампа — кэш позиционных настроек
            // (та же секция, что в ответе get_config{position}); fromDump —
            // дамп не снимает pending get (P3-хвост ревью 06)
            if evt.has_pos_config {
                applyPositionConfigResponse(evt, fromDump: true)
            }

        case MESHC_EVT_METADATA:
            let fw = cString(32) { meshc_evt_firmware_version(&evt, $0, 32) }
            if !fw.isEmpty {
                firmwareVersion = fw
                deviceInfo.firmwareVersion = fw
                Diagnostics.log("MeshSession: metadata, firmware=\(fw) [MeshC]")
            }

        case MESHC_EVT_MESH_PACKET:
            handlePacketEvent(evt)

        default:
            break // logRecord, queueStatus и пр. — не для MVP
        }
    }

    /// Кэш даунсемплинга heard-events: нода → ts последнего записанного
    /// события (сек). ≤1 события на ноду за ChatStore.heardEventIntervalSec —
    /// плотный эфир (250+ нод) не засорит таблицу node_heard_events.
    private var lastHeardEventSec: [UInt32: Int64] = [:]

    /// Записать heard-событие (время ↔ активность ноды, v5); даунсемплинг
    /// по кэшу. Вызывается из handlePacketEvent (main actor — thread-safe).
    private func recordHeardEvent(_ nodeNum: UInt32,
                                  nowSec: Int64 = Int64(Date().timeIntervalSince1970)) {
        let last = lastHeardEventSec[nodeNum] ?? 0
        if nowSec - last < ChatStore.heardEventIntervalSec { return }
        lastHeardEventSec[nodeNum] = nowSec
        store.addHeardEvent(nodeNum: nodeNum, tsSec: nowSec)
    }

    /// Heard-события ноды (0.15.0 §2 — UI «активность нод»): свежие первыми.
    /// Чтение из стора (queue.sync — как load в init; таблица мала: даунсемплинг
    /// ≤1/10 мин на ноду, ретенция 30 дней)
    public func heardEvents(nodeNum: UInt32, limit: Int = 100) -> [ChatStore.HeardEvent] {
        store.heardEvents(nodeNum: nodeNum, limit: limit)
    }

    /// Сэмплы телеметрии ноды (0.15.0 §4 — UI «Тренды»): свежие первыми
    /// (telemetry_samples, ретенция 500/нода)
    public func telemetrySamples(nodeNum: UInt32, limit: Int = 500) -> [ChatStore.TelemetrySample] {
        store.telemetrySamples(nodeNum: nodeNum, limit: limit)
    }

    private func handlePacketEvent(_ evt: MeshcFromRadioEvent) {
        // S3: любой входящий пакет обновляет lastHeard известной ноды —
        // индикаторы «в эфире»/«слышу за час» и алерт «не слышна N часов»
        // перестают врать для нод, которые только пишут текст (раньше
        // lastHeard фиксировался лишь на дампе конфигурации). Ноды вне базы
        // не создаём: источник сущности нод — node_info (дамп/NODEINFO_APP).
        if evt.pkt_from != myNodeNum, var node = nodes[evt.pkt_from] {
            node.lastHeard = Date()
            nodes[evt.pkt_from] = node
            // heard-event (v5): время ↔ активность видимых нод —
            // даунсемплинг ≤1 на ноду за 10 мин (кэш выше)
            recordHeardEvent(evt.pkt_from)
        }
        switch evt.pkt_portnum {
        case UInt32(MESHC_PORT_TEXT_MESSAGE):
            guard evt.pkt_from != myNodeNum else { return }
            guard let payload = evt.pkt_payload else { return }
            let payloadData = Data(bytes: payload, count: evt.pkt_payload_len)
            guard let text = String(data: payloadData, encoding: .utf8) else { return }
            let convKey = evt.pkt_to == MESHC_BROADCAST_ADDR
                ? "chan:\(Int32(truncatingIfNeeded: evt.pkt_channel))"
                : "node:\(evt.pkt_from)"
            // Tapback-реакция: Data.emoji != 0 + reply_id != 0 (формат web/Android)
            if evt.pkt_emoji_flag != 0, evt.pkt_reply_id != 0 {
                addReaction(convKey: convKey, targetPacketID: evt.pkt_reply_id,
                            Reaction(emoji: text, fromNode: evt.pkt_from,
                                     packetID: evt.pkt_id, date: Date(), status: .delivered))
                Diagnostics.log("reaction: received \(text) from \(evt.pkt_from) → target \(evt.pkt_reply_id) (\(convKey))")
                return // реакции не считаем непрочитанными
            }
            let msg = ChatMessage(packetID: evt.pkt_id,
                                  fromNode: evt.pkt_from,
                                  text: text,
                                  date: Date(),
                                  isIncoming: true,
                                  status: .delivered,
                                  channelIndex: Int32(truncatingIfNeeded: evt.pkt_channel),
                                  replyID: evt.pkt_reply_id != 0 ? evt.pkt_reply_id : nil)
            if evt.pkt_to == MESHC_BROADCAST_ADDR {
                appendChannelMessage(msg, channel: Int32(truncatingIfNeeded: evt.pkt_channel))
            } else {
                appendMessage(msg, to: evt.pkt_from)
            }
            // Непрочитанные: считаем, если разговор не открыт в правой панели
            if !isConversationOpen(convKey) {
                unreadCounts[convKey, default: 0] += 1
                Diagnostics.log("unread: \(convKey) → \(unreadCounts[convKey] ?? 0)")
            }
            // Уведомление: разговор не открыт либо приложение не в фокусе;
            // muted/ignored-ноды не уведомляют (сообщения в истории остаются)
            if (!isConversationOpen(convKey) || !NSApp.isActive),
               !ignoredNodes.contains(msg.fromNode),
               !mutedNodes.contains(msg.fromNode),
               // Заглушённые каналы не уведомляют (порт mutedNodes для
               // групповых чатов): сообщения и непрочитанные остаются
               !(evt.pkt_to == MESHC_BROADCAST_ADDR
                 && mutedChannels.contains(Int32(truncatingIfNeeded: evt.pkt_channel))) {
                let senderName = nodes[msg.fromNode]?.displayName
                    ?? String(format: "!%08x", msg.fromNode)
                let target: ChatSelection = evt.pkt_to == MESHC_BROADCAST_ADDR
                    ? .channel(Int32(truncatingIfNeeded: evt.pkt_channel))
                    : .node(evt.pkt_from)
                Notifier.shared.notifyIncoming(senderName: senderName, text: text,
                                               selection: target,
                                               totalUnread: unreadCounts.values.reduce(0, +))
                Diagnostics.log("notify: \(senderName) → \(convKey)")
            }

        case UInt32(MESHC_PORT_ROUTING):
            let requestID = evt.pkt_request_id
            let errorReason = evt.routing_error >= 0 ? Int(evt.routing_error) : nil
            // Доставка моей реакции
            if let reactionInfo = reactionPackets[requestID] {
                reactionPackets.removeValue(forKey: requestID)
                cancelAckTimeout(requestID)   // 0.15.0: ACK/NAK гасит таймаут реакции
                let status: MessageStatus = (errorReason != nil && errorReason != 0) ? .failed : .delivered
                updateReactionStatus(convKey: reactionInfo.convKey,
                                     targetPacketID: reactionInfo.targetID,
                                     packetID: requestID, status: status)
                Diagnostics.log("reaction: \(status == .failed ? "NAK" : "ACK") для пакета \(requestID)")
                return
            }
            // Операция над нодой: NAK → откат оптимистичного состояния, ACK → commit
            if let op = nodeOps[requestID] {
                nodeOps.removeValue(forKey: requestID)
                if let errorReason, errorReason != 0 {
                    rollbackNodeOp(op.kind, op.nodeNum)
                    lastError = "Рация отклонила операцию над нодой \(String(format: "!%08x", op.nodeNum)): \(routingErrorText(errorReason))"
                    statusText = "Ошибка операции"
                    Diagnostics.log("nodeop NAK: \(op.kind.label) \(op.nodeNum): \(routingErrorText(errorReason))")
                } else {
                    Diagnostics.log("nodeop ACK: \(op.kind.label) \(op.nodeNum)")
                    commitNodeOpOnAck(op.kind, op.nodeNum)
                }
                return
            }
            if let adminDesc = adminRequests[requestID] {
                adminRequests.removeValue(forKey: requestID)
                // Конфиги модулей: свой текст статуса (рация перезагружается
                // после установки — не «Канал сохранён»)
                if let ms = pendingModuleSet, requestID == ms.packetID {
                    pendingModuleSet = nil
                    moduleSetTimeoutCancel?()
                    moduleSetTimeoutCancel = nil
                    moduleConfigBusy = false
                    if let errorReason, errorReason != 0 {
                        Diagnostics.log("admin NAK (\(ms.kind.label)): \(routingErrorText(errorReason)) [MeshC]")
                        lastError = "Рация отклонила \(ms.kind.label): \(routingErrorText(errorReason))"
                        statusText = "Ошибка сохранения: \(ms.kind.label)"
                    } else {
                        Diagnostics.log("admin ACK (\(ms.kind.label)) [MeshC]")
                        statusText = "\(ms.kind.label): сохранено — рация скоро перезагрузится"
                        scheduleModuleSetRefresh(ms.kind)
                    }
                    return
                }
                // Быстрые сообщения: свой текст статуса (не «Канал сохранён»)
                if requestID == pendingCannedSet {
                    pendingCannedSet = nil
                    cannedSetTimeoutCancel?()
                    cannedSetTimeoutCancel = nil
                    cannedMessagesBusy = false
                    if let errorReason, errorReason != 0 {
                        Diagnostics.log("admin NAK (быстрые сообщения): \(routingErrorText(errorReason)) [MeshC]")
                        lastError = "Рация отклонила быстрые сообщения: \(routingErrorText(errorReason))"
                        statusText = "Ошибка сохранения быстрых сообщений"
                    } else {
                        Diagnostics.log("admin ACK (быстрые сообщения) [MeshC]")
                        statusText = "Быстрые сообщения сохранены"
                    }
                    return
                }
                if let errorReason, errorReason != 0 {
                    Diagnostics.log("admin NAK (\(adminDesc)): \(routingErrorText(errorReason)) [MeshC]")
                    lastError = "Рация отклонила настройку (\(adminDesc)): \(routingErrorText(errorReason))"
                    statusText = "Ошибка сохранения канала"
                } else {
                    Diagnostics.log("admin ACK (\(adminDesc)) [MeshC]")
                    statusText = "Канал сохранён"
                }
                return
            }

            // Уровень приёма: ACK/NAK на ping-запрос. Ответ ноды — измерение
            // уровня приёма её пакета нашим радио (rx_snr/rx_rssi заполняет
            // прошивка при приёме «для отображения»)
            if let rxNode = pendingRxLevels[requestID] {
                // Implicit ACK от своей же рации (прошивка услышала ретрансляцию
                // нашего пакета — пакет распространяется по mesh; from = наша
                // нода или 0). Это НЕ ответ цели: ждём настоящий ACK/позицию от
                // ноды — pending и таймаут НЕ снимаем (та же семантика, что у
                // traceroute: «ACK — pending не снимаем»). Отмечаем распространение
                // для диагностики таймаута
                if (errorReason == nil || errorReason == 0),
                   evt.pkt_from == 0 || (myNodeNum != 0 && evt.pkt_from == myNodeNum) {
                    rxLevelPropagationSeen.insert(rxNode)
                    Diagnostics.log("rx-level: implicit ACK от своей рации (пакет \(requestID), from=!\(String(format: "%08x", evt.pkt_from))) — пакет распространяется, ждём ответ цели [MeshC]")
                    return
                }
                pendingRxLevels.removeValue(forKey: requestID)
                rxLevelTimeoutTasks[rxNode]?.cancel()
                rxLevelTimeoutTasks[rxNode] = nil
                if let errorReason, errorReason != 0 {
                    if evt.pkt_from == rxNode {
                        // NAK от самой ноды (например, NO_RESPONSE — «нет
                        // сервиса отвечать»): ноду УСЛЫШАЛИ — её ответ и есть
                        // измерение; для запроса уровня приёма это не ошибка
                        recordRxLevel(evt, node: rxNode)
                        Diagnostics.log("rx-level: NAK от ноды \(String(format: "!%08x", rxNode)) (\(routingErrorText(errorReason))) — уровень записан [MeshC]")
                    } else {
                        // NAK от нашей рации/ретранслятора — ноду не слышали
                        let text = routingErrorText(errorReason)
                        if var nodeObj = nodes[rxNode] {
                            nodeObj.rxLevelError = text
                            nodeObj.rxLevelPending = false
                            nodes[rxNode] = nodeObj
                        }
                        statusText = "Уровень приёма не измерен: \(text)"
                        Diagnostics.log("rx-level: NAK \(String(format: "!%08x", evt.pkt_from)) для пакета \(requestID): \(text) [MeshC]")
                    }
                } else if evt.pkt_from == rxNode {
                    // ACK от ноды-получателя — запрос доставлен, уровень
                    // измерен нашим радио при приёме ACK
                    recordRxLevel(evt, node: rxNode)
                } else {
                    Diagnostics.log("rx-level: ACK пакета \(requestID) от \(String(format: "!%08x", evt.pkt_from)) (не цель запроса) — уровень не записан [MeshC]")
                }
                return
            }

            // Трассировка: NAK на traceroute-запрос — причина в панель ноды
            if let trNode = pendingTraceroutes[requestID] {
                if let errorReason, errorReason != 0 {
                    // NAK — маршрут не построен; pending/таймаут снимаем
                    pendingTraceroutes.removeValue(forKey: requestID)
                    tracerouteTimeoutTasks[trNode]?.cancel()
                    tracerouteTimeoutTasks[trNode] = nil
                    // NAK детерминирован (rate limit/no route/…) — авто-повтор
                    // бессмысленен
                    tracerouteAttempts.removeValue(forKey: trNode)
                    let text = routingErrorText(errorReason)
                    if var nodeObj = nodes[trNode] {
                        nodeObj.tracerouteError = text
                        nodeObj.traceroutePending = false
                        nodes[trNode] = nodeObj
                    }
                    statusText = "Маршрут не построен: \(text)"
                    Diagnostics.log("traceroute NAK для пакета \(requestID) от \(String(format: "!%08x", evt.pkt_from)): \(text) [MeshC]")
                    // NAK — детерминированный отказ: уведомляем (могли
                    // переключиться из окна приложения)
                    let nodeName = nodes[trNode]?.displayName ?? String(format: "!%08x", trNode)
                    Notifier.shared.notifyTraceroute(nodeName: nodeName,
                                                     body: "Маршрут не построен: \(text)",
                                                     nodeNum: trNode)
                } else {
                    // ACK — запрос доставлен, но RouteDiscovery ещё не пришёл:
                    // pending и таймаут НЕ снимаем (маршрут может прийти позже)
                    Diagnostics.log("MeshSession: traceroute ACK для пакета \(requestID) (цель \(String(format: "!%08x", trNode)), от \(String(format: "!%08x", evt.pkt_from))), ждём RouteDiscovery [MeshC]")
                }
                return
            }
            Diagnostics.log("MeshSession: routing без трекинга: requestID=\(requestID), ошибка=\(errorReason.map(String.init) ?? "nil"), from=\(String(format: "!%08x", evt.pkt_from)) [MeshC]")
            guard let nodeNum = pendingAcks[requestID] else { return }
            if let errorReason, errorReason != 0 {
                let isRemote = evt.pkt_from != myNodeNum
                let source = evt.pkt_from == myNodeNum ? "ЛОКАЛЬНЫЙ (наша рация)" :
                             (evt.pkt_from == nodeNum ? "УДАЛЁННЫЙ (нода-получатель)" : "unknown")
                Diagnostics.log("routing NAK для пакета \(requestID): \(routingErrorText(errorReason)), источник: \(source), from=\(evt.pkt_from) [MeshC]")
                let note: String
                if isRemote, errorReason == 6 {
                    note = "получатель отклонил: канал/ключ не совпадают"
                } else {
                    note = routingErrorText(errorReason)
                }
                updateMessageStatus(requestID, to: nodeNum, status: .failed, note: note)
            } else {
                Diagnostics.log("routing ACK для пакета \(requestID) [MeshC]")
                updateMessageStatus(requestID, to: nodeNum, status: .delivered)
            }
            pendingAcks.removeValue(forKey: requestID)
            cancelAckTimeout(requestID)

        case UInt32(MESHC_PORT_POSITION_APP):
            if evt.pkt_from == myNodeNum, myNodeNum != 0, manualPosition == nil,
               evt.has_pos_payload, var myNode = nodes[myNodeNum] {
                let newLat = Double(evt.pos_latitude_i) / 1e7
                let newLon = Double(evt.pos_longitude_i) / 1e7
                myNode.lastHeard = Date() // ноду услышали — даже без GPS-фикса
                if newLat == 0 && newLon == 0 {
                    // (0,0) = GPS без фикса — координаты не затираем
                    Diagnostics.log("position: own node POSITION_APP (0,0) — без фикса, координаты не обновляю [MeshC]")
                } else {
                    myNode.latitude = newLat
                    myNode.longitude = newLon
                    if evt.has_pos_altitude { myNode.altitude = evt.pos_altitude }
                    Diagnostics.log(String(format: "position: own node updated from POSITION_APP → %.6f, %.6f [MeshC]",
                                           newLat, newLon))
                }
                nodes[myNodeNum] = myNode
            } else if evt.pkt_from != myNodeNum {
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
                if let packetID = pendingRxLevels.first(where: {
                    $0.value == evt.pkt_from &&
                    ($0.key == evt.pkt_request_id || $0.key == evt.pkt_reply_id)
                })?.key {
                    pendingRxLevels.removeValue(forKey: packetID)
                    rxLevelTimeoutTasks[evt.pkt_from]?.cancel()
                    rxLevelTimeoutTasks[evt.pkt_from] = nil
                    recordRxLevel(evt, node: evt.pkt_from)
                    appendPositionMessage(evt, suppressChat: true)
                    Diagnostics.log("rx-level: получен ответ-позиция на пакет \(packetID) от \(String(format: "!%08x", evt.pkt_from)) — уровень записан, в чат не добавлен [MeshC]")
                } else if evt.pkt_want_response {
                    // Входящий ping-запрос уровня приёма (другая нода пингует
                    // нас): позиция в пакете — позиция просящей стороны
                    appendPositionMessage(evt, suppressChat: true)
                    Diagnostics.log("rx-level: входящий ping-запрос от \(String(format: "!%08x", evt.pkt_from)) — позиция ноды обновлена, в чат не добавлен [MeshC]")
                } else {
                    // Входящая геопозиция другой ноды — сообщение в чат
                    // (личный чат с отправителем или канал)
                    appendPositionMessage(evt)
                }
            }

        case UInt32(MESHC_PORT_TELEMETRY):
            applyTelemetryPacket(evt)

        case UInt32(MESHC_PORT_TRACEROUTE):
            applyTracerouteResponse(evt)

        case UInt32(MESHC_PORT_NODEINFO):
            applyNodeInfoPacket(evt)

        case UInt32(MESHC_PORT_ADMIN):
            Diagnostics.log("admin response: \(evt.pkt_payload_len) bytes [MeshC]")
            // Защитный гейт (ревью P1.3): admin-payload-ответы (поля 11/8/6)
            // применяем только от своей рации (pkt_from == myNodeNum; 0 —
            // прошивка без номера узла). AdminMessage маршрутизируется по
            // mesh: чужая нода может прислать такой пакет — применение
            // отравило бы кэш, а последующий copy-modify-send записал бы
            // отравленную секцию на рацию.
            if evt.pkt_from == myNodeNum || evt.pkt_from == 0 {
                // AdminMessage{get_canned_message_module_messages_response=11}:
                // строка быстрых сообщений через '|'
                if evt.has_canned_messages {
                    applyCannedMessagesResponse(evt)
                }
                // AdminMessage{get_module_config_response=8}: секция модуля
                if evt.mc_present {
                    applyModuleConfigResponse(evt)
                }
                // AdminMessage{get_config_response=6}: секция position
                if evt.has_pos_config {
                    applyPositionConfigResponse(evt)
                }
            } else {
                Diagnostics.log("MeshSession: admin-ответ от ноды \(evt.pkt_from) проигнорирован (ожидали \(myNodeNum)) [MeshC]")
            }

        default:
            if evt.pkt_portnum != 0 {
                Diagnostics.log("MeshSession: необработанный portnum \(evt.pkt_portnum) (\(evt.pkt_payload_len) bytes) [MeshC]")
            }
            break // прочие portnum (waypoint/audio/...) — пока не обрабатываются
        }
    }

    /// Входящий NODEINFO_APP mesh-пакет (portnum 4): payload — User владельца
    /// ноды-отправителя. Прошивка (NodeInfoModule) рассылает его периодически
    /// (node_info_broadcast_secs), в ответ на запрос и при push изменения
    /// профиля; вне дампа конфигурации FromRadio.node_info не отправляется
    /// (PhoneAPI), поэтому этот пакет — единственный источник рантайм-данных
    /// нод (находка S3). Обновление имени/ID/железа/роли ноды pkt_from +
    /// lastHeard; новая нода — создание записи и та же логика knownNodes,
    /// что и в пути дампа (алерт «Новая нода в сети»). Доверие pkt_from —
    /// то же, что у TEXT_MESSAGE: поле заполняет прошивка по ключу отправителя.
    private func applyNodeInfoPacket(_ event: MeshcFromRadioEvent) {
        var evt = event // изменяемая копия для C-аксессоров
        guard evt.has_nodeinfo_user else {
            // Битый User-payload: прошивка такие в телефон не доставляет
            // (phonePayloadIsDecodable), но защита на месте — не применяем
            Diagnostics.log("nodeinfo-packet: User не декодирован от \(evt.pkt_from) — пропускаю [MeshC]")
            return
        }
        guard evt.pkt_from != 0 else { return } // прошивка без номера узла — не привязать
        let nodeNum = evt.pkt_from
        let existed = nodes[nodeNum] != nil
        var node = nodes[nodeNum] ?? MeshNode(num: nodeNum, longName: "", shortName: "",
                                              userID: String(format: "!%08x", nodeNum),
                                              lastHeard: nil)
        let longName = cString(64) { meshc_evt_long_name(&evt, $0, 64) }
        let shortName = cString(16) { meshc_evt_short_name(&evt, $0, 16) }
        let userID = cString(40) { meshc_evt_user_id(&evt, $0, 40) }
        var changed = false
        if !longName.isEmpty, node.longName != longName {
            node.longName = longName
            changed = true
        }
        if !shortName.isEmpty, node.shortName != shortName {
            node.shortName = shortName
            changed = true
        }
        if !userID.isEmpty, node.userID != userID {
            node.userID = userID
            changed = true
        }
        if evt.hw_model >= 0 { node.hwModelText = HardwareModelLabels.label(evt.hw_model) }
        if evt.role >= 0 { node.roleText = Self.roleLabel(evt.role) }
        node.lastHeard = Date()
        nodes[nodeNum] = node
        if !existed {
            Diagnostics.log(String(format: "nodeinfo-packet: новая нода %@ (!%08x) — %@ [MeshC]",
                                   node.displayName, nodeNum, node.userID))
        } else if changed {
            Diagnostics.log(String(format: "nodeinfo-packet: %@ (!%08x) — %@/%@ [MeshC]",
                                   node.displayName, nodeNum, node.longName, node.shortName))
        }
        // «Появилась»: первая встреча ноды за все сессии — та же логика, что
        // в пути дампа node_info (knownNodes персистится; уведомление — после
        // config_ready, если включено; во время дампа — молча)
        if knownNodes.insert(nodeNum).inserted {
            if configReady, alertsEnabled, notifyAboutNewNodes, nodeNum != myNodeNum {
                fireAlert(node: node, body: "Новая нода в сети")
                persist()
            } else {
                knownNodesDirty = true
            }
        }
    }

    /// Входящий POSITION_APP от другой ноды → сообщение геопозиции в чат:
    /// личное сообщение — личный чат с отправителем, broadcast — чат
    /// канала. Позиция отправителя обновляется ВСЕГДА (карта, расстояния —
    /// broadcast-позиции нод основной источник координат mesh, как в
    /// официальном клиенте). Сообщения: личные — всегда; рассылки каналов —
    /// только при включённой настройке showChannelPositions (по умолчанию
    /// выключено — авто-рассылки прошивки не заспамляют чаты каналов).
    /// Дедупликация: та же нода с теми же координатами в течение 5 минут
    /// пропускается — дублирующая доставка (MQTT+LoRa) не спамят чат.
    /// (0,0) = GPS без фикса — пропускается (единая проверка hasValidPosition)
    /// Входящая геопозиция. suppressChat — позиция-ответ на ping-запрос
    /// уровня приёма: позиция ноды обновляется (как всегда), но сообщение в
    /// чат не добавляется, непрочитанные/уведомления не начисляются и
    /// дедуп-трекер не пишется (последующая штатная рассылка той же позиции
    /// покажется в чате как обычное сообщение)
    private func appendPositionMessage(_ evt: MeshcFromRadioEvent, suppressChat: Bool = false) {
        guard evt.has_pos_payload else { return }
        let lat = Double(evt.pos_latitude_i) / 1e7
        let lon = Double(evt.pos_longitude_i) / 1e7
        guard !(lat == 0 && lon == 0) else { return }
        let isBroadcast = evt.pkt_to == MESHC_BROADCAST_ADDR

        // Позиция отправителя — всегда (независимо от настройки показа
        // сообщений): нода уже есть в базе (источник имени — node_info)
        if var node = nodes[evt.pkt_from] {
            node.latitude = lat
            node.longitude = lon
            if evt.has_pos_altitude { node.altitude = evt.pos_altitude }
            node.lastHeard = Date()
            nodes[evt.pkt_from] = node
        }

        // Позиция-ответ ping-запроса: позиция обновлена — в чат не идём
        if suppressChat {
            Diagnostics.log("position: ответ-позиция ping-запроса от \(evt.pkt_from) → позиция ноды обновлена, в чат не добавляется [MeshC]")
            return
        }

        // Рассылки каналов: сообщение — только при включённой настройке
        if isBroadcast && !showChannelPositions {
            Diagnostics.log("position: broadcast от \(evt.pkt_from) → позиция ноды обновлена, сообщение скрыто (настройка)")
            return
        }
        if let last = lastPositionMessages[evt.pkt_from],
           last.0 == evt.pos_latitude_i, last.1 == evt.pos_longitude_i,
           Date().timeIntervalSince(last.2) < 300 {
            Diagnostics.log("position: дубликат от \(evt.pkt_from) пропущен (дедуп 5 мин)")
            return
        }
        lastPositionMessages[evt.pkt_from] = (evt.pos_latitude_i, evt.pos_longitude_i, Date())
        let alt = evt.has_pos_altitude ? evt.pos_altitude : nil
        let msg = ChatMessage(packetID: evt.pkt_id,
                              fromNode: evt.pkt_from,
                              text: Self.locationText(lat: lat, lon: lon, alt: alt),
                              date: Date(),
                              isIncoming: true,
                              status: .delivered,
                              channelIndex: Int32(truncatingIfNeeded: evt.pkt_channel),
                              latitude: lat,
                              longitude: lon,
                              altitude: alt)
        let convKey = evt.pkt_to == MESHC_BROADCAST_ADDR
            ? "chan:\(Int32(truncatingIfNeeded: evt.pkt_channel))"
            : "node:\(evt.pkt_from)"
        if evt.pkt_to == MESHC_BROADCAST_ADDR {
            appendChannelMessage(msg, channel: Int32(truncatingIfNeeded: evt.pkt_channel))
        } else {
            appendMessage(msg, to: evt.pkt_from)
        }
        Diagnostics.log("position: сообщение от \(evt.pkt_from) → \(convKey) (\(msg.text)) [MeshC]")
        // Непрочитанные: считаем, если разговор не открыт
        if !isConversationOpen(convKey) {
            unreadCounts[convKey, default: 0] += 1
            Diagnostics.log("unread: \(convKey) → \(unreadCounts[convKey] ?? 0)")
        }
        // Уведомление: разговор не открыт либо приложение не в фокусе;
        // muted/ignored-ноды не уведомляют (сообщения в истории остаются)
        if (!isConversationOpen(convKey) || !NSApp.isActive),
           !ignoredNodes.contains(msg.fromNode),
           !mutedNodes.contains(msg.fromNode),
           // Заглушённые каналы не уведомляют (позиционные рассылки
           // каналов — те же правила, что у текстовых сообщений)
           !(evt.pkt_to == MESHC_BROADCAST_ADDR
             && mutedChannels.contains(Int32(truncatingIfNeeded: evt.pkt_channel))) {
            let senderName = nodes[msg.fromNode]?.displayName
                ?? String(format: "!%08x", msg.fromNode)
            let target: ChatSelection = evt.pkt_to == MESHC_BROADCAST_ADDR
                ? .channel(Int32(truncatingIfNeeded: evt.pkt_channel))
                : .node(evt.pkt_from)
            Notifier.shared.notifyIncoming(senderName: senderName, text: msg.text,
                                           selection: target,
                                           totalUnread: unreadCounts.values.reduce(0, +))
            Diagnostics.log("notify: \(senderName) → \(convKey) (позиция)")
        }
    }

    /// TELEMETRY_APP-пакет: слияние метрик ноды. Вариант DeviceMetrics
    /// пишет общие поля MeshNode (батарея/напряжение/загрузка канала/
    /// эфирное время/аптайм), EnvironmentMetrics и PowerMetrics —
    /// в NodeTelemetry + время последнего пакета.
    private func applyTelemetryPacket(_ evt: MeshcFromRadioEvent) {
        guard evt.has_tel_payload else { return }
        let nodeNum = evt.pkt_from
        var node = nodes[nodeNum] ?? MeshNode(num: nodeNum, longName: "", shortName: "",
                                              userID: String(format: "!%08x", nodeNum), lastHeard: nil)
        var tel = node.telemetry ?? NodeTelemetry()
        tel.updatedAt = Date()
        switch evt.tel_kind {
        case Int32(MESHC_TEL_DEVICE):
            if evt.has_device_metrics {
                if evt.battery_level != UInt32.max { node.batteryLevel = evt.battery_level }
                if !evt.voltage.isNaN { node.voltage = evt.voltage }
                if !evt.channel_utilization.isNaN, evt.channel_utilization > 0 {
                    node.channelUtilization = evt.channel_utilization
                }
                if !evt.air_util_tx.isNaN, evt.air_util_tx > 0 { node.airUtilTx = evt.air_util_tx }
            }
            if evt.has_uptime_seconds { node.uptimeSeconds = evt.uptime_seconds }
        case Int32(MESHC_TEL_ENVIRONMENT):
            if evt.has_tel_temperature { tel.temperature = evt.tel_temperature }
            if evt.has_tel_humidity { tel.humidity = evt.tel_humidity }
            if evt.has_tel_pressure { tel.pressure = evt.tel_pressure }
            if evt.has_tel_gas_resistance { tel.gasResistance = evt.tel_gas_resistance }
            if evt.has_tel_env_voltage { tel.envVoltage = evt.tel_env_voltage }
            if evt.has_tel_current { tel.current = evt.tel_current }
            if evt.has_tel_iaq { tel.iaq = evt.tel_iaq }
        case Int32(MESHC_TEL_POWER):
            if !evt.tel_ch1_voltage.isNaN { tel.ch1Voltage = evt.tel_ch1_voltage }
            if !evt.tel_ch1_current.isNaN { tel.ch1Current = evt.tel_ch1_current }
            if !evt.tel_ch2_voltage.isNaN { tel.ch2Voltage = evt.tel_ch2_voltage }
            if !evt.tel_ch2_current.isNaN { tel.ch2Current = evt.tel_ch2_current }
            if !evt.tel_ch3_voltage.isNaN { tel.ch3Voltage = evt.tel_ch3_voltage }
            if !evt.tel_ch3_current.isNaN { tel.ch3Current = evt.tel_ch3_current }
        default:
            break
        }
        node.telemetry = tel
        nodes[nodeNum] = node
        // Персист телеметрии (0.13.0 §5): образец на пакет — для графиков/
        // трендов (telemetry_samples, user_version=3); ретенция per-node
        persistTelemetrySample(evt, nodeNum: nodeNum)
        // Телеметрия смержена и закоммичена — проверить алерты батареи
        evaluateNodeAlerts()
        Diagnostics.log(String(format: "telemetry: %@ kind=%d [MeshC]",
                               String(format: "!%08x", nodeNum), evt.tel_kind))
    }

    /// Пакет телеметрии → образец ChatStore (0.13.0 §5). ts: tel_time
    /// пакета или время приёма; поля — только переданные в пакете.
    private func persistTelemetrySample(_ evt: MeshcFromRadioEvent, nodeNum: UInt32) {
        var s = ChatStore.TelemetrySample(
            nodeNum: nodeNum,
            ts: evt.tel_time != 0 ? evt.tel_time : UInt32(Date().timeIntervalSince1970),
            kind: evt.tel_kind)
        if evt.has_device_metrics {
            if evt.battery_level != UInt32.max { s.battery = evt.battery_level }
            if !evt.voltage.isNaN { s.voltage = Double(evt.voltage) }
            if !evt.channel_utilization.isNaN { s.channelUtilization = Double(evt.channel_utilization) }
            if !evt.air_util_tx.isNaN { s.airUtilTx = Double(evt.air_util_tx) }
        }
        if evt.has_uptime_seconds { s.uptimeSeconds = evt.uptime_seconds }
        if evt.has_tel_temperature { s.temperature = Double(evt.tel_temperature) }
        if evt.has_tel_humidity { s.humidity = Double(evt.tel_humidity) }
        if evt.has_tel_pressure { s.pressure = Double(evt.tel_pressure) }
        if evt.has_tel_gas_resistance { s.gasResistance = Double(evt.tel_gas_resistance) }
        if evt.has_tel_env_voltage { s.envVoltage = Double(evt.tel_env_voltage) }
        if evt.has_tel_current { s.current = Double(evt.tel_current) }
        if evt.has_tel_iaq { s.iaq = evt.tel_iaq }
        if !evt.tel_ch1_voltage.isNaN { s.ch1Voltage = Double(evt.tel_ch1_voltage) }
        if !evt.tel_ch1_current.isNaN { s.ch1Current = Double(evt.tel_ch1_current) }
        if !evt.tel_ch2_voltage.isNaN { s.ch2Voltage = Double(evt.tel_ch2_voltage) }
        if !evt.tel_ch2_current.isNaN { s.ch2Current = Double(evt.tel_ch2_current) }
        if !evt.tel_ch3_voltage.isNaN { s.ch3Voltage = Double(evt.tel_ch3_voltage) }
        if !evt.tel_ch3_current.isNaN { s.ch3Current = Double(evt.tel_ch3_current) }
        store.addTelemetrySample(s)
    }

    /// Глобальный поиск по всем чатам и каналам (0.13.0 §4): перенаправление
    /// в ChatStore (FTS5; без FTS5 — LIKE). UI: поле поиска sidebar.
    public func searchMessages(_ query: String, limit: Int = 50) -> [ChatStore.SearchHit] {
        store.search(query, limit: limit)
    }

    /// Таймаут traceroute масштабируется размером сети: база 30 с (малая
    /// сеть) + 0.25 с на ноду, максимум 90 с — 145 нод → 66 с, 250+ нод →
    /// 90 с вместо прежних 30 с (в большой сети многоhop-маршрут ищется
    /// дольше: ретраи, длинный путь).
    public static func tracerouteTimeoutSeconds(nodeCount: Int) -> Int {
        min(90, max(30, Int((30.0 + Double(nodeCount) * 0.25).rounded())))
    }

    /// Текущий таймаут traceroute для нашей базы узлов (секунды)
    public var tracerouteTimeoutSeconds: Int {
        Self.tracerouteTimeoutSeconds(nodeCount: nodes.count)
    }

    /// Подсказка свежести цели трассировки: nil — нода в эфире (или не
    /// известна), иначе текст вида «нода не слышала 1 ч 20 мин — маршрут
    /// может не построиться». Показывается в панели ноды до и во время
    /// запроса; в статус-строке — короткая форма.
    public func tracerouteStaleWarning(for nodeNum: UInt32, now: Date = Date()) -> String? {
        guard let node = nodes[nodeNum], node.isStaleHeard(now: now) else { return nil }
        guard let age = node.lastHeardAgeText(now: now) else {
            return "нода никогда не слышала — маршрут может не построиться"
        }
        return "нода не слышала \(age) — маршрут может не построиться"
    }

    /// Запрос маршрута до ноды через mesh (TRACEROUTE_APP): рация/нода
    /// ответит пакетом RouteDiscovery — маршрут сохранится в ноде и
    /// покажется в панели информации. Таймаут ожидания масштабируется
    /// размером сети (см. tracerouteTimeoutSeconds): в большой сети
    /// многоhop-ответ с ретраями идёт дольше. Если цель давно не слышна —
    /// предупреждаем до/во время запроса (см. tracerouteStaleWarning).
    /// При таймауте — авто-повтор (до tracerouteMaxAttempts попыток).
    public func sendTraceroute(to nodeNum: UInt32) {
        guard state == .connected else {
            lastError = "Traceroute: нет подключения к рации"
            return
        }
        // S9: прошивка лимитирует traceroute раз в 30 с (PhoneAPI.cpp);
        // второй запрос внутри окна получил бы NAK RATE_LIMIT_EXCEEDED=38.
        // Не ставим в очередь (интерактивный запрос со своим pending-состоянием
        // и таймаутами) — показываем, когда рация примет следующий.
        let remaining = rateGate.remaining(UInt32(MESHC_PORT_TRACEROUTE))
        guard remaining <= 0 else {
            let secs = Int(ceil(remaining))
            statusText = "Трассировка: рация примет новый запрос через ~\(secs) с (лимит 30 с)"
            Diagnostics.log("rate-limit: traceroute отклонён — окно через \(secs) с [MeshC]")
            return
        }
        tracerouteAttempts[nodeNum] = 1
        dispatchTraceroute(nodeNum, attempt: 1)
    }

    /// Одна отправка traceroute-запроса (в т.ч. авто-повтор по таймауту)
    private func dispatchTraceroute(_ nodeNum: UInt32, attempt: Int) {
        let channel = sendChannelFor(nodeNum: nodeNum)
        let packetID = UInt32.random(in: 1...UInt32.max)
        // hop_limit: берём настроенный в рации LoRa hop_limit (иначе дальние
        // цели не достигаются); если конфиг ещё не получен — fallback 7. Не 0:
        // MeshPacket.hop_limit=0 в mesh.proto означает «без ретрансляции —
        // только прямым соседям» (запрос не дойдёт до multi-hop цели).
        let cfgHop = loraInfo?.hopLimit ?? 0
        let hopLimit = cfgHop > 0 ? cfgHop : 7
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer {
            Int(meshc_enc_traceroute_request($0.baseAddress!, $0.count,
                                             packetID, nodeNum, channel, hopLimit))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования traceroute-запроса"
            return
        }
        rateGate.record(UInt32(MESHC_PORT_TRACEROUTE))
        ble.send(Data(buf.prefix(n)))
        pendingTraceroutes[packetID] = nodeNum
        // Таймаут масштабируется размером сети (см. tracerouteTimeoutSeconds):
        // в сети на 145–250 нод многоhop-ответ с ретраями идёт дольше 30 с
        let waitSeconds = Self.tracerouteTimeoutSeconds(nodeCount: nodes.count)
        // Диагностика: контекст запроса — выбранный канал и свежесть цели
        // (канал ноды из NodeInfo может устареть: если рация/цель не
        // совпадают по каналу/PSK, ответ не придёт вообще — прошивка
        // намеренно не шлёт NAK на нерасшифрованный пакет)
        let tgt = nodes[nodeNum]
        let heardAgo = tgt?.lastHeard.map { "\(Int(Date().timeIntervalSince($0) / 60)) мин" } ?? "?"
        Diagnostics.log("MeshSession: traceroute context: цель !\(String(format: "%08x", nodeNum)), канал запроса=\(channel), канал ноды=\(tgt.map { String($0.channel) } ?? "?"), хопов=\(tgt?.hopsAway.map { String($0) } ?? "?"), lastHeard=\(heardAgo), wait=\(waitSeconds)s")
        if var nodeObj = nodes[nodeNum] {
            nodeObj.tracerouteError = nil
            nodeObj.traceroutePending = true
            nodes[nodeNum] = nodeObj
        }
        tracerouteTimeoutTasks[nodeNum]?.cancel()
        tracerouteTimeoutTasks[nodeNum] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.tracerouteTimeoutTasks[nodeNum] = nil
                guard self.pendingTraceroutes.contains(where: { $0.value == nodeNum }) else { return }
                self.pendingTraceroutes = self.pendingTraceroutes.filter { $0.value != nodeNum }
                // Авто-повтор: в загруженной mesh-сети запрос/ответ могли
                // потеряться (ретрансляции рации остановились после первого
                // ретранслированного узла) — отправляем ещё раз
                if attempt < Self.tracerouteMaxAttempts {
                    self.tracerouteAttempts[nodeNum] = attempt + 1
                    Diagnostics.log(String(format: "MeshSession: traceroute timeout %@ за %d с — авто-повтор %d/%d [MeshC]",
                                           String(format: "!%08x", nodeNum), waitSeconds,
                                           attempt + 1, Self.tracerouteMaxAttempts))
                    self.dispatchTraceroute(nodeNum, attempt: attempt + 1)
                    self.statusText = "Повторяю запрос маршрута… (попытка \(attempt + 1)/\(Self.tracerouteMaxAttempts))"
                    return
                }
                // Финальная неудача (все попытки исчерпаны)
                let errText: String
                if let age = self.nodes[nodeNum]?.lastHeardAgeText() {
                    errText = "Ответ не получен за \(waitSeconds) с — нода не слышала \(age), возможно, офлайн"
                } else {
                    errText = "Ответ не получен за \(waitSeconds) с — нода, похоже, офлайн"
                }
                if var nodeObj = self.nodes[nodeNum] {
                    nodeObj.tracerouteError = errText
                    nodeObj.traceroutePending = false
                    self.nodes[nodeNum] = nodeObj
                }
                self.statusText = "Маршрут не получен — нода, похоже, офлайн"
                let nodeName = self.nodes[nodeNum]?.displayName ?? String(format: "!%08x", nodeNum)
                Notifier.shared.notifyTraceroute(nodeName: nodeName, body: errText, nodeNum: nodeNum)
                Diagnostics.log(String(format: "MeshSession: traceroute timeout %@ за %d с [MeshC]",
                                       String(format: "!%08x", nodeNum), waitSeconds))
            }
        }
        // Подсказка свежести цели: если ноду давно не слышали, предупреждаем
        // до/во время запроса — маршрут может не построиться (полный текст —
        // в панели ноды; в статус-строке короткая форма, она однострочная)
        if let staleWarning = tracerouteStaleWarning(for: nodeNum) {
            let age = nodes[nodeNum]?.lastHeardAgeText()
            statusText = age.map { "Запрашиваю маршрут… ⚠ не слышала \($0)" }
                ?? "Запрашиваю маршрут… ⚠ нода не слышала"
            Diagnostics.log("MeshSession: traceroute warning: \(staleWarning) [MeshC]")
        } else {
            statusText = "Запрашиваю маршрут до \(String(format: "!%08x", nodeNum))… (ожидание до \(waitSeconds) с)"
        }
        Diagnostics.log(String(format: "MeshSession: traceroute-запрос до %@ [MeshC]",
                               String(format: "!%08x", nodeNum)))
    }

    /// Ответ TRACEROUTE_APP: сохранить маршрут RouteDiscovery в ноду.
    /// Ответ приходит от ноды-получателя (pkt_from == запрошенная нода).
    private func applyTracerouteResponse(_ evt: MeshcFromRadioEvent) {
        guard evt.has_route_discovery else { return }
        let nodeNum = evt.pkt_from
        var node = nodes[nodeNum] ?? MeshNode(num: nodeNum, longName: "", shortName: "",
                                              userID: String(format: "!%08x", nodeNum), lastHeard: nil)
        // Полный маршрут: [куда шёл ответ] + хопы RouteDiscovery + [кто ответил]
        // (семантика официального клиента meshtastic-python: to → route → from)
        var fullRoute: [UInt32] = []
        if evt.pkt_to != 0 { fullRoute.append(evt.pkt_to) }
        fullRoute.append(contentsOf: Self.routeSlice(evt.route, evt.route_count))
        fullRoute.append(evt.pkt_from)
        node.tracerouteRoute = fullRoute
        node.tracerouteError = nil
        node.traceroutePending = false
        node.tracerouteAt = Date()
        nodes[nodeNum] = node
        pendingTraceroutes = pendingTraceroutes.filter { $0.value != nodeNum }
        tracerouteTimeoutTasks[nodeNum]?.cancel()
        tracerouteTimeoutTasks[nodeNum] = nil
        tracerouteAttempts.removeValue(forKey: nodeNum)
        let hops = evt.route_count
        // request_id ответа = id нашего запроса (прошивка: setReplyTo) —
        // виден в логе для корреляции запрос↔ответ
        Diagnostics.log(String(format: "traceroute: %@ — маршрут из %u хопов (request_id=%u) [MeshC]",
                               String(format: "!%08x", nodeNum), hops, evt.pkt_request_id))
        // Уведомление о завершении: с авто-повтором запрос может идти
        // минуты — пользователь мог переключиться из окна приложения
        let nodeName = nodes[nodeNum]?.displayName ?? String(format: "!%08x", nodeNum)
        Notifier.shared.notifyTraceroute(nodeName: nodeName,
                                         body: "Маршрут построен — \(Self.hopsText(Int(hops)))",
                                         nodeNum: nodeNum)
    }

    /// «1 хоп», «2 хопа», «5 хопов» (русское склонение)
    static func hopsText(_ n: Int) -> String {
        let mod10 = n % 10, mod100 = n % 100
        if mod10 == 1 && mod100 != 11 { return "\(n) хоп" }
        if mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14) { return "\(n) хопа" }
        return "\(n) хопов"
    }

    /// C-массив RouteDiscovery.route (кортеж в Swift) → первые count элементов
    private static func routeSlice(_ route: (UInt32, UInt32, UInt32, UInt32,
                                             UInt32, UInt32, UInt32, UInt32),
                                   _ count: UInt8) -> [UInt32] {
        var result: [UInt32] = []
        result.reserveCapacity(Int(count))
        if count > 0 { result.append(route.0) }
        if count > 1 { result.append(route.1) }
        if count > 2 { result.append(route.2) }
        if count > 3 { result.append(route.3) }
        if count > 4 { result.append(route.4) }
        if count > 5 { result.append(route.5) }
        if count > 6 { result.append(route.6) }
        if count > 7 { result.append(route.7) }
        return result
    }

    // MARK: Уровень приёма ноды («ping» через POSITION_APP + want_response)

    /// Таймаут ответа уровня приёма масштабируется размером сети (та же
    /// формула, что у tracerouteTimeoutSeconds): в большой сети multi-hop
    /// обмен с ретраями и duty-cycle-задержками идёт дольше (162 ноды →
    /// ~70 с). Прямой (1-hop) цели отвечают за секунды — запас здесь
    /// страховка, а не норма.
    public static func rxLevelTimeoutSeconds(nodeCount: Int) -> Int {
        min(90, max(30, Int((30.0 + Double(nodeCount) * 0.25).rounded())))
    }

    /// Текущий таймаут уровня приёма для нашей базы узлов (секунды)
    public var rxLevelTimeoutSeconds: Int {
        Self.rxLevelTimeoutSeconds(nodeCount: nodes.count)
    }

    /// Максимум попыток запроса уровня приёма (первая + один повтор): после
    /// первого implicit ACK наша рация прекращает ретрансляции (прошивка:
    /// «ретрансляция услышана = пакет пошёл в mesh»), поэтому волна,
    /// погибшая на промежуточном хопе, автоматически не повторяется —
    /// вторая попытка даёт второй flood-волне шанс дойти до multi-hop цели
    /// (та же семантика, что у traceroute).
    public static let rxLevelMaxAttempts = 2

    /// Запрос уровня приёма ноды («ping»): отправляем ноде пакет POSITION_APP
    /// с просьбой ответить (Data.want_response + MeshPacket.want_ack).
    /// Нода отвечает (ACK и/или позиция — хук want_response «верни свою
    /// позицию одноадресно»); наше радио измеряет rx_snr/rx_rssi пакета-
    /// ответа при приёме (прошивка передаёт эти метрики клиенту «для
    /// отображения»). Результат — в панели ноды; RSSI используется для
    /// грубой оценки дальности (GeoMath.estimatedDistanceKmFromRssi).
    /// В пакет включается наша позиция (effectivePosition — если есть):
    /// протокольная семантика запроса позиции; без позиции пакет уходит
    /// с (0,0) — в Meshtastic это «позиция не задана», измерение от этого
    /// не зависит.
    public func sendRxLevelRequest(to nodeNum: UInt32) {
        guard state == .connected else {
            lastError = "Уровень приёма: нет подключения к рации"
            return
        }
        // S9: rx-level ping — POSITION_APP-пакет; прошивка лимитирует позицию
        // раз в 10 с — ping внутри окна получил бы NAK-38 и таймаут измерения
        // (ложный «офлайн»). Не ставим в очередь (измерение актуально в момент
        // запроса) — показываем, когда рация примет следующий.
        let remaining = rateGate.remaining(UInt32(MESHC_PORT_POSITION_APP))
        guard remaining <= 0 else {
            let secs = Int(ceil(remaining))
            statusText = "Уровень приёма: рация примет новый запрос через ~\(secs) с (лимит позиции 10 с)"
            Diagnostics.log("rate-limit: rx-level отклонён — окно позиции через \(secs) с [MeshC]")
            return
        }
        rxLevelAttempts[nodeNum] = 1
        rxLevelPropagationSeen.remove(nodeNum)
        dispatchRxLevelRequest(nodeNum, attempt: 1)
    }

    /// Одна отправка запроса уровня приёма (в т.ч. авто-повтор по таймауту)
    private func dispatchRxLevelRequest(_ nodeNum: UInt32, attempt: Int) {
        let channel = sendChannelFor(nodeNum: nodeNum)
        let packetID = UInt32.random(in: 1...UInt32.max)
        // hop_limit: как у traceroute — настроенный в рации LoRa hop_limit
        // (иначе дальние цели не достигаются), fallback 7; 0 означает
        // «только прямым соседям» (см. комментарий в dispatchTraceroute)
        let cfgHop = loraInfo?.hopLimit ?? 0
        let hopLimit = cfgHop > 0 ? cfgHop : 7
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = buf.withUnsafeMutableBufferPointer {
            var msg = MeshcPositionMessage()
            msg.packet_id = packetID
            msg.to = nodeNum
            msg.channel = channel
            if let pos = effectivePosition {
                msg.latitude_i = Int32((pos.lat * 1e7).rounded())
                msg.longitude_i = Int32((pos.lon * 1e7).rounded())
            }
            if let alt = manualPosition?.altitude ?? nodes[myNodeNum]?.altitude {
                msg.has_altitude = true
                msg.altitude = alt
            }
            msg.time = UInt32(Date().timeIntervalSince1970)
            msg.want_ack = true
            msg.want_response = true
            msg.hop_limit = hopLimit
            return Int(meshc_enc_position_message($0.baseAddress!, $0.count, &msg))
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования запроса уровня приёма"
            return
        }
        rateGate.record(UInt32(MESHC_PORT_POSITION_APP))
        ble.send(Data(buf.prefix(n)))
        pendingRxLevels[packetID] = nodeNum
        if var nodeObj = nodes[nodeNum] {
            nodeObj.rxLevelError = nil
            nodeObj.rxLevelPending = true
            nodes[nodeNum] = nodeObj
        }
        // Таймаут масштабируется размером сети (см. rxLevelTimeoutSeconds):
        // в сети на 145–250 нод multi-hop обмен с ретраями идёт дольше 30 с
        let waitSeconds = Self.rxLevelTimeoutSeconds(nodeCount: nodes.count)
        rxLevelTimeoutTasks[nodeNum]?.cancel()
        rxLevelTimeoutTasks[nodeNum] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.rxLevelTimeoutTasks[nodeNum] = nil
                guard self.pendingRxLevels.contains(where: { $0.value == nodeNum }) else { return }
                self.pendingRxLevels = self.pendingRxLevels.filter { $0.value != nodeNum }
                // Авто-повтор: в загруженной mesh-сети запрос/ответ могли
                // потеряться на промежуточном хопе (после первого implicit
                // ACK рация больше не ретранслирует) — отправляем ещё раз
                if attempt < Self.rxLevelMaxAttempts {
                    self.rxLevelAttempts[nodeNum] = attempt + 1
                    Diagnostics.log(String(format: "MeshSession: rx-level timeout %@ за %d с — авто-повтор %d/%d [MeshC]",
                                           String(format: "!%08x", nodeNum), waitSeconds,
                                           attempt + 1, Self.rxLevelMaxAttempts))
                    self.dispatchRxLevelRequest(nodeNum, attempt: attempt + 1)
                    self.statusText = "Повторяю запрос уровня приёма… (попытка \(attempt + 1)/\(Self.rxLevelMaxAttempts), ожидание до \(waitSeconds) с)"
                    return
                }
                // Финальная неудача (все попытки исчерпаны)
                // Диагностика: пакет ретранслировали в mesh (implicit ACK нашей
                // рации), но цель не ответила — или тишина вообще (нода офлайн)
                let propagated = self.rxLevelPropagationSeen.contains(nodeNum)
                self.rxLevelPropagationSeen.remove(nodeNum)
                self.rxLevelAttempts.removeValue(forKey: nodeNum)
                let errText = propagated
                    ? "Ответ не получен за \(waitSeconds) с — пакет ретранслирован в mesh, но нода не ответила"
                    : "Ответ не получен за \(waitSeconds) с — нода, похоже, офлайн"
                if var nodeObj = self.nodes[nodeNum] {
                    nodeObj.rxLevelError = errText
                    nodeObj.rxLevelPending = false
                    self.nodes[nodeNum] = nodeObj
                }
                self.statusText = propagated
                    ? "Уровень приёма не получен — нода не ответила"
                    : "Уровень приёма не получен — нода, похоже, офлайн"
                Diagnostics.log(String(format: "rx-level: timeout %@ за %d с (попыток: %d) [MeshC]",
                                       String(format: "!%08x", nodeNum), waitSeconds, attempt))
            }
        }
        statusText = "Запрашиваю уровень приёма \(String(format: "!%08x", nodeNum))… (ожидание до \(waitSeconds) с)"
        Diagnostics.log(String(format: "MeshSession: rx-level-запрос до %@ (канал %u, hop %u, попытка %d/%d) [MeshC]",
                               String(format: "!%08x", nodeNum), channel, hopLimit,
                               attempt, Self.rxLevelMaxAttempts))
    }

    /// Записать уровень приёма ноды из пакета-ответа (rx_snr/rx_rssi —
    /// метрики приёма пакета на нашем радио; прошивка заполняет их при
    /// приёме «для отображения»). Заодно обновляем lastHeard — ноду только
    /// что услышали. Пакет без метрик (старая прошивка/история) — время
    /// запроса фиксируется, значения остаются прежними.
    private func recordRxLevel(_ evt: MeshcFromRadioEvent, node nodeNum: UInt32) {
        var nodeObj = nodes[nodeNum] ?? MeshNode(num: nodeNum, longName: "", shortName: "",
                                                 userID: String(format: "!%08x", nodeNum),
                                                 lastHeard: nil)
        if evt.has_pkt_rx_snr { nodeObj.rxLevelSnr = evt.pkt_rx_snr }
        if evt.has_pkt_rx_rssi { nodeObj.rxLevelRssi = Int(evt.pkt_rx_rssi) }
        nodeObj.rxLevelAt = Date()
        nodeObj.rxLevelError = nil
        nodeObj.rxLevelPending = false
        nodeObj.lastHeard = Date()
        nodes[nodeNum] = nodeObj
        rxLevelPropagationSeen.remove(nodeNum)
        rxLevelAttempts.removeValue(forKey: nodeNum)
        statusText = "Уровень приёма \(String(format: "!%08x", nodeNum)) получен"
        Diagnostics.log(String(format: "rx-level: %@ — SNR=%@, RSSI=%@ [MeshC]",
                               String(format: "!%08x", nodeNum),
                               evt.has_pkt_rx_snr ? String(format: "%.1f dB", evt.pkt_rx_snr) : "—",
                               evt.has_pkt_rx_rssi ? "\(evt.pkt_rx_rssi) dBm" : "—"))
    }

    /// Человекочитаемый текст уровня приёма ноды («-100 dBm · SNR 2.5 dB»);
    /// nil — метрик ещё нет (запрос не выполнялся/не пришёл)
    public func rxLevelText(for nodeNum: UInt32) -> String? {
        guard let node = nodes[nodeNum] else { return nil }
        var parts: [String] = []
        if let rssi = node.rxLevelRssi { parts.append("\(rssi) dBm") }
        if let snr = node.rxLevelSnr { parts.append(String(format: "SNR %.1f dB", snr)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Грубая оценка дальности ноды по измеренному RSSI (км; log-distance
    /// модель затухания — см. GeoMath.estimatedDistanceKmFromRssi).
    /// nil — RSSI ещё не измерен
    public func rxLevelDistanceKm(for nodeNum: UInt32) -> Double? {
        guard let rssi = nodes[nodeNum]?.rxLevelRssi else { return nil }
        return GeoMath.estimatedDistanceKmFromRssi(rssiDbm: Double(rssi))
    }

    private static func pairingModeLabel(_ raw: Int32) -> String {
        switch raw {
        case 0: return "Random PIN (показывается на экране рации)"
        case 1: return "Fixed PIN"
        case 2: return "No PIN — открытый API (Just Works)"
        default: return "Неизвестный режим (\(raw))"
        }
    }

    private static func firmwareEditionLabel(_ raw: Int32) -> String? {
        switch raw {
        case 0: return "Vanilla (официальная)"
        case 1: return "Smart Citizen"
        case 16: return "Open Sauce"
        case 17: return "DefCon"
        case 18: return "Burning Man"
        case 19: return "Hamvention"
        default: return "Выпуск \(raw)"
        }
    }

    private static func roleLabel(_ raw: Int32) -> String? {
        switch raw {
        case 0: return "Client"
        case 1: return "Client (mute)"
        case 2: return "Router"
        case 3: return "Router (client)"
        case 4: return "Repeater"
        case 5: return "Tracker"
        case 6: return "Sensor"
        case 7: return "TAK"
        case 8: return "Client (hidden)"
        case 9: return "Lost & Found"
        case 10: return "TAK Tracker"
        case 11: return "Router (late)"
        default: return "Неизвестная (\(raw))"
        }
    }

    /// Добавить сообщение в личный чат
    private func appendMessage(_ message: ChatMessage, to nodeNum: UInt32) {
        conversations[nodeNum, default: []].append(message)
        // Кап памяти: с пагинацией (0.16.0 §1) список в памяти может превышать
        // окно (пользователь грузит страницы) — трим не должен съедать
        // загруженные сообщения: выпавший диапазон rowid'ов становится
        // недостижим до рестарта (курсор не перепривязывается — ревью 30.12,
        // P2-1). 5000 — страховка от патологических сессий (окно 50 + явные
        // страницы + трафик), не рабочий лимит. Полный фикс (перепривязка
        // курсора при триме — rowid на сообщение) — беклог
        if conversations[nodeNum]!.count > 5000 {
            conversations[nodeNum] = Array(conversations[nodeNum]!.suffix(5000))
        }
        persist()
    }

    /// Добавить сообщение в групповой чат канала
    private func appendChannelMessage(_ message: ChatMessage, channel: Int32) {
        channelMessages[channel, default: []].append(message)
        // Кап памяти — см. appendMessage (ревью 30.12, P2-1)
        if channelMessages[channel]!.count > 5000 {
            channelMessages[channel] = Array(channelMessages[channel]!.suffix(5000))
        }
        persist()
    }

    /// Обновить статус нашего отправленного сообщения (корреляция ACK/NAK)
    /// Запланировать таймаут ACK для пакета (долг S6): если ACK/NAK не пришёл
    /// за ackTimeoutSeconds — помечаем failed («нет подтверждения доставки»).
    /// Самоочистка при срабатывании (снимаем ссылку; если pendingAcks уже снят
    /// ACK/сбоем/удалением — молча выходим). Отменяется при ACK/NAK и обрыве.
    private func scheduleAckTimeout(_ packetID: UInt32, nodeNum: UInt32) {
        ackTimeoutTasks[packetID]?()
        ackTimeoutTasks[packetID] = scheduler.schedule(after: Self.ackTimeoutSeconds) { [weak self] in
            guard let self else { return }
            self.ackTimeoutTasks[packetID] = nil
            guard self.pendingAcks[packetID] != nil else { return }
            self.pendingAcks.removeValue(forKey: packetID)
            self.updateMessageStatus(packetID, to: nodeNum, status: .failed,
                                      note: "нет подтверждения доставки (ACK не пришёл за \(Int(Self.ackTimeoutSeconds)) с)")
            Diagnostics.log("ack-timeout: пакет \(packetID) → !\(String(format: "%08x", nodeNum)) — нет подтверждения, failed [MeshC]")
        }
    }

    /// Отменить таймаут ACK пакета (пришёл ACK/NAK / обрыв соединения).
    private func cancelAckTimeout(_ packetID: UInt32) {
        ackTimeoutTasks[packetID]?()
        ackTimeoutTasks[packetID] = nil
    }

    /// Запланировать таймаут ACK для ЛИЧНОЙ реакции (0.15.0, follow-up S6
    /// из 0.10.1 п.1.7): если ACK/NAK не пришёл за ackTimeoutSeconds —
    /// реакция failed («нет подтверждения доставки»). Тот же шаблон, что у
    /// scheduleAckTimeout: самоочистка через реестр reactionPackets (ACK /
    /// сбой записи / обрыв уже сняли запись — молча выходим); общий реестр
    /// ackTimeoutTasks — обрыв гасит весь реестр (failPendingOnDisconnect).
    /// Broadcast-реакции таймаут не получают (ACK не ждут по политике).
    private func scheduleReactionAckTimeout(_ packetID: UInt32, convKey: String,
                                            targetPacketID: UInt32) {
        ackTimeoutTasks[packetID]?()
        ackTimeoutTasks[packetID] = scheduler.schedule(after: Self.ackTimeoutSeconds) { [weak self] in
            guard let self else { return }
            self.ackTimeoutTasks[packetID] = nil
            guard self.reactionPackets[packetID] != nil else { return }
            self.reactionPackets.removeValue(forKey: packetID)
            self.updateReactionStatus(convKey: convKey, targetPacketID: targetPacketID,
                                      packetID: packetID, status: .failed)
            Diagnostics.log("reaction-timeout: реакция \(packetID) (\(convKey)) — нет подтверждения, failed [MeshC]")
        }
    }

    private func updateMessageStatus(_ packetID: UInt32, to nodeNum: UInt32,
                                     status: MessageStatus, note: String? = nil) {
        guard var messages = conversations[nodeNum],
              let idx = messages.lastIndex(where: { $0.packetID == packetID && !$0.isIncoming })
        else { return }
        messages[idx].status = status
        conversations[nodeNum] = messages
        persist()
        if let note, status == .failed {
            Diagnostics.log("message \(packetID) failed: \(note)")
        }
    }

    /// Ошибка отправки сообщения канала (BLE-запись не удалась / пакет не
    /// влез в лимит): оптимистичный «доставлено» для неотправленного пакета
    /// — ложь, помечаем failed
    private func markChannelSendFailed(_ packetID: UInt32, channel: Int32, reason: String) {
        Task { @MainActor in
            guard var list = channelMessages[channel],
                  let idx = list.lastIndex(where: { $0.packetID == packetID && !$0.isIncoming }) else { return }
            list[idx].status = .failed
            channelMessages[channel] = list
            persist()
            Diagnostics.log("channel message \(packetID) failed: \(reason)")
        }
    }

    /// Обрыв соединения: пакеты, ждавшие ACK, уже не дождутся его —
    /// помечаем failed и чистим реестры корреляции (иначе утечки и
    /// зависшие статусы реакций/админ-запросов/операций над нодами)
    private func failPendingOnDisconnect() {
        // Очередь отложенных отправок (S9): drain-задачи отменяются. Сообщения
        // из очереди уже в pendingAcks/reactionPackets — общий цикл ниже
        // пометит их failed; пакеты без ACK (себе/канал) — оптимистичный
        // статус, чистим молча
        rateLimitDrainTasks.values.forEach { $0.cancel() }
        rateLimitDrainTasks.removeAll()
        deferredSends.removeAll()
        // Быстрые сообщения: отложенные get/set уже не дождутся ответа —
        // снимаем pending-состояние и таймер (кэш списка остаётся: при
        // переподключении UI перезапросит по требованию)
        cannedGetTimeoutCancel?()
        cannedGetTimeoutCancel = nil
        cannedSetTimeoutCancel?()
        cannedSetTimeoutCancel = nil
        pendingCannedGet = nil
        pendingCannedSet = nil
        cannedMessagesBusy = false
        // Конфиги модулей: отложенные get/set уже не дождутся ответа —
        // снимаем pending-состояние и таймеры (кэши сбросит следующее
        // подключение: состояние другой рации не наследуем)
        moduleGetTimeoutCancel?()
        moduleGetTimeoutCancel = nil
        moduleSetTimeoutCancel?()
        moduleSetTimeoutCancel = nil
        moduleSetRefreshCancel?()
        moduleSetRefreshCancel = nil
        pendingModuleGet = nil
        pendingModuleSet = nil
        moduleConfigBusy = false
        guard !pendingAcks.isEmpty || !reactionPackets.isEmpty
            || !adminRequests.isEmpty || !nodeOps.isEmpty else { return }
        Diagnostics.log("MeshSession: обрыв — \(pendingAcks.count) ждут ACK, \(reactionPackets.count) реакций, \(adminRequests.count) admin, \(nodeOps.count) nodeOps → failed")
        for (packetID, nodeNum) in pendingAcks {
            updateMessageStatus(packetID, to: nodeNum, status: .failed, note: "соединение разорвано до ACK")
        }
        pendingAcks.removeAll()
        for cancelAck in ackTimeoutTasks.values { cancelAck() }
        ackTimeoutTasks.removeAll()
        for (packetID, info) in reactionPackets {
            updateReactionStatus(convKey: info.convKey, targetPacketID: info.targetID,
                                 packetID: packetID, status: .failed)
        }
        reactionPackets.removeAll()
        adminRequests.removeAll()
        nodeOps.removeAll()
    }

    private func persist() {
        store.save(direct: conversations, channels: channelMessages, reactions: reactions,
                   unread: unreadCounts,
                   prefs: NodePrefs(favorites: favoriteNodes, ignored: ignoredNodes, muted: mutedNodes,
                                    notes: nodeNotes),
                   manualPosition: manualPosition,
                   showChannelPositions: showChannelPositions,
                   channelMuted: mutedChannels,
                   alertsEnabled: alertsEnabled,
                   alertsFavoritesOnly: alertsFavoritesOnly,
                   batteryAlertThreshold: batteryAlertThreshold,
                   notHeardAlertHours: notHeardAlertHours,
                   knownNodes: knownNodes,
                   notifyAboutNewNodes: notifyAboutNewNodes,
                   notHeardAlertEnabled: notHeardAlertEnabled,
                   nodes: Array(nodes.values),
                   // Конфигурация каналов — только при готовом конфиге
                   // (во время дампа/после обрыва таблицу channels не трогаем:
                   // сохранённые записи переживают переподключение, 0.13.1)
                   channelInfos: configReady ? Array(channels.values) : nil)
    }

    // MARK: Непрочитанные

    /// Число непрочитанных в разговоре (ключ "node:N" / "chan:N")
    public func unreadCount(_ convKey: String) -> Int {
        unreadCounts[convKey] ?? 0
    }

    /// Разговор открыт в правой панели сейчас (не считаем непрочитанными)
    private func isConversationOpen(_ convKey: String) -> Bool {
        switch selection {
        case .node(let num): return convKey == "node:\(num)"
        case .channel(let index): return convKey == "chan:\(index)"
        case .device, .map, nil: return false
        }
    }

    // MARK: Реакции (tapback)

    /// Нормализация эмодзи для группировки: U+FE0F незначим («❤» == «❤️»)
    static func reactionKey(_ emoji: String) -> String {
        emoji.replacingOccurrences(of: "\u{FE0F}", with: "")
    }

    private func reactionStoreKey(_ convKey: String, _ targetPacketID: UInt32) -> String {
        "\(convKey)|\(targetPacketID)"
    }

    /// Отправить реакцию в личном чате (узел-собеседник)
    public func sendReaction(toNode nodeNum: UInt32, emoji: String, targetPacketID: UInt32) {
        sendReactionPacket(to: nodeNum,
                           channel: sendChannelFor(nodeNum: nodeNum),
                           emoji: emoji, targetPacketID: targetPacketID,
                           convKey: "node:\(nodeNum)")
    }

    /// Отправить реакцию в групповом чате (broadcast на канал)
    public func sendReaction(toChannel channelIndex: Int32, emoji: String, targetPacketID: UInt32) {
        sendReactionPacket(to: MESHC_BROADCAST_ADDR,
                           channel: UInt32(max(0, channelIndex)),
                           emoji: emoji, targetPacketID: targetPacketID,
                           convKey: "chan:\(channelIndex)")
    }

    private func sendReactionPacket(to: UInt32, channel: UInt32, emoji: String,
                                    targetPacketID: UInt32, convKey: String) {
        guard state == .connected else {
            lastError = "Рация не подключена"
            return
        }
        let trimmed = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let packetID = UInt32.random(in: 1...UInt32.max)
        let emojiBytes = Array(trimmed.utf8)
        var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
        let n = emojiBytes.withUnsafeBufferPointer { bytes -> Int in
            var msg = MeshcTextMessage()
            msg.packet_id = packetID
            msg.to = to
            msg.channel = channel
            msg.text = bytes.baseAddress
            msg.text_len = bytes.count
            // Канальные broadcast-реакции — без ACK: подтверждения от всех
            // нод затопили бы канал (та же политика, что у текста/позиции
            // канала); личные реакции — с ACK (отслеживаем доставку)
            msg.want_ack = (to != MESHC_BROADCAST_ADDR)
            msg.hop_limit = effectiveHopLimit
            msg.reply_id = targetPacketID
            msg.has_reply_id = true
            msg.emoji_flag = 1 // Data.emoji — tapback-флаг (не кодпоинт)
            return buf.withUnsafeMutableBufferPointer {
                Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
            }
        }
        guard n > 0 else {
            lastError = "MeshC: ошибка кодирования реакции"
            return
        }
        let isBroadcast = (to == MESHC_BROADCAST_ADDR)
        // Реестр и реакция — ДО отправки: onFailure асинхронный
        if !isBroadcast {
            reactionPackets[packetID] = (convKey, targetPacketID)
            // 0.15.0 (follow-up S6): личная реакция ждёт ACK — таймаут 60 с
            // (симметрично sendText; broadcast — без таймаута, ACK не ждём)
            scheduleReactionAckTimeout(packetID, convKey: convKey, targetPacketID: targetPacketID)
        }
        // Broadcast-реакция оптимистично «доставлено» (ACK не ждём);
        // личная — «⏳» до ACK/NAK
        addReaction(convKey: convKey, targetPacketID: targetPacketID,
                    Reaction(emoji: trimmed, fromNode: myNodeNum,
                             packetID: packetID, date: Date(),
                             status: isBroadcast ? .delivered : .sending))
        sendWithRateLimit(Data(buf.prefix(n)), portnum: UInt32(MESHC_PORT_TEXT_MESSAGE),
                          queueNote: "Реакция в очереди — рация ограничивает частую отправку",
                          onFailure: isBroadcast ? nil : { [weak self] reason in
            Task { @MainActor in
                self?.reactionPackets.removeValue(forKey: packetID)
                self?.updateReactionStatus(convKey: convKey, targetPacketID: targetPacketID,
                                           packetID: packetID, status: .failed)
                Diagnostics.log("reaction: запись не удалась — \(reason)")
            }
        })
        Diagnostics.log("reaction: send \(trimmed) → target \(targetPacketID) (\(convKey))")
    }

    /// Агрегированные чипы для UI: по одному на эмодзи, count — уникальные ноды
    public func reactionChips(convKey: String, targetPacketID: UInt32) -> [ReactionChip] {
        guard let list = reactions[reactionStoreKey(convKey, targetPacketID)], !list.isEmpty else {
            return []
        }
        var order: [String] = []
        var groups: [String: (emoji: String, nodes: [UInt32], mine: Bool, status: MessageStatus?)] = [:]
        for r in list {
            let key = Self.reactionKey(r.emoji)
            var group = groups[key] ?? (emoji: r.emoji, nodes: [], mine: false, status: nil)
            if groups[key] == nil { order.append(key) }
            if !group.nodes.contains(r.fromNode) {
                group.nodes.append(r.fromNode)
            }
            if r.fromNode == myNodeNum {
                group.mine = true
                group.status = r.status
            }
            groups[key] = group
        }
        return order.compactMap { key in
            guard let g = groups[key] else { return nil }
            return ReactionChip(id: key, emoji: g.emoji, count: g.nodes.count,
                                mine: g.mine, myStatus: g.status)
        }
    }

    private func addReaction(convKey: String, targetPacketID: UInt32, _ reaction: Reaction) {
        let key = reactionStoreKey(convKey, targetPacketID)
        let normKey = Self.reactionKey(reaction.emoji)
        var list = reactions[key] ?? []
        // Та же нода + тот же эмодзи — заменяем запись (по одной на ноду)
        if let idx = list.firstIndex(where: {
            $0.fromNode == reaction.fromNode && Self.reactionKey($0.emoji) == normKey
        }) {
            list[idx] = reaction
        } else {
            list.append(reaction)
        }
        reactions[key] = list
        persist()
    }

    private func updateReactionStatus(convKey: String, targetPacketID: UInt32,
                                      packetID: UInt32, status: MessageStatus) {
        let key = reactionStoreKey(convKey, targetPacketID)
        guard var list = reactions[key],
              let idx = list.firstIndex(where: { $0.packetID == packetID }) else { return }
        list[idx].status = status
        reactions[key] = list
        persist()
    }

    /// Снять свою реакцию (локально: пакета «отзыв реакции» в Meshtastic нет,
    /// другие ноды продолжают показывать свою — так же делает Android-клиент)
    public func removeMyReaction(convKey: String, targetPacketID: UInt32, emoji: String) {
        let key = reactionStoreKey(convKey, targetPacketID)
        let normKey = Self.reactionKey(emoji)
        guard var list = reactions[key] else { return }
        list.removeAll { $0.fromNode == myNodeNum && Self.reactionKey($0.emoji) == normKey }
        if list.isEmpty {
            reactions[key] = nil
        } else {
            reactions[key] = list
        }
        persist()
    }
}
