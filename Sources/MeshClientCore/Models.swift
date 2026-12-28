import Foundation

/// Узел mesh-сети
public struct MeshNode: Identifiable, Hashable {
    public let num: UInt32
    public var longName: String
    public var shortName: String
    public var userID: String
    public var lastHeard: Date?
    /// Канал узла из NodeInfo.channel (0 = неизвестен)
    public var channel: UInt32
    // Детали из NodeInfo (заполняются по мере поступления)
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Int32?
    public var snr: Float?
    public var hopsAway: UInt32?
    public var batteryLevel: UInt32?
    public var voltage: Float?
    public var channelUtilization: Float?
    public var airUtilTx: Float?
    /// Аптайм ноды (DeviceMetrics.uptime_seconds, секунды)
    public var uptimeSeconds: UInt32?
    /// Последняя телеметрия (окружение/питание + время пакета)
    public var telemetry: NodeTelemetry?
    /// Маршрут до ноды через mesh (TRACEROUTE_APP RouteDiscovery.route)
    public var tracerouteRoute: [UInt32]?
    /// Когда запрошен/получен маршрут
    public var tracerouteAt: Date?
    /// Причина, по которой маршрут не построен (traceroute NAK)
    public var tracerouteError: String?
    /// Идёт построение маршрута (запрос отправлен, ответ ещё не пришёл)
    public var traceroutePending = false
    /// Уровень приёма ноды: SNR пакета-ответа ноды (rx_snr), измеренный
    /// нашим радио при приёме («ping»: POSITION_APP + want_response/want_ack)
    public var rxLevelSnr: Float?
    /// Уровень приёма ноды: RSSI пакета-ответа ноды (rx_rssi), дБм,
    /// измеренный нашим радио (основа грубой оценки дальности)
    public var rxLevelRssi: Int?
    /// Когда в последний раз запрошен/измерен уровень приёма
    public var rxLevelAt: Date?
    /// Причина, по которой уровень приёма не измерен (таймаут/локальный NAK)
    public var rxLevelError: String?
    /// Идёт запрос уровня приёма (запрос отправлен, ответ ещё не пришёл)
    public var rxLevelPending = false
    public var hwModelText: String?
    public var roleText: String?
    public var viaMqtt = false

    public init(num: UInt32, longName: String, shortName: String, userID: String,
                lastHeard: Date?, channel: UInt32 = 0) {
        self.num = num
        self.longName = longName
        self.shortName = shortName
        self.userID = userID
        self.lastHeard = lastHeard
        self.channel = channel
    }

    public var id: UInt32 { num }

    /// Короткий человекочитаемый ID вида !a1b2c3d4
    public var nodeIDString: String {
        String(format: "!%08x", num)
    }

    public var displayName: String {
        longName.isEmpty ? nodeIDString : longName
    }

    /// Есть ли реальная геопозиция: координаты заданы и это не (0,0) —
    /// «null island» = GPS без фикса / позиция не задана (единая проверка
    /// для списка, карточки ноды, карты и расстояний; паритет с Android
    /// и macOS MapView: «нулевая позиция = не задана»)
    public var hasValidPosition: Bool {
        guard let latitude, let longitude else { return false }
        return !(latitude == 0 && longitude == 0)
    }

    /// Нода «в эфире»: её nodeinfo со свежим lastHeard слышен за заданное окно
    public func isRecentlyHeard(window: TimeInterval = 3600, now: Date = Date()) -> Bool {
        guard let lastHeard else { return false }
        return lastHeard > now.addingTimeInterval(-window)
    }

    /// Нода «застарела»: не слышали дольше окна (по умолчанию час) или
    /// lastHeard неизвестен — подсказка свежести цели для трассировки
    public func isStaleHeard(window: TimeInterval = 3600, now: Date = Date()) -> Bool {
        guard let lastHeard else { return true }
        return lastHeard <= now.addingTimeInterval(-window)
    }

