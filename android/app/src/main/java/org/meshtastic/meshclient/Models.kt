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
    var hwModelText: String? = null,
    var roleText: String? = null,
    var viaMqtt: Boolean = false,
) {
    val displayName: String get() = longName.ifEmpty { userID.ifEmpty { "!%08x".format(num) } }

    /** Нода «в эфире»: nodeinfo слышен за окно (по умолчанию час) */
    fun isRecentlyHeard(windowSeconds: Long = 3600, now: Date = Date()): Boolean {
        val lastHeard = lastHeard ?: return false
        return lastHeard.time > now.time - windowSeconds * 1000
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
)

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
