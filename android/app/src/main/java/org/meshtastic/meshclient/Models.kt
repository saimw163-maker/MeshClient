package org.meshtastic.meshclient

import java.util.Date

/** Статус доставки сообщения (порт MessageStatus.swift) */
enum class MessageStatus { Sending, Delivered, Failed }

/** Состояние BLE-подключения (порт BLEState) */
enum class BLEState { Off, PoweredOn, Scanning, Connecting, Connected, Disconnected }

/** Найденное BLE-устройство */
data class DiscoveredDevice(
    val address: String,
    val name: String,
    val rssi: Int,
    val device: android.bluetooth.BluetoothDevice,
)

/** Узел mesh-сети (порт MeshNode) */
data class MeshNode(
    val num: UInt,
    var longName: String = "",
    var shortName: String = "",
    var userID: String = "",
    var lastHeard: Date? = null,
    var channel: UInt = 0u,
    var latitude: Double? = null,
    var longitude: Double? = null,
    var altitude: Int? = null,
    var snr: Float? = null,
    var hopsAway: UInt? = null,
    var batteryLevel: UInt? = null,
    var voltage: Float? = null,
    var channelUtilization: Float? = null,
    var airUtilTx: Float? = null,
    /** Аптайм ноды (DeviceMetrics.uptime_seconds, секунды) */
    var uptimeSeconds: UInt? = null,
    /** Последняя телеметрия (окружение/питание + время пакета) */
    var telemetry: NodeTelemetry? = null,
    /** Маршрут до ноды через mesh (TRACEROUTE_APP RouteDiscovery.route) */
    var tracerouteRoute: List<UInt>? = null,
    /** Когда запрошен/получен маршрут */
    var tracerouteAt: Date? = null,
    /** Причина, по которой маршрут не построен (traceroute NAK) */
    var tracerouteError: String? = null,
    /** Идёт построение маршрута (запрос отправлен, ответ ещё не пришёл) */
    var traceroutePending: Boolean = false,
    /** Уровень приёма ноды: SNR пакета-ответа ноды (rx_snr), измеренный
        нашим радио при приёме («ping»: POSITION_APP + want_response/want_ack) */
    var rxLevelSnr: Float? = null,
    /** Уровень приёма ноды: RSSI пакета-ответа ноды (rx_rssi), дБм,
        измеренный нашим радио (основа грубой оценки дальности) */
    var rxLevelRssi: Int? = null,
    /** Когда в последний раз запрошен/измерен уровень приёма */
    var rxLevelAt: Date? = null,
    /** Причина, по которой уровень приёма не измерен (таймаут/локальный NAK) */
    var rxLevelError: String? = null,
    /** Идёт запрос уровня приёма (запрос отправлен, ответ ещё не пришёл) */
    var rxLevelPending: Boolean = false,
    var hwModelText: String? = null,
    var roleText: String? = null,
    var viaMqtt: Boolean = false,
) {
    val displayName: String get() = longName.ifEmpty { userID.ifEmpty { "!%08x".format(num) } }

    /** Есть ли реальная геопозиция: координаты заданы и это не (0,0) —
        «null island» = GPS без фикса / позиция не задана (единая проверка
        для списка, карточки ноды, карты и расстояний; паритет с macOS
        MapView: «нулевая позиция = не задана») */
    val hasValidPosition: Boolean
        get() = latitude != null && longitude != null &&
            !(latitude == 0.0 && longitude == 0.0)

    /** Нода «в эфире»: nodeinfo слышен за окно (по умолчанию час) */
    fun isRecentlyHeard(windowSeconds: Long = 3600, now: Date = Date()): Boolean {
        val lastHeard = lastHeard ?: return false
        return lastHeard.time > now.time - windowSeconds * 1000
    }

    /** Нода «застарела»: не слышали дольше окна или lastHeard неизвестен
        (порт isStaleHeard macOS; подсказка свежести цели трассировки) */
    fun isStaleHeard(windowSeconds: Long = 3600, now: Date = Date()): Boolean {
        val lastHeard = lastHeard ?: return true
        return lastHeard.time <= now.time - windowSeconds * 1000
    }

    /** Возраст lastHeard по-человечески («26 мин», «1 ч 20 мин», «2 д 3 ч»);
        null — lastHeard неизвестен (порт lastHeardAgeText macOS) */
    fun lastHeardAgeText(now: Date = Date()): String? {
        val lastHeard = lastHeard ?: return null
        val seconds = maxOf(0L, (now.time - lastHeard.time) / 1000)
        return when {
            seconds < 60 -> "только что"
            seconds < 3600 -> "${seconds / 60} мин"
            seconds < 86400 -> "${seconds / 3600} ч ${seconds % 3600 / 60} мин"
            else -> "${seconds / 86400} д ${seconds % 86400 / 3600} ч"
        }
    }

    /** Батарея: 101 = «Питание USB», 1001 = «Неизвестно», 0–100 = проценты
        (порт batteryText из macOS Models.swift) */
    val batteryText: String?
        get() {
            val b = batteryLevel ?: return null
            return when {
                b == 101u -> "Питание USB"
                b == 1001u -> "Неизвестно"
                b <= 100u -> "$b%"
                else -> b.toString()
        }
    }
}