    /// Возраст lastHeard по-человечески («26 мин», «1 ч 20 мин», «2 д 3 ч»);
    /// nil — lastHeard неизвестен
    public func lastHeardAgeText(now: Date = Date()) -> String? {
        guard let lastHeard else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(lastHeard)))
        switch seconds {
        case ..<60: return "только что"
        case ..<3600: return "\(seconds / 60) мин"
        case ..<86400: return "\(seconds / 3600) ч \(seconds % 3600 / 60) мин"
        default: return "\(seconds / 86400) д \(seconds % 86400 / 3600) ч"
        }
    }

    /// Текст уровня батареи по правилам Meshtastic (101 = USB, 1001 = неизвестно)
    public var batteryText: String? {
        guard let batteryLevel else { return nil }
        switch batteryLevel {
        case 101: return "Питание USB"
        case 1001: return "Неизвестно"
        case 0...100: return "\(batteryLevel)%"
        default: return String(batteryLevel)
        }
    }
}

/// Телеметрия узла из TELEMETRY_APP-пакетов (telemetry.proto).
/// Вариант DeviceMetrics пишется в общие поля MeshNode (batteryLevel/
/// voltage/channelUtilization/airUtilTx/uptimeSeconds); здесь хранятся
/// окружение (EnvironmentMetrics) и питание (PowerMetrics) + время
/// последнего пакета.
public struct NodeTelemetry: Hashable {
    /// Время последнего TELEMETRY_APP-пакета этой ноды
    public var updatedAt: Date
    // EnvironmentMetrics
    public var temperature: Float?   // °C
    public var humidity: Float?      // %
    public var pressure: Float?      // гПа
    public var gasResistance: Float? // МОм
    public var envVoltage: Float?    // В (напряжение питания датчика)
    public var current: Float?       // А
    public var iaq: UInt32?          // индекс воздуха (0–500)
    // PowerMetrics (каналы 1–3)
    public var ch1Voltage: Float?
    public var ch1Current: Float?
    public var ch2Voltage: Float?
    public var ch2Current: Float?
    public var ch3Voltage: Float?
    public var ch3Current: Float?

    public init(updatedAt: Date = Date()) {
        self.updatedAt = updatedAt
    }

    /// Есть ли хотя бы одна метрика окружения
    public var hasEnvironment: Bool {
        temperature != nil || humidity != nil || pressure != nil
            || gasResistance != nil || envVoltage != nil || current != nil || iaq != nil
    }

    /// Есть ли хотя бы один канал PowerMetrics
    public var hasPower: Bool {
        ch1Voltage != nil || ch1Current != nil || ch2Voltage != nil
            || ch2Current != nil || ch3Voltage != nil || ch3Current != nil
    }
}

/// Статус исходящего сообщения
public enum MessageStatus: String, Codable {
    case sending   // отправлено в рацию, ждём ACK
    case delivered // получены ACK/подтверждение маршрутизации
    case failed    // NAK / ошибка маршрутизации
}

/// Сообщение чата с узлом
public struct ChatMessage: Identifiable, Hashable, Codable {
    /// id пакета meshtastic (для корреляции ACK)
    public var packetID: UInt32
    /// node-отправителя (наш узел — myNodeNum)
    public var fromNode: UInt32
    public var text: String
    public var date: Date
    public var isIncoming: Bool
    public var status: MessageStatus
    public var channelIndex: Int32
    /// id пакета сообщения, на которое это ответ (Data.reply_id; nil — обычный)
    public var replyID: UInt32? = nil
    /// Геопозиция (сообщение POSITION_APP): широта/долгота в градусах и
    /// высота в метрах; nil — обычное текстовое сообщение. У сообщения
    /// геопозиции text — человекочитаемые координаты («📍 55.75234,
    /// 37.61567 · 120 м»): поиск, копирование и пересылка работают как
    /// обычно. Опциональные поля с дефолтом — старые файлы chats.json
    /// (без полей) декодируются без изменений
    public var latitude: Double? = nil
    public var longitude: Double? = nil
    public var altitude: Int32? = nil

    /// Явный публичный инициализатор (зеркалит memberwise): сообщения
    /// строятся и из других модулей — тесты экспорта истории (MeshCTests),
    /// паритет с Android (дата-класс с дефолтами)
    public init(packetID: UInt32, fromNode: UInt32, text: String, date: Date,
                isIncoming: Bool, status: MessageStatus, channelIndex: Int32,
                replyID: UInt32? = nil, latitude: Double? = nil,
                longitude: Double? = nil, altitude: Int32? = nil) {
        self.packetID = packetID
        self.fromNode = fromNode
        self.text = text
        self.date = date
        self.isIncoming = isIncoming
        self.status = status
        self.channelIndex = channelIndex
        self.replyID = replyID
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }

