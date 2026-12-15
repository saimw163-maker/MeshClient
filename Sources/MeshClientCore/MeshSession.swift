import Combine
import Foundation
import MeshtasticProto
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
    @Published public var statusText = "Bluetooth недоступен"
    /// Текущий выбранный чат: личный (узел) или групповой (канал)
    @Published public var selection: ChatSelection?
    /// Сообщения групповых чатов по каналам (индекс канала → сообщения)
    @Published public var channelMessages: [Int32: [ChatMessage]] = [:]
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
    /// Вручную заданная позиция своей ноды: жёсткий приоритет на карте,
    /// пока не сброшена через removeFixedPosition()
    @Published public var manualPosition: ManualPosition?
    /// Нода, подсвеченная в sidebar: выделение сохраняется при открытии карты
    @Published public var highlightedNodeNum: UInt32?
    /// Текущие секции конфигурации рации (заполняются из дампа config)
    @Published public var bluetoothConfig: Config.BluetoothConfig?
    @Published public var loraConfig: Config.LoRaConfig?
    @Published public var positionConfig: Config.PositionConfig?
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
    /// packetID → номер узла собеседника (для обновления статуса доставки)
    private var pendingAcks: [UInt32: UInt32] = [:]
    /// packetID → описание админ-запроса (для корреляции ACK/NAK на set_channel и пр.)
    private var adminRequests: [UInt32: String] = [:]
    private var reconnectTask: Task<Void, Never>?
    private var lastConnectedDevice: DiscoveredDevice?
    private var cancellables = Set<AnyCancellable>()

    public init() {
        let archive = store.load()
        conversations = archive.direct
        channelMessages = archive.channels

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
                case .map:
                    break // карта открыта — выделение ноды сохраняем
                default:
                    self.highlightedNodeNum = nil
                }
            }
            .store(in: &cancellables)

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
            msg.want_ack = true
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
        pendingAcks[packetID] = nodeNum
        appendMessage(ChatMessage(packetID: packetID,
                                  fromNode: myNodeNum,
                                  text: trimmed,
                                  date: Date(),
                                  isIncoming: false,
                                  status: .sending,
                                  channelIndex: Int32(channel),
                                  replyID: replyToID),
                      to: nodeNum)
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

    /// Общая отправка AdminMessage локальной рации (доверенный local admin, from==0).
    /// Секции set_config заменяются ЦЕЛИКОМ, поэтому вызывающий обязан передавать
    /// полную изменённую копию секции (copy-modify-send).
    private func sendAdminMessage(_ admin: AdminMessage, description: String) {
        guard state == .connected, myNodeNum != 0 else {
            lastError = "Рация не подключена"
            return
        }
        guard let adminBytes = try? admin.serializedData() else {
            lastError = "Ошибка сериализации AdminMessage"
            return
        }
        var data = DataMessage()
        data.portnum = .adminApp
        data.payload = adminBytes
        data.wantResponse = true

        var packet = MeshPacket()
        let packetID = UInt32.random(in: 1...UInt32.max)
        packet.id = packetID
        packet.to = myNodeNum
        packet.channel = 0
        packet.wantAck = false
        packet.decoded = data

        var toRadio = ToRadio()
        toRadio.payloadVariant = .packet(packet)

        do {
            let bytes = try toRadio.serializedData()
            adminRequests[packetID] = description
            ble.send(bytes)
            Diagnostics.log("admin: \(description) [SwiftProtobuf]")
            statusText = "Сохраняю настройки на рации…"
            scheduleConfigRefresh()
        } catch {
            lastError = "Ошибка отправки admin-пакета: \(error.localizedDescription)"
        }
    }

    /// Имя узла (owner): AdminMessage{set_owner}. Текущий id сохраняем без изменений.
    public func setDeviceOwnerNames(longName: String, shortName: String) {
        var owner = User()
        owner.id = nodes[myNodeNum]?.userID ?? ""
        owner.longName = longName
        owner.shortName = shortName
        var admin = AdminMessage()
        admin.payloadVariant = .setOwner(owner)
        sendAdminMessage(admin, description: "set_owner '\(longName)'/'\(shortName)'")
    }

    /// Bluetooth: режим спаривания (+ фиксированный PIN). Bluetooth оставляем включённым.
    public func setBluetoothPairing(mode: Int32, fixedPin: UInt32) {
        guard let current = bluetoothConfig else {
            lastError = "Конфигурация Bluetooth ещё не загружена"
            return
        }
        var bt = current
        bt.mode = Config.BluetoothConfig.PairingMode(rawValue: Int(mode)) ?? bt.mode
        bt.fixedPin = fixedPin
        bt.enabled = true
        var config = Config()
        config.payloadVariant = .bluetooth(bt)
        var admin = AdminMessage()
        admin.payloadVariant = .setConfig(config)
        sendAdminMessage(admin, description: "set_config bluetooth mode=\(mode)")
    }

    /// LoRa: регион, modem preset, hop limit. Полная копия текущей секции.
    public func setLoRa(region: Int32, modemPreset: Int32, hopLimit: UInt32) {
        guard var lora = loraConfig else {
            lastError = "Конфигурация LoRa ещё не загружена"
            return
        }
        lora.region = Config.LoRaConfig.RegionCode(rawValue: Int(region)) ?? lora.region
        lora.modemPreset = Config.LoRaConfig.ModemPreset(rawValue: Int(modemPreset)) ?? lora.modemPreset
        lora.hopLimit = hopLimit
        var config = Config()
        config.payloadVariant = .lora(lora)
        var admin = AdminMessage()
        admin.payloadVariant = .setConfig(config)
        sendAdminMessage(admin, description: "set_config lora region=\(region) preset=\(modemPreset) hop=\(hopLimit)")
    }

    /// Фиксированные координаты рации: AdminMessage{set_fixed_position}.
    /// Прошивка включает fixed_position и распространяет новую позицию в mesh-сеть.
    public func setFixedPosition(latitude: Double, longitude: Double, altitude: Int32?) {
        guard latitude >= -90, latitude <= 90,
              longitude >= -180, longitude <= 180 else {
            lastError = "Координаты вне диапазона (широта ±90, долгота ±180)"
            return
        }
        var position = Position()
        position.latitudeI = Int32((latitude * 1e7).rounded())
        position.longitudeI = Int32((longitude * 1e7).rounded())
        if let altitude {
            position.altitude = altitude
        }
        position.time = UInt32(Date().timeIntervalSince1970)

        var admin = AdminMessage()
        admin.payloadVariant = .setFixedPosition(position)

        // Жёсткая фиксация: пока пользователь не сбросит позицию,
        // входящие broadcast-координаты своей ноды её не переопределяют
        manualPosition = ManualPosition(latitude: latitude, longitude: longitude, altitude: altitude)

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
        sendAdminMessage(admin, description: String(format: "set_fixed_position %.5f,%.5f", latitude, longitude))
    }

    /// Сброс фиксированных координат: AdminMessage{remove_fixed_position}
    public func removeFixedPosition() {
        // Снимаем жёсткую локальную фиксацию — снова принимаем broadcast-позиции
        if manualPosition != nil {
            manualPosition = nil
            Diagnostics.log("position: manual lock released")
        }
        var admin = AdminMessage()
        admin.payloadVariant = .removeFixedPosition(true)
        sendAdminMessage(admin, description: "remove_fixed_position")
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
            lastError = nil
            pairingModeText = nil
            pairingIsOpen = false
            firmwareVersion = nil
            configPacketsReceived = 0
            nodeInfoCount = 0
            nodes.removeAll()
            deviceInfo = DeviceInfo(name: connectedDeviceName ?? "Meshtastic",
                                    connectedAt: Date())
            bluetoothConfig = nil
            loraConfig = nil
            requestConfig()
            statusText = "Подключено. Запрашиваю базу узлов…"
            startConfigRetry()
        } else {
            configRetryTask?.cancel()
            configReady = false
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

    private func handleFromRadioBytes(_ data: Data) {
        let fromRadio: FromRadio
        do {
            fromRadio = try FromRadio(serializedBytes: data)
        } catch {
            Diagnostics.log("MeshClient: bad FromRadio: \(error)")
            return
        }

        if !configReady {
            configPacketsReceived += 1
            statusText = "Загружаю базу узлов… (\(configPacketsReceived) пакетов)"
            Diagnostics.log("FromRadio: \(Self.variantName(fromRadio.payloadVariant))")
        }

        switch fromRadio.payloadVariant {
        case .myInfo(let info):
            Diagnostics.log("MeshSession: my_info, my_node_num=\(info.myNodeNum)")
            myNodeNum = info.myNodeNum
            deviceInfo.nodeNum = info.myNodeNum
            deviceInfo.rebootCount = info.rebootCount
            deviceInfo.nodedbCount = info.nodedbCount
            deviceInfo.firmwareEdition = Self.firmwareEditionLabel(info.firmwareEdition)
            if !info.deviceID.isEmpty {
                deviceInfo.deviceID = info.deviceID.map { String(format: "%02x", $0) }.joined()
            }
            if nodes[myNodeNum] == nil {
                nodes[myNodeNum] = MeshNode(num: myNodeNum, longName: "", shortName: "",
                                            userID: String(format: "!%08x", myNodeNum), lastHeard: nil)
            }

        case .nodeInfo(let info):
            var node = nodes[info.num] ?? MeshNode(num: info.num, longName: "", shortName: "",
                                                   userID: String(format: "!%08x", info.num),
                                                   lastHeard: nil)
            if !info.user.longName.isEmpty { node.longName = info.user.longName }
            if !info.user.shortName.isEmpty { node.shortName = info.user.shortName }
            if !info.user.id.isEmpty { node.userID = info.user.id }
            if info.lastHeard > 0 { node.lastHeard = Date(timeIntervalSince1970: TimeInterval(info.lastHeard)) }
            if info.channel > 0 { node.channel = info.channel }

            // Полная информация о ноде
            if info.hasPosition {
                let p = info.position
                // Жёстко заданная вручную позиция своей ноды приоритетнее broadcast
                let ownNodeLocked = (info.num == myNodeNum && manualPosition != nil)
                if p.hasLatitudeI, p.hasLongitudeI, !ownNodeLocked {
                    node.latitude = Double(p.latitudeI) / 1e7
                    node.longitude = Double(p.longitudeI) / 1e7
                    if info.num == myNodeNum {
                        Diagnostics.log(String(format: "nodeinfo: own node position → %.6f, %.6f",
                                               node.latitude ?? 0, node.longitude ?? 0))
                    }
                } else if ownNodeLocked, p.hasLatitudeI, p.hasLongitudeI {
                    Diagnostics.log("nodeinfo: own node position IGNORED (manual lock)")
                }
                if p.hasAltitude, !ownNodeLocked { node.altitude = p.altitude }
            }
            if info.snr != 0 { node.snr = info.snr }
            if info.hasHopsAway { node.hopsAway = info.hopsAway }
            node.viaMqtt = info.viaMqtt
            if info.hasDeviceMetrics {
                let dm = info.deviceMetrics
                if dm.hasBatteryLevel { node.batteryLevel = dm.batteryLevel }
                if dm.hasVoltage { node.voltage = dm.voltage }
                if dm.channelUtilization > 0 { node.channelUtilization = dm.channelUtilization }
                if dm.airUtilTx > 0 { node.airUtilTx = dm.airUtilTx }
            }
            if info.user.hwModel != .unset {
                node.hwModelText = String(describing: info.user.hwModel)
            }
            node.roleText = Self.roleLabel(info.user.role)
            nodes[info.num] = node
            nodeInfoCount += 1

        case .channel(let channel):
            let name = channel.settings.name
            let role = channel.role
            Diagnostics.log("MeshSession: channel proto: index=\(channel.index) role=\(role.rawValue) hasSettings=\(channel.hasSettings) name='\(name)' pskSize=\(channel.settings.psk.count)")
            // Сохраняем все слоты (включая disabled) — нужны для поиска свободного индекса
            channels[channel.index] = ChannelInfo(index: channel.index,
                                                  name: name.isEmpty ? "channel \(channel.index)" : name,
                                                  uplinkEnabled: true,
                                                  roleRaw: Int32(role.rawValue),
                                                  pskSize: channel.settings.psk.count,
                                                  psk: channel.settings.psk)

        case .configCompleteID(let id):
            Diagnostics.log("MeshSession: config_complete_id=\(id), ожидали \(wantConfigID), узлов=\(nodes.count), nodeInfo=\(nodeInfoCount), каналов=\(channels.count)")
            // Терпим несовпадение ID (например, после ретрая) — конфигурация получена
            configReady = true
            configRetryTask?.cancel()
            statusText = "Готов к работе"
            lastError = nil

        case .config(let config):
            // Дамп присылает секции конфигурации отдельными FromRadio.config
            switch config.payloadVariant {
            case .bluetooth(let bt):
                bluetoothConfig = bt
                Diagnostics.log("MeshSession: config bluetooth, mode=\(bt.mode.rawValue) fixedPin=\(bt.fixedPin)")
                pairingModeText = Self.pairingModeLabel(bt.mode)
                pairingIsOpen = (bt.mode == .noPin)
                deviceInfo.pairingModeText = Self.pairingModeLabel(bt.mode)
                deviceInfo.pairingIsOpen = (bt.mode == .noPin)
            case .lora(let lora):
                loraConfig = lora
                Diagnostics.log("MeshSession: config lora, region=\(lora.region.rawValue) preset=\(lora.modemPreset.rawValue) hopLimit=\(lora.hopLimit)")
            case .position(let position):
                positionConfig = position
            default:
                break // device/power/network/display/security/device_ui — не редактируем
            }

        case .metadata(let metadata):
            if !metadata.firmwareVersion.isEmpty {
                firmwareVersion = metadata.firmwareVersion
                deviceInfo.firmwareVersion = metadata.firmwareVersion
                Diagnostics.log("MeshSession: metadata, firmware=\(metadata.firmwareVersion)")
            }

        case .packet(let packet):
            handleMeshPacket(packet)

        default:
            break // logRecord, queueStatus, fileInfo и пр. — не для MVP
        }
    }

    private static func pairingModeLabel(_ mode: Config.BluetoothConfig.PairingMode) -> String {
        switch mode {
        case .randomPin: return "Random PIN (показывается на экране рации)"
        case .fixedPin:  return "Fixed PIN"
        case .noPin:     return "No PIN — открытый API (Just Works)"
        case .UNRECOGNIZED(let raw): return "Неизвестный режим (\(raw))"
        @unknown default: return "Неизвестный режим"
        }
    }

    private static func firmwareEditionLabel(_ edition: FirmwareEdition) -> String? {
        switch edition {
        case .vanilla: return "Vanilla (официальная)"
        case .openSauce: return "Open Sauce"
        case .smartCitizen: return "Smart Citizen"
        case .defcon: return "DefCon"
        case .burningMan: return "Burning Man"
        case .hamvention: return "Hamvention"
        case .UNRECOGNIZED(let raw): return "Выпуск \(raw)"
        @unknown default: return nil
        }
    }

    private static func roleLabel(_ role: Config.DeviceConfig.Role) -> String? {
        switch role {
        case .client: return "Client"
        case .clientMute: return "Client (mute)"
        case .router: return "Router"
        case .routerClient: return "Router (client)"
        case .routerLate: return "Router (late)"
        case .repeater: return "Repeater"
        case .tracker: return "Tracker"
        case .sensor: return "Sensor"
        case .tak: return "TAK"
        case .takTracker: return "TAK Tracker"
        case .clientHidden: return "Client (hidden)"
        case .lostAndFound: return "Lost & Found"
        case .UNRECOGNIZED(let raw): return "Неизвестная (\(raw))"
        @unknown default: return "Неизвестная"
        }
    }

    private static func variantName(_ variant: FromRadio.OneOf_PayloadVariant?) -> String {
        switch variant {
        case .none: return "none"
        case .some(.packet): return "packet"
        case .some(.myInfo): return "myInfo"
        case .some(.nodeInfo): return "nodeInfo"
        case .some(.config): return "config"
        case .some(.logRecord): return "logRecord"
        case .some(.configCompleteID): return "configCompleteID"
        case .some(.rebooted): return "rebooted"
        case .some(.moduleConfig): return "moduleConfig"
        case .some(.channel): return "channel"
        case .some(.queueStatus): return "queueStatus"
        case .some(.xmodemPacket): return "xmodemPacket"
        case .some(.metadata): return "metadata"
        case .some(.mqttClientProxyMessage): return "mqttClientProxyMessage"
        case .some(.fileInfo): return "fileInfo"
        case .some(.clientNotification): return "clientNotification"
        case .some(.deviceuiConfig): return "deviceuiConfig"
        case .some(.lockdownStatus): return "lockdownStatus"
        case .some(.regionPresets): return "regionPresets"
        case .some(.displayFrame): return "displayFrame"
        case .some(.displayPalette): return "displayPalette"
        @unknown default: return "unknown"
        }
    }

    private func handleMeshPacket(_ packet: MeshPacket) {
        guard let decoded = packet.decodedOptional else { return }

        switch decoded.portnum {
        case .textMessageApp:
            // Входящий текст. Прошивка расшифровала его за нас.
            guard packet.from != myNodeNum else { return }
            guard let text = String(data: decoded.payload, encoding: .utf8) else { return }
            let msg = ChatMessage(packetID: packet.id,
                                  fromNode: packet.from,
                                  text: text,
                                  date: Date(),
                                  isIncoming: true,
                                  status: .delivered,
                                  channelIndex: Int32(packet.channel),
                                  replyID: decoded.replyID != 0 ? decoded.replyID : nil)
            if packet.to == Self.broadcastAddr {
                // Групповое сообщение — в чат канала
                appendChannelMessage(msg, channel: Int32(packet.channel))
            } else {
                appendMessage(msg, to: packet.from)
            }

        case .positionApp:
            // Позиционный broadcast — обновляем свою ноду авторитетными
            // координатами от рации (после set_fixed_position прошивка
            // шлёт sendOurPosition)
            if packet.from == myNodeNum, myNodeNum != 0, manualPosition == nil,
               let pos = try? Position(serializedBytes: decoded.payload),
               pos.hasLatitudeI, pos.hasLongitudeI,
               var myNode = nodes[myNodeNum] {
                myNode.latitude = Double(pos.latitudeI) / 1e7
                myNode.longitude = Double(pos.longitudeI) / 1e7
                if pos.hasAltitude { myNode.altitude = pos.altitude }
                myNode.lastHeard = Date()
                nodes[myNodeNum] = myNode
                Diagnostics.log(String(format: "position: own node updated from POSITION_APP → %.6f, %.6f",
                                       myNode.latitude ?? 0, myNode.longitude ?? 0))
            }

        case .routingApp:
            // ACK/NAK на наш пакет: decoded.requestID — id исходного пакета
            let requestID = decoded.requestID
            var errorReason: Int?
            if !decoded.payload.isEmpty,
               let routing = try? Routing(serializedBytes: decoded.payload) {
                if case .errorReason(let reason)? = routing.variant {
                    errorReason = reason.rawValue
                }
            }
            // Админ-запрос (set_channel и т.п.)
            if let adminDesc = adminRequests[requestID] {
                adminRequests.removeValue(forKey: requestID)
                if let errorReason, errorReason != 0 {
                    Diagnostics.log("admin NAK (\(adminDesc)): \(routingErrorText(errorReason))")
                    lastError = "Рация отклонила настройку (\(adminDesc)): \(routingErrorText(errorReason))"
                    statusText = "Ошибка сохранения канала"
                } else {
                    Diagnostics.log("admin ACK (\(adminDesc))")
                    statusText = "Канал сохранён"
                }
                return
            }
            guard let nodeNum = pendingAcks[requestID] else { return }
            if let errorReason, errorReason != 0 {
                let isRemote = packet.from != myNodeNum
                let source = packet.from == myNodeNum ? "ЛОКАЛЬНЫЙ (наша рация)" :
                             (packet.from == nodeNum ? "УДАЛЁННЫЙ (нода-получатель)" : "unknown")
                Diagnostics.log("routing NAK для пакета \(requestID): \(routingErrorText(errorReason)), источник: \(source), from=\(packet.from)")
                // Удалённый NO_CHANNEL = получатель не принял пакет: каналы/ключи не совпадают
                let note: String
                if isRemote, errorReason == 6 {
                    note = "получатель отклонил: канал/ключ не совпадают"
                } else {
                    note = routingErrorText(errorReason)
                }
                updateMessageStatus(requestID, to: nodeNum, status: .failed, note: note)
            } else {
                Diagnostics.log("routing ACK для пакета \(requestID)")
                updateMessageStatus(requestID, to: nodeNum, status: .delivered)
            }
            pendingAcks.removeValue(forKey: requestID)

        case .adminApp:
            // Ответ рации на админ-запрос (get_channel_response, config-ответы и т.п.)
            if let admin = try? AdminMessage(serializedBytes: decoded.payload) {
                Diagnostics.log("admin response: variant=\(admin.payloadVariant != nil), \(decoded.payload.count) bytes")
            }

        default:
            break // position, nodeinfo и т.п. — позже
        }
    }

    // MARK: Conversation helpers

    private func appendMessage(_ message: ChatMessage, to nodeNum: UInt32) {
        conversations[nodeNum, default: []].append(message)
        if conversations[nodeNum]!.count > 500 {
            conversations[nodeNum] = Array(conversations[nodeNum]!.suffix(500))
        }
        persist()
    }

    private func appendChannelMessage(_ message: ChatMessage, channel: Int32) {
        channelMessages[channel, default: []].append(message)
        if channelMessages[channel]!.count > 500 {
            channelMessages[channel] = Array(channelMessages[channel]!.suffix(500))
        }
        persist()
    }

    private func updateMessageStatus(_ packetID: UInt32, to nodeNum: UInt32,
                                     status: MessageStatus, note: String? = nil) {
        guard var messages = conversations[nodeNum],
              let idx = messages.lastIndex(where: { $0.packetID == packetID && !$0.isIncoming })
        else { return }
        messages[idx].status = status
        if let note { messages[idx].text += " (\(note))" }
        conversations[nodeNum] = messages
        persist()
    }

    private func persist() {
        store.save(direct: conversations, channels: channelMessages)
    }
}

// MARK: - Helpers

private extension MeshPacket {
    /// SwiftProtobuf для oneof даёт computed-свойство decoded с дефолтом;
    /// здесь нужно отличать "передан decoded" от "пустой DataMessage".
    var decodedOptional: DataMessage? {
        if case .decoded(let d)? = payloadVariant { return d }
        return nil
    }
}