/** Телеметрия узла из TELEMETRY_APP-пакетов (порт NodeTelemetry Swift).
    Вариант DeviceMetrics пишется в общие поля MeshNode (batteryLevel/
    voltage/channelUtilization/airUtilTx/uptimeSeconds); здесь хранятся
    окружение (EnvironmentMetrics) и питание (PowerMetrics) + время
    последнего пакета. */
data class NodeTelemetry(
    /** Время последнего TELEMETRY_APP-пакета этой ноды */
    var updatedAt: Date = Date(),
    // EnvironmentMetrics
    var temperature: Float? = null, // °C
    var humidity: Float? = null,    // %
    var pressure: Float? = null,    // гПа
    var gasResistance: Float? = null, // МОм
    var envVoltage: Float? = null,  // В (напряжение питания датчика)
    var current: Float? = null,     // А
    var iaq: UInt? = null,          // индекс воздуха (0–500)
    // PowerMetrics (каналы 1–3)
    var ch1Voltage: Float? = null,
    var ch1Current: Float? = null,
    var ch2Voltage: Float? = null,
    var ch2Current: Float? = null,
    var ch3Voltage: Float? = null,
    var ch3Current: Float? = null,
) {
    /** Есть ли хотя бы одна метрика окружения */
    val hasEnvironment: Boolean
        get() = temperature != null || humidity != null || pressure != null ||
            gasResistance != null || envVoltage != null || current != null || iaq != null

    /** Есть ли хотя бы один канал PowerMetrics */
    val hasPower: Boolean
        get() = ch1Voltage != null || ch1Current != null || ch2Voltage != null ||
            ch2Current != null || ch3Voltage != null || ch3Current != null
}

/** Сообщение чата (порт ChatMessage) */
data class ChatMessage(
    val packetID: UInt,
    val fromNode: UInt,
    val text: String,
    val date: Date = Date(),
    val isIncoming: Boolean,
    var status: MessageStatus = MessageStatus.Delivered,
    val channelIndex: Int = 0,
    val replyID: UInt? = null,
    /** Геопозиция (сообщение POSITION_APP): широта/долгота в градусах и
        высота в метрах; null — обычное текстовое сообщение. У сообщения
        геопозиции text — человекочитаемые координаты («📍 55.75234,
        37.61567 · 120 м»): поиск, копирование и пересылка работают как
        обычно. Поля с дефолтом — старые файлы чатов (без полей) читаются
        без изменений */
    val latitude: Double? = null,
    val longitude: Double? = null,
    val altitude: Int? = null,
) {
    /** Сообщение — геопозиция (POSITION_APP): тап открывает карту с точкой */
    val isLocation: Boolean get() = latitude != null && longitude != null

    /** Стабильный идентификатор сообщения (зеркало ChatMessage.id Swift):
        отправитель + packetID + время — для точечного удаления из истории */
    val id: String get() = "$fromNode-$packetID-${date.time}"
}