    public var id: String {
        "\(fromNode)-\(packetID)-\(date.timeIntervalSince1970)"
    }

    /// Сообщение — геопозиция (POSITION_APP): тап открывает карту с точкой
    public var isLocation: Bool { latitude != nil && longitude != nil }
}

/// Точка на карте (фокус по тапу на сообщение геопозиции): координаты
/// в градусах. MapView центрируется на ней и рисует маркер
public struct MapPoint: Hashable, Codable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Информация о канале (из Channel settings)
public struct ChannelInfo: Hashable {
    public let index: Int32
    public let name: String
    public let uplinkEnabled: Bool
    /// Role как сырой код: 0=disabled, 1=primary, 2=secondary
    public let roleRaw: Int32
    /// Размер PSK: 0 — без шифрования, 1 — дефолтный ключ Meshtastic, >1 — свой ключ
    public let pskSize: Int
    /// Полный PSK канала (для редактирования)
    public let psk: Data
    /// PSK известен (пришёл из config-дампа рации). false — канал восстановлен
    /// из БД (имена/роли персистятся без PSK — 0.13.1): PSK-аудит молчит,
    /// иначе ложное «без шифрования» для канала с неизвестным ключом
    public let pskKnown: Bool

    public var isDisabled: Bool { roleRaw == 0 }
    public var isPrimary: Bool { roleRaw == 1 }
    public var keyKindText: String {
        if pskSize == 0 { return "без шифрования" }
        if pskSize == 1 { return "дефолтный ключ" }
        return "свой ключ"
    }

    public init(index: Int32, name: String, uplinkEnabled: Bool, roleRaw: Int32,
                pskSize: Int = 0, psk: Data = Data(), pskKnown: Bool = true) {
        self.index = index
        self.name = name
        self.uplinkEnabled = uplinkEnabled
        self.roleRaw = roleRaw
        self.pskSize = pskSize
        self.psk = psk
        self.pskKnown = pskKnown
    }
}

/// PSK-аудит канала (0.13.0 §1): классификация ключа — публичные/дефолтные
/// ключи читаемы и письменны любым участником сети (дефолтный ключ Meshtastic
/// 0x01, base64 "AQ==", лежит в исходниках прошивки). Паритет с Android
/// PskAuditCheck: тексты предупреждений и векторы классификации — общие
/// (контракт: Tests/Scenarios/README.md «Аудит PSK»).
public enum PskAudit: String {
    case none       // Без шифрования
    case defaultKey // Дефолтный ключ Meshtastic (0x01) — публичный
    case weak       // Слабый ключ (1 байт, весь нулевой)
    case ok         // Свой ключ

    public static func audit(_ psk: Data) -> PskAudit {
        if psk.isEmpty { return .none }
        if psk.count == 1 {
            return psk[psk.startIndex] == 0x01 ? .defaultKey : .weak
        }
        if psk.allSatisfy({ $0 == 0 }) { return .weak }
        return .ok
    }

    /// Текст предупреждения (nil — свой ключ, предупреждения нет).
    public static func warning(_ psk: Data) -> String? {
        switch audit(psk) {
        case .none:
            return "Канал без шифрования — любой в сети прочтёт трафик. Задайте PSK."
        case .defaultKey:
            return "Публичный дефолтный ключ (AQ==) — любой может читать и писать в канал. Задайте свой PSK (16 или 32 байта)."
        case .weak:
            return "Слабый ключ (1 байт или нули) — задайте случайный PSK 16 или 32 байта."
        case .ok:
            return nil
        }
    }
}

public extension ChannelInfo {
    /// Классификация PSK канала (0.13.0 §1)
    var pskAudit: PskAudit { PskAudit.audit(psk) }
    /// Предупреждение о типе ключа (nil — свой ключ)
    /// Предупреждение о типе ключа; nil — свой ключ ИЛИ PSK неизвестен
    /// (канал из БД без PSK — 0.13.1: ложное «без шифрования» недопустимо)
    var pskWarning: String? { pskKnown ? PskAudit.warning(psk) : nil }
}

