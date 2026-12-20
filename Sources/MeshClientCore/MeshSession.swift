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
    @Published public var statusText = "Bluetooth недоступен"
    /// Текущий выбранный чат: личный (узел) или групповой (канал)
    @Published public var selection: ChatSelection?
    /// Сообщения групповых чатов по каналам (индекс канала → сообщения)
    @Published public var channelMessages: [Int32: [ChatMessage]] = [:]
    /// Счётчики непрочитанных: "node:N" / "chan:N" → число входящих,
    /// полученных пока чат был закрыт. Сбрасывается при открытии чата.
    @Published public var unreadCounts: [String: Int] = [:]
    /// Пользовательские настройки нод (персистятся + зеркалируются на рацию
    /// admin-операциями favorite/ignored/muted)
    @Published public private(set) var favoriteNodes: Set<UInt32> = []
    /// Локальные заметки нод (номер → текст): метки «чья это нода» в сети
    /// на сотни нод. Персистятся в ChatStore (как избранное/игнор)
    @Published public private(set) var nodeNotes: [UInt32: String] = [:]
    @Published public private(set) var ignoredNodes: Set<UInt32> = []
    @Published public private(set) var mutedNodes: Set<UInt32> = []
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

    private let ble = MeshtasticBLE()
    private let store = ChatStore()
    private var wantConfigID: UInt32 = 0
    private var nodeInfoCount = 0
    private var configRetryTask: Task<Void, Never>?
    private var configRefreshTask: Task<Void, Never>?
    /// Страховка от зависшего перезапроса базы узлов (таймаут 30 с)
    private var nodeDbRefreshTimeoutTask: Task<Void, Never>?
    /// Идущие traceroute-запросы: packetID → номер ноды
    private var pendingTraceroutes: [UInt32: UInt32] = [:]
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
    /// packetID реакции → (ключ разговора, id целевого сообщения) — доставка
    private var reactionPackets: [UInt32: (convKey: String, targetID: UInt32)] = [:]
    /// packetID операции над нодой → (kind, узел): rollback/commit по ACK/NAK
    private var nodeOps: [UInt32: (kind: NodeOpKind, nodeNum: UInt32)] = [:]
    private var reconnectTask: Task<Void, Never>?
    private var lastConnectedDevice: DiscoveredDevice?
    private var cancellables = Set<AnyCancellable>()

    public init() {
        let archive = store.load()
        conversations = archive.direct
        channelMessages = archive.channels
        reactions = archive.reactions
        unreadCounts = archive.unread
        favoriteNodes = archive.nodePrefs.favorites
        nodeNotes = archive.nodePrefs.notes
        ignoredNodes = archive.nodePrefs.ignored
        mutedNodes = archive.nodePrefs.muted
        // Ручная позиция переживает перезапуск приложения: координаты из
        // настроек остаются в силе (жёсткая фиксация и позиции для списка/
        // карты/расстояний — без ожидания broadcast-пакетов рации);
        // к своей ноде применяется при получении my_info (см. applyEvent)
        manualPosition = archive.manualPosition
        showChannelPositions = archive.showChannelPositions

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
                case .channel(let index):
                    // Открыли групповой чат канала
                    self.unreadCounts["chan:\(index)"] = nil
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
    public func sendText(to nodeNum: UInt32, text: String, replyToID: UInt32? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, state == .connected else {
            Diagnostics.log("sendText(to=\(nodeNum)) dropped: empty=\(trimmed.isEmpty), state=\(state.rawValue)")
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
            msg.hop_limit = 3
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
        ble.send(Data(buf.prefix(n)))
        if !isSelf { pendingAcks[packetID] = nodeNum }
        appendMessage(ChatMessage(packetID: packetID,
                                  fromNode: myNodeNum,
                                  text: trimmed,
                                  date: Date(),
                                  isIncoming: false,
                                  status: isSelf ? .delivered : .sending,
                                  channelIndex: Int32(channel),
                                  replyID: replyToID),
                      to: nodeNum)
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
            msg.hop_limit = 3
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
        ble.send(data)
        if !isSelf { pendingAcks[packetID] = nodeNum }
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
        ble.send(data)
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
        let before = list.count
        list.removeAll { $0.id == message.id }
        guard list.count < before else { return }
        conversations[nodeNum] = list
        reactions.removeValue(forKey: reactionStoreKey("node:\(nodeNum)", message.packetID))
        pendingAcks.removeValue(forKey: message.packetID)
        persist()
        Diagnostics.log("deleteMessage: \(message.id) из node:\(nodeNum) (локально)")
    }

    /// Удалить сообщение из истории группового чата канала (локально;
    /// семантика та же, что у deleteMessage(to:))
    public func deleteMessage(_ message: ChatMessage, toChannel channelIndex: Int32) {
        guard var list = channelMessages[channelIndex] else { return }
        let before = list.count
        list.removeAll { $0.id == message.id }
        guard list.count < before else { return }
        channelMessages[channelIndex] = list
        reactions.removeValue(forKey: reactionStoreKey("chan:\(channelIndex)", message.packetID))
        persist()
        Diagnostics.log("deleteMessage: \(message.id) из chan:\(channelIndex) (локально)")
    }

    /// Очистить историю личного чата (локально): стираются сообщения,
    /// реакции разговора и счётчик непрочитанных
    public func clearConversation(nodeNum: UInt32) {
        conversations.removeValue(forKey: nodeNum)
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
        let prefix = "chan:\(channelIndex)|"
        reactions = reactions.filter { !$0.key.hasPrefix(prefix) }
        unreadCounts.removeValue(forKey: "chan:\(channelIndex)")
        persist()
        Diagnostics.log("clearConversation: chan:\(channelIndex) (локально)")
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

    /// Наша эффективная позиция (ручная позиция имеет приоритет — та же
    /// семантика, что у карты). Используется для расчёта расстояний
    public var effectivePosition: (lat: Double, lon: Double)? {
        if let mp = manualPosition { return (mp.latitude, mp.longitude) }
        if let my = nodes[myNodeNum], let lat = my.latitude, let lon = my.longitude {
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
        persist()
    }


    /// Отправить сообщение в групповой чат канала (broadcast всем участникам канала);
    /// `replyToID` — id пакета сообщения, на который это ответ
    public func sendText(toChannel channelIndex: Int32, text: String, replyToID: UInt32? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, state == .connected else {
            Diagnostics.log("sendText(channel=\(channelIndex)) dropped: empty=\(trimmed.isEmpty), state=\(state.rawValue)")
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
            msg.hop_limit = 3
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
        ble.send(Data(buf.prefix(n)))
        appendChannelMessage(ChatMessage(packetID: packetID,
                                         fromNode: myNodeNum,
                                         text: trimmed,
                                         date: Date(),
                                         isIncoming: false,
                                         status: .delivered,
                                         channelIndex: channelIndex,
                                         replyID: replyToID),
                             channel: channelIndex)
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
            nodeDbRefreshTimeoutTask?.cancel()
            lastError = nil
            Notifier.shared.requestAuthorizationIfNeeded()
            pairingModeText = nil
            pairingIsOpen = false
            firmwareVersion = nil
            configPacketsReceived = 0
            nodeInfoCount = 0
            nodes.removeAll()
            deviceInfo = DeviceInfo(name: connectedDeviceName ?? "Meshtastic",
                                    connectedAt: Date())
            bluetoothInfo = nil
            loraInfo = nil
            positionFixed = nil
            ownHwLogged = false
            requestConfig()
            statusText = "Подключено. Запрашиваю базу узлов…"
            startConfigRetry()
        } else {
            configRetryTask?.cancel()
            configReady = false
            refreshingNodes = false
            nodeDbRefreshTimeoutTask?.cancel()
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
    /// первый; страховка по таймауту — 30 секунд.
    public func refreshNodes() {
        guard state == .connected, !refreshingNodes else { return }
        refreshingNodes = true
        statusText = "Обновляю базу узлов…"
        Diagnostics.log("MeshSession: ручной перезапрос базы узлов [MeshC]")
        requestConfig()
        nodeDbRefreshTimeoutTask?.cancel()
        nodeDbRefreshTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.refreshingNodes else { return }
                self.refreshingNodes = false
                self.statusText = "База узлов: рация не ответила"
                Diagnostics.log("MeshSession: перезапрос базы узлов — таймаут")
            }
        }
    }

    /// Если config_complete не пришёл за 8 секунд — повторить запрос (до 3 раз)
    private func startConfigRetry() {
        configRetryTask?.cancel()
        configRetryTask = Task { [weak self] in
            for attempt in 1...3 {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.configReady, self.state == .connected else { return }
                    Diagnostics.log("MeshSession: config dump timeout, retry \(attempt)/3")
                    self.statusText = "Рация не присылает базу узлов… (попытка \(attempt)/3)"
                    self.requestConfig()
                }
            }
            // Ретраи исчерпаны: не вешать UI навсегда — конфигурацию считаем
            // загруженной частично (узлы/каналы копятся из потока и так)
            await MainActor.run { [weak self] in
                guard let self, !self.configReady, self.state == .connected else { return }
                self.configReady = true
                self.statusText = "Готов к работе (конфигурация загружена частично)"
                Diagnostics.log("MeshSession: config retries exhausted, partial config (nodes=\(self.nodes.count), channels=\(self.channels.count))")
            }
        }
    }

    private func scheduleReconnect() {
        guard let device = lastConnectedDevice else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.lastConnectedDevice != nil else { return }
                self.statusText = "Переподключаюсь к \(device.name)…"
                self.ble.connect(device)
            }
        }
    }

    /// Основной путь: MeshC (C-ядро) разбирает FromRadio в событие.
    /// При ошибке разбора — fallback на SwiftProtobuf (с логом).
    private func handleFromRadioBytes(_ data: Data) {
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
        Diagnostics.log("MeshC: decode failed (\(data.count) bytes) — пакет отброшен")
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
            Diagnostics.log("MeshSession: config_complete_id=\(evt.config_complete_id), ожидали \(wantConfigID), узлов=\(nodes.count), nodeInfo=\(nodeInfoCount), каналов=\(channels.count) [MeshC]")
            configReady = true
            configRetryTask?.cancel()
            nodeDbRefreshTimeoutTask?.cancel()
            if refreshingNodes {
                refreshingNodes = false
                statusText = "База узлов обновлена (\(nodes.count) узлов)"
            } else {
                statusText = "Готов к работе"
            }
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

    private func handlePacketEvent(_ evt: MeshcFromRadioEvent) {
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
               !mutedNodes.contains(msg.fromNode) {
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

        case UInt32(MESHC_PORT_POSITION_APP):
            if evt.pkt_from == myNodeNum, myNodeNum != 0, manualPosition == nil,
               evt.has_pos_payload, var myNode = nodes[myNodeNum] {
                myNode.latitude = Double(evt.pos_latitude_i) / 1e7
                myNode.longitude = Double(evt.pos_longitude_i) / 1e7
                if evt.has_pos_altitude { myNode.altitude = evt.pos_altitude }
                myNode.lastHeard = Date()
                nodes[myNodeNum] = myNode
                Diagnostics.log(String(format: "position: own node updated from POSITION_APP → %.6f, %.6f [MeshC]",
                                       myNode.latitude ?? 0, myNode.longitude ?? 0))
            } else if evt.pkt_from != myNodeNum {
                // Входящая геопозиция другой ноды — сообщение в чат
                // (личный чат с отправителем или канал)
                appendPositionMessage(evt)
            }

        case UInt32(MESHC_PORT_TELEMETRY):
            applyTelemetryPacket(evt)

        case UInt32(MESHC_PORT_TRACEROUTE):
            applyTracerouteResponse(evt)

        case UInt32(MESHC_PORT_ADMIN):
            Diagnostics.log("admin response: \(evt.pkt_payload_len) bytes [MeshC]")

        default:
            if evt.pkt_portnum != 0, evt.pkt_portnum != UInt32(MESHC_PORT_NODEINFO) {
                Diagnostics.log("MeshSession: необработанный portnum \(evt.pkt_portnum) (\(evt.pkt_payload_len) bytes) [MeshC]")
            }
            break // position, nodeinfo и т.п. — позже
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
    private func appendPositionMessage(_ evt: MeshcFromRadioEvent) {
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
           !mutedNodes.contains(msg.fromNode) {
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
        Diagnostics.log(String(format: "telemetry: %@ kind=%d [MeshC]",
                               String(format: "!%08x", nodeNum), evt.tel_kind))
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
        if conversations[nodeNum]!.count > 500 {
            conversations[nodeNum] = Array(conversations[nodeNum]!.suffix(500))
        }
        persist()
    }

    /// Добавить сообщение в групповой чат канала
    private func appendChannelMessage(_ message: ChatMessage, channel: Int32) {
        channelMessages[channel, default: []].append(message)
        if channelMessages[channel]!.count > 500 {
            channelMessages[channel] = Array(channelMessages[channel]!.suffix(500))
        }
        persist()
    }

    /// Обновить статус нашего отправленного сообщения (корреляция ACK/NAK)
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

    private func persist() {
        store.save(direct: conversations, channels: channelMessages, reactions: reactions,
                   unread: unreadCounts,
                   prefs: NodePrefs(favorites: favoriteNodes, ignored: ignoredNodes, muted: mutedNodes,
                                    notes: nodeNotes),
                   manualPosition: manualPosition,
                   showChannelPositions: showChannelPositions)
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
            msg.want_ack = true
            msg.hop_limit = 3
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
        ble.send(Data(buf.prefix(n)))
        reactionPackets[packetID] = (convKey, targetPacketID)
        // Оптимистично добавляем свою реакцию
        addReaction(convKey: convKey, targetPacketID: targetPacketID,
                    Reaction(emoji: trimmed, fromNode: myNodeNum,
                             packetID: packetID, date: Date(), status: .sending))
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