/** Роль канала (зеркало Channel.Role) */
enum class ChannelRole(val raw: Int) {
    Disabled(0), Primary(1), Secondary(2);

    companion object {
        fun fromRaw(raw: Int): ChannelRole = entries.firstOrNull { it.raw == raw } ?: Disabled
    }
}

/** Информация о канале (порт ChannelInfo) */
data class ChannelInfo(
    val index: Int,
    val name: String,
    val uplinkEnabled: Boolean = true,
    val roleRaw: Int = 0,
    val pskSize: Int = 0,
    val psk: ByteArray = ByteArray(0),
) {
    val isDisabled: Boolean get() = roleRaw == 0
    val isPrimary: Boolean get() = roleRaw == 1

    override fun equals(other: Any?): Boolean =
        this === other || (other is ChannelInfo && index == other.index &&
            name == other.name && roleRaw == other.roleRaw && psk.contentEquals(other.psk))

    override fun hashCode(): Int = 31 * (31 * index + name.hashCode()) + roleRaw
}

/** Tapback-реакция (порт Reaction) */
data class Reaction(
    val emoji: String,
    val fromNode: UInt,
    val packetID: UInt,
    val date: Date = Date(),
    var status: MessageStatus = MessageStatus.Delivered,
)

/** Агрегированная реакция для UI (порт ReactionChip) */
data class ReactionChip(
    val id: String,
    val emoji: String,
    val count: Int,
    val mine: Boolean,
    val myStatus: MessageStatus?,
)

/** Ручная позиция своей ноды (порт ManualPosition) */
data class ManualPosition(
    val latitude: Double,
    val longitude: Double,
    val altitude: Int?,
)

/** Bluetooth-настройки рации (порт RadioBluetoothInfo) */
data class RadioBluetoothInfo(
    val modeRaw: Int,
    val fixedPin: UInt,
    val enabled: Boolean = true,
)

/** LoRa-настройки рации — полная секция (порт RadioLoraInfo) */
data class RadioLoraInfo(
    val regionRaw: Int,
    val modemPresetRaw: Int,
    val hopLimit: UInt,
    val usePreset: Boolean = false,
    val bandwidth: UInt = 0u,
    val spreadFactor: UInt = 0u,
    val codingRate: UInt = 0u,
    val frequencyOffset: Float = 0f,
    val txEnabled: Boolean = false,
    val txPower: Int = 0,
    val channelNum: UInt = 0u,
    val overrideDutyCycle: Boolean = false,
    val sx126xRxBoostedGain: Boolean = false,
    val overrideFrequency: Float = 0f,
    val paFanDisabled: Boolean = false,
    val ignoreIncoming: List<UInt> = emptyList(),
    val ignoreMqtt: Boolean = false,
    val configOkToMqtt: Boolean = false,
    val femLnaMode: UInt = 0u,
    val serialHalOnly: Boolean = false,
    val transparentMode: Boolean = false,
)

/** Информация об устройстве (порт DeviceInfo — сокращённо для этапа 4) */
data class DeviceInfo(
    var name: String = "Meshtastic",
    var nodeNum: UInt? = null,
    var firmwareVersion: String? = null,
    var rebootCount: UInt? = null,
    var nodedbCount: UInt? = null,
    var deviceID: String? = null,
    var firmwareEdition: String? = null,
    var pairingModeText: String? = null,
    var pairingIsOpen: Boolean = false,
    /** Время подключения к рации (порт DeviceInfo.connectedAt) */
    var connectedAt: Date? = null,
)