/// Вручную заданная позиция своей ноды.
/// Пока не сброшена (removeFixedPosition), имеет жёсткий приоритет:
/// входящие nodeinfo/POSITION_APP не переопределяют её на карте.
/// Ручная (фиксированная) позиция своей ноды. Codable — персистится
/// в ChatStore (координаты из настроек переживают перезапуск приложения)
public struct ManualPosition: Hashable, Codable {
    public var latitude: Double
    public var longitude: Double
    public var altitude: Int32?

    public init(latitude: Double, longitude: Double, altitude: Int32? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }
}

/// Tapback-реакция: TEXT_MESSAGE с Data.emoji=1 и reply_id (формат
/// проверен по web/Android-клиентам Meshtastic).
public struct Reaction: Hashable, Codable {
    /// Эмодзи (payload пакета, UTF-8)
    public var emoji: String
    /// Нода-отправитель реакции
    public var fromNode: UInt32
    /// id пакета-реакции (для корреляции ACK/NAK)
    public var packetID: UInt32
    public var date: Date
    /// Статус доставки (для своей реакции: sending/delivered/failed)
    public var status: MessageStatus

    public init(emoji: String, fromNode: UInt32, packetID: UInt32,
                date: Date, status: MessageStatus = .delivered) {
        self.emoji = emoji
        self.fromNode = fromNode
        self.packetID = packetID
        self.date = date
        self.status = status
    }
}

/// Агрегированная реакция для UI: один «чип» на эмодзи.
public struct ReactionChip: Hashable, Identifiable {
    /// Нормализованный эмодзи (без U+FE0F) — id чипа
    public var id: String
    public var emoji: String
    /// Число уникальных нод, отреагировавших этим эмодзи
    public var count: Int
    /// Есть ли моя реакция (подсвечивается акцентом)
    public var mine: Bool
    /// Статус доставки моей реакции
    public var myStatus: MessageStatus?
}

/// Bluetooth-настройки рации (сырые значения из события MeshC)
public struct RadioBluetoothInfo: Hashable {
    /// 0 = случайный PIN, 1 = фиксированный PIN, 2 = без PIN
    public var modeRaw: Int32
    public var fixedPin: UInt32
    public var enabled: Bool

    public init(modeRaw: Int32, fixedPin: UInt32, enabled: Bool = true) {
        self.modeRaw = modeRaw
        self.fixedPin = fixedPin
        self.enabled = enabled
    }
}

/// LoRa-настройки рации (сырые значения из события MeshC)
public struct RadioLoraInfo: Hashable {
    /// raw-значение RegionCode (0=unset, 1=US, 3=EU_868, 9=RU, ...)
    public var regionRaw: Int32
    /// raw-значение ModemPreset (0=LongFast, 4=MediumFast, ...)
    public var modemPresetRaw: Int32
    public var hopLimit: UInt32
    // Полная секция LoRaConfig — для copy-modify-send (set_config заменяет
    // секцию целиком; нулевые значения на проводе опускаются, proto3)
    public var usePreset: Bool
    public var bandwidth: UInt32
    public var spreadFactor: UInt32
    public var codingRate: UInt32
    public var frequencyOffset: Float
    public var txEnabled: Bool
    public var txPower: Int32
    public var channelNum: UInt32
    public var overrideDutyCycle: Bool
    public var sx126xRxBoostedGain: Bool
    public var overrideFrequency: Float
    public var ignoreMqtt: Bool
    public var serialHalOnly: Bool
    public var transparentMode: Bool
    public var paFanDisabled: Bool
    public var femLnaMode: UInt32
    /// повторяющийся ignore_incoming (≤4)
    public var ignoreIncoming: [UInt32]
    public var configOkToMqtt: Bool

    public init(regionRaw: Int32, modemPresetRaw: Int32, hopLimit: UInt32,
                usePreset: Bool = false, bandwidth: UInt32 = 0,
                spreadFactor: UInt32 = 0, codingRate: UInt32 = 0,
                frequencyOffset: Float = 0, txEnabled: Bool = false,
                txPower: Int32 = 0, channelNum: UInt32 = 0,
                overrideDutyCycle: Bool = false, sx126xRxBoostedGain: Bool = false,
                overrideFrequency: Float = 0, ignoreMqtt: Bool = false,
                serialHalOnly: Bool = false, transparentMode: Bool = false,
                paFanDisabled: Bool = false, femLnaMode: UInt32 = 0,
                ignoreIncoming: [UInt32] = [], configOkToMqtt: Bool = false) {
        self.regionRaw = regionRaw
        self.modemPresetRaw = modemPresetRaw
        self.hopLimit = hopLimit
        self.usePreset = usePreset
        self.bandwidth = bandwidth
        self.spreadFactor = spreadFactor
        self.codingRate = codingRate
        self.frequencyOffset = frequencyOffset
        self.txEnabled = txEnabled
        self.txPower = txPower
        self.channelNum = channelNum
        self.overrideDutyCycle = overrideDutyCycle
        self.sx126xRxBoostedGain = sx126xRxBoostedGain
        self.overrideFrequency = overrideFrequency
        self.ignoreMqtt = ignoreMqtt
        self.serialHalOnly = serialHalOnly
        self.transparentMode = transparentMode
        self.paFanDisabled = paFanDisabled
        self.femLnaMode = femLnaMode
        self.ignoreIncoming = ignoreIncoming
        self.configOkToMqtt = configOkToMqtt
    }
}

/// Роль канала в редакторе (зеркалит Channel.Role)
public enum ChannelRole: Int32, CaseIterable, Identifiable {
    case disabled = 0
    case primary = 1
    case secondary = 2

    public var id: Int32 { rawValue }

    public var label: String {
        switch self {
        case .disabled: return "Отключён"
        case .primary: return "Primary"
        case .secondary: return "Secondary"
        }
    }
}

/// Выбор в sidebar: личный чат с узлом или групповой чат канала
public enum ChatSelection: Hashable {
    case node(UInt32)
    case channel(Int32)
    case device
    case map
}

/// Информация о подключённой рации (для панели «Устройство»)
public struct DeviceInfo {
    public var name: String
    public var nodeNum: UInt32?
    public var firmwareVersion: String?
    public var firmwareEdition: String?
    public var pairingModeText: String?
    public var pairingIsOpen: Bool
    public var rebootCount: UInt32?
    public var nodedbCount: UInt32?
    public var deviceID: String?
    public var connectedAt: Date?

    public init(name: String = "", nodeNum: UInt32? = nil, firmwareVersion: String? = nil,
                firmwareEdition: String? = nil, pairingModeText: String? = nil,
                pairingIsOpen: Bool = false, rebootCount: UInt32? = nil,
                nodedbCount: UInt32? = nil, deviceID: String? = nil, connectedAt: Date? = nil) {
        self.name = name
        self.nodeNum = nodeNum
        self.firmwareVersion = firmwareVersion
        self.firmwareEdition = firmwareEdition
        self.pairingModeText = pairingModeText
        self.pairingIsOpen = pairingIsOpen
        self.rebootCount = rebootCount
        self.nodedbCount = nodedbCount
        self.deviceID = deviceID
        self.connectedAt = connectedAt
    }
}

/// Вид редактируемого конфига модуля (admin.proto ModuleConfigType /
/// ConfigType). PositionConfig живёт в config.proto (Config{position}),
/// остальные — в module_config.proto (ModuleConfig{oneof}).
public enum ModuleConfigKind: String, CaseIterable, Identifiable {
    case telemetry
    case neighborInfo
    case storeForward
    case externalNotification
    case position

    public var id: String { rawValue }

    /// Русское имя для статусов/Diagnostics (паритет с Android)
    public var label: String {
        switch self {
        case .telemetry: return "Телеметрия"
        case .neighborInfo: return "Соседи (Neighbor Info)"
        case .storeForward: return "Хранение и пересылка"
        case .externalNotification: return "Внешнее уведомление"
        case .position: return "Позиционные биены"
        }
    }
}

/// Конфигурация модуля телеметрии (TelemetryConfig, module_config.proto).
/// Кэш сессии: загружается get_module_config-запросом; редактирование —
/// copy-modify-send (прошивка заменяет секцию целиком). Поля, отсутствующие
/// в ответе рации, — proto3-default (0/false).
public struct ModuleTelemetryConfig: Hashable {
    public var deviceUpdateInterval: UInt32        /* 1, c; 0 = не рассылать */
    public var environmentUpdateInterval: UInt32   /* 2, c */
    public var environmentMeasurementEnabled: Bool /* 3 */
    public var environmentScreenEnabled: Bool      /* 4 */
    public var environmentDisplayFahrenheit: Bool  /* 5 */
    public var airQualityEnabled: Bool             /* 6 */
    public var airQualityInterval: UInt32          /* 7, c */
    public var powerMeasurementEnabled: Bool       /* 8 */
    public var powerUpdateInterval: UInt32         /* 9, c */
    public var powerScreenEnabled: Bool            /* 10 */
    public var healthMeasurementEnabled: Bool      /* 11 */
    public var healthUpdateInterval: UInt32        /* 12, c */
    public var healthScreenEnabled: Bool           /* 13 */
    public var deviceTelemetryEnabled: Bool        /* 14 (прошивка ≥ 2.7.13) */
    public var airQualityScreenEnabled: Bool       /* 15 (прошивка ≥ 2.7.18) */

    public init(deviceUpdateInterval: UInt32 = 0, environmentUpdateInterval: UInt32 = 0,
                environmentMeasurementEnabled: Bool = false, environmentScreenEnabled: Bool = false,
                environmentDisplayFahrenheit: Bool = false, airQualityEnabled: Bool = false,
                airQualityInterval: UInt32 = 0, powerMeasurementEnabled: Bool = false,
                powerUpdateInterval: UInt32 = 0, powerScreenEnabled: Bool = false,
                healthMeasurementEnabled: Bool = false, healthUpdateInterval: UInt32 = 0,
                healthScreenEnabled: Bool = false, deviceTelemetryEnabled: Bool = false,
                airQualityScreenEnabled: Bool = false) {
        self.deviceUpdateInterval = deviceUpdateInterval
        self.environmentUpdateInterval = environmentUpdateInterval
        self.environmentMeasurementEnabled = environmentMeasurementEnabled
        self.environmentScreenEnabled = environmentScreenEnabled
        self.environmentDisplayFahrenheit = environmentDisplayFahrenheit
        self.airQualityEnabled = airQualityEnabled
        self.airQualityInterval = airQualityInterval
        self.powerMeasurementEnabled = powerMeasurementEnabled
        self.powerUpdateInterval = powerUpdateInterval
        self.powerScreenEnabled = powerScreenEnabled
        self.healthMeasurementEnabled = healthMeasurementEnabled
        self.healthUpdateInterval = healthUpdateInterval
        self.healthScreenEnabled = healthScreenEnabled
        self.deviceTelemetryEnabled = deviceTelemetryEnabled
        self.airQualityScreenEnabled = airQualityScreenEnabled
    }
}

/// Конфигурация модуля «соседи» (NeighborInfoConfig, module_config.proto).
/// Прошивка клампит updateInterval: < 14400 c (4 ч) → default 21600 c (6 ч).
public struct ModuleNeighborInfoConfig: Hashable {
    public var enabled: Bool            /* 1 */
    public var updateInterval: UInt32   /* 2, c; минимум 14400 */
    public var transmitOverLora: Bool   /* 3 */

    public init(enabled: Bool = false, updateInterval: UInt32 = 0,
                transmitOverLora: Bool = false) {
        self.enabled = enabled
        self.updateInterval = updateInterval
        self.transmitOverLora = transmitOverLora
    }
}

/// Конфигурация store-and-forward (StoreForwardConfig, module_config.proto)
public struct ModuleStoreForwardConfig: Hashable {
    public var enabled: Bool             /* 1 */
    public var heartbeat: Bool           /* 2 */
    public var records: UInt32           /* 3; 0 = 3/4 свободной PSRAM */
    public var historyReturnMax: UInt32  /* 4; 0 = 25 */
    public var historyReturnWindow: UInt32 /* 5, минут; 0 = 240 */
    public var isServer: Bool            /* 6 */

    public init(enabled: Bool = false, heartbeat: Bool = false, records: UInt32 = 0,
                historyReturnMax: UInt32 = 0, historyReturnWindow: UInt32 = 0,
                isServer: Bool = false) {
        self.enabled = enabled
        self.heartbeat = heartbeat
        self.records = records
        self.historyReturnMax = historyReturnMax
        self.historyReturnWindow = historyReturnWindow
        self.isServer = isServer
    }
}

/// Конфигурация внешнего уведомления (ExternalNotificationConfig,
/// module_config.proto): buzzer/вибро/звонок через GPIO или PWM.
public struct ModuleExternalNotificationConfig: Hashable {
    public var enabled: Bool               /* 1 */
    public var outputMs: UInt32            /* 2, мс; default 1000 */
    public var output: UInt32              /* 3, GPIO */
    public var active: Bool                /* 4 */
    public var alertMessage: Bool          /* 5 */
    public var alertBell: Bool             /* 6 */
    public var usePwm: Bool                /* 7 */
    public var outputVibra: UInt32         /* 8, GPIO */
    public var outputBuzzer: UInt32        /* 9, GPIO */
    public var alertMessageVibra: Bool     /* 10 */
    public var alertMessageBuzzer: Bool    /* 11 */
    public var alertBellVibra: Bool        /* 12 */
    public var alertBellBuzzer: Bool       /* 13 */
    public var nagTimeout: UInt32          /* 14, c; 0 = без повтора */
    public var useI2SAsBuzzer: Bool        /* 15 */

    public init(enabled: Bool = false, outputMs: UInt32 = 0, output: UInt32 = 0,
                active: Bool = false, alertMessage: Bool = false, alertBell: Bool = false,
                usePwm: Bool = false, outputVibra: UInt32 = 0, outputBuzzer: UInt32 = 0,
                alertMessageVibra: Bool = false, alertMessageBuzzer: Bool = false,
                alertBellVibra: Bool = false, alertBellBuzzer: Bool = false,
                nagTimeout: UInt32 = 0, useI2SAsBuzzer: Bool = false) {
        self.enabled = enabled
        self.outputMs = outputMs
        self.output = output
        self.active = active
        self.alertMessage = alertMessage
        self.alertBell = alertBell
        self.usePwm = usePwm
        self.outputVibra = outputVibra
        self.outputBuzzer = outputBuzzer
        self.alertMessageVibra = alertMessageVibra
        self.alertMessageBuzzer = alertMessageBuzzer
        self.alertBellVibra = alertBellVibra
        self.alertBellBuzzer = alertBellBuzzer
        self.nagTimeout = nagTimeout
        self.useI2SAsBuzzer = useI2SAsBuzzer
    }
}

/// Позиционные настройки рации (PositionConfig, config.proto — секция
/// Config{position}, НЕ ModuleConfig). Кэш сессии: приходит из config-дампа
/// и из ответа get_config{position}; редактирование — copy-modify-send
/// (прошивка заменяет секцию целиком и перезагружается).
public struct RadioPositionConfig: Hashable {
    public var positionBroadcastSecs: UInt32          /* 1, c */
    public var positionBroadcastSmartEnabled: Bool    /* 2 */
    public var fixedPosition: Bool                    /* 3 */
    public var gpsEnabled: Bool                       /* 4 */
    public var gpsUpdateInterval: UInt32              /* 5, c */
    public var gpsAttemptTime: UInt32                 /* 6, c */
    public var positionFlags: UInt32                  /* 7, битовая маска PositionFlags */
    public var rxGpio: UInt32                         /* 8 */
    public var txGpio: UInt32                         /* 9 */
    public var broadcastSmartMinimumDistance: UInt32  /* 10, м */
    public var broadcastSmartMinimumIntervalSecs: UInt32 /* 11, c */
    public var gpsEnGpio: UInt32                      /* 12 */
    public var gpsMode: UInt32                        /* 13: 0=disabled, 1=enabled */

    public init(positionBroadcastSecs: UInt32 = 0, positionBroadcastSmartEnabled: Bool = false,
                fixedPosition: Bool = false, gpsEnabled: Bool = false,
                gpsUpdateInterval: UInt32 = 0, gpsAttemptTime: UInt32 = 0,
                positionFlags: UInt32 = 0, rxGpio: UInt32 = 0, txGpio: UInt32 = 0,
                broadcastSmartMinimumDistance: UInt32 = 0,
                broadcastSmartMinimumIntervalSecs: UInt32 = 0,
                gpsEnGpio: UInt32 = 0, gpsMode: UInt32 = 0) {
        self.positionBroadcastSecs = positionBroadcastSecs
        self.positionBroadcastSmartEnabled = positionBroadcastSmartEnabled
        self.fixedPosition = fixedPosition
        self.gpsEnabled = gpsEnabled
        self.gpsUpdateInterval = gpsUpdateInterval
        self.gpsAttemptTime = gpsAttemptTime
        self.positionFlags = positionFlags
        self.rxGpio = rxGpio
        self.txGpio = txGpio
        self.broadcastSmartMinimumDistance = broadcastSmartMinimumDistance
        self.broadcastSmartMinimumIntervalSecs = broadcastSmartMinimumIntervalSecs
        self.gpsEnGpio = gpsEnGpio
        self.gpsMode = gpsMode
    }
}

/// Ошибка маршрутизации из Routing.Error
public func routingErrorText(_ raw: Int) -> String {
    switch raw {
    case 1: return "нет маршрута"
    case 2: return "получен NAK"
    case 3: return "таймаут"
    case 4: return "нет интерфейса"
    case 5: return "исчерпан лимит ретрансляций"
    case 6: return "канал отключён"
    case 7: return "пакет слишком большой"
    case 8: return "нет ответа"
    case 9: return "лимит duty cycle"
    case 32: return "запрос отклонён прошивкой"
    case 33: return "нет авторизации"
    case 34: return "ошибка PKC-ключа"
    case 35: return "неизвестный публичный ключ"
    case 36: return "неверный admin-ключ сессии"
    case 38: return "частая отправка — рация ограничивает"
    default: return "ошибка \(raw)"
    }
}

/// Клиентский учёт rate-limit прошивки для исходящих ToRadio-пакетов с
/// телефона (находка S9). Прошивка троттлит per portnum (PhoneAPI.cpp
/// handleToRadio: TEXT_MESSAGE 2 с, POSITION/WAYPOINT/ALERT/TELEMETRY 10 с,
/// TRACEROUTE 30 с; при превышении — NAK Routing.Error.RATE_LIMIT_EXCEEDED=38).
/// Сессия фиксирует факт отправки per portnum (record) и спрашивает остаток
/// окна (remaining). Окна — compile-time константы прошивки (запросить их у
/// рации нельзя; сверено по исходникам 2.7.x/2.8.3 — Issue #6700: могут
/// измениться в будущих сборках). Чистая структура — юнит-тестируема без
/// сессии (Android-порт: SendRateGate.kt).
public struct SendRateGate {
    /// portnum → окно троттлинга, секунды (firmware PhoneAPI.cpp). Клиент
    /// отправляет только эти три portnum; прошивка также троттлит
    /// WAYPOINT/ALERT/TELEMETRY (10 с) — клиент их не отправляет.
    public static let windows: [UInt32: TimeInterval] = [
        1: 2,   // TEXT_MESSAGE_APP (текст + tapback-реакции)
        3: 10,  // POSITION_APP (📍, ping уровня приёма)
        70: 30, // TRACEROUTE_APP
    ]

    private var lastSent: [UInt32: Date] = [:]

    public init() {}

    /// Зафиксировать отправку пакета данного portnum (в момент записи в рацию).
    public mutating func record(_ portnum: UInt32, at date: Date = Date()) {
        lastSent[portnum] = date
    }

    /// Остаток окна троттлинга, секунды; 0 — можно отправлять сейчас.
    public func remaining(_ portnum: UInt32, now: Date = Date()) -> TimeInterval {
        guard let window = Self.windows[portnum], let last = lastSent[portnum] else { return 0 }
        return max(0, window - now.timeIntervalSince(last))
    }
}
