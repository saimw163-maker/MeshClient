package org.meshtastic.meshclient

import org.json.JSONObject

/**
 * События FromRadio после JNI-декодирования (порт MeshcFromRadioEvent → Kotlin).
 *
 * Источник: meshc_event_to_json (Sources/MeshC/src/mesh_codec.c) —
 * плоский JSON {"type": N, ...поля по типу}; бинарные поля — hex-строки.
 */
sealed class MeshEvent {

    data class MyInfo(
        val myNodeNum: UInt,
        val rebootCount: UInt,
        val nodedbCount: UInt,
        val deviceId: String?,
        val firmwareEdition: Int?,
    ) : MeshEvent()

    data class NodeInfo(
        val nodeNum: UInt,
        val longName: String,
        val shortName: String,
        val userID: String,
        val channel: UInt,
        val snr: Float?,
        val lastHeard: UInt,
        val hopsAway: Int?,
        val viaMqtt: Boolean,
        val hasPosition: Boolean,
        val latitudeI: Int?,
        val longitudeI: Int?,
        val altitude: Int?,
        val hasDeviceMetrics: Boolean,
        val batteryLevel: UInt?,
        val voltage: Float?,
        val channelUtilization: Float?,
        val airUtilTx: Float?,
        val uptimeSeconds: UInt?,
        val hwModel: Int?,
        val role: Int?,
    ) : MeshEvent()

    data class Channel(
        val index: UInt,
        val role: UInt,
        val name: String,
        val psk: ByteArray,
    ) : MeshEvent() {
        override fun equals(other: Any?) =
            this === other || (other is Channel && index == other.index &&
                role == other.role && name == other.name && psk.contentEquals(other.psk))

        override fun hashCode() = 31 * (31 * index.toInt() + name.hashCode()) + role.toInt()
    }

    data class ConfigComplete(val id: UInt) : MeshEvent()

    /** Секции конфигурации (bluetooth/lora/position) — только переданные поля */
    data class ConfigEvent(
        val bluetoothMode: Int?,
        val bluetoothFixedPin: UInt?,
        val lora: LoRaSection?,
        val positionFixed: Boolean?,
        /** PositionConfig из config-дампа (Config{position}) — та же секция,
            что в ответе AdminMessage{get_config_response}; null — не передана */
        val positionConfig: PositionConfigData?,
    ) : MeshEvent()

    data class Metadata(val firmwareVersion: String) : MeshEvent()

    data class MeshPacketEvent(
        val from: UInt,
        val to: UInt,
        val channel: UInt,
        val id: UInt,
        val portnum: UInt,
        val payload: ByteArray,
        val requestID: UInt?,
        val replyID: UInt?,
        val emojiFlag: UInt,
        val routingError: Int?,
        val isAdminResponse: Boolean,
        /** AdminMessage{get_canned_message_module_messages_response=11}:
            строка быстрых сообщений через '|' (ADMIN_APP-ответ на get-запрос);
            null — поле не передано (пустая строка валидна: список рации пуст) */
        val cannedMessages: String?,
        val hasPosPayload: Boolean,
        val posLatitudeI: Int?,
        val posLongitudeI: Int?,
        val posAltitude: Int?,
        // TELEMETRY_APP (pkt_portnum == 67): вариант + метрики
        val telKind: Int?,
        val telTime: UInt?,
        val telBatteryLevel: UInt?,
        val telVoltage: Float?,
        val telChannelUtilization: Float?,
        val telAirUtilTx: Float?,
        val telUptimeSeconds: UInt?,
        val telTemperature: Float?,
        val telHumidity: Float?,
        val telPressure: Float?,
        val telGasResistance: Float?,
        val telEnvVoltage: Float?,
        val telCurrent: Float?,
        val telIaq: UInt?,
        val telCh1Voltage: Float?,
        val telCh1Current: Float?,
        val telCh2Voltage: Float?,
        val telCh2Current: Float?,
        val telCh3Voltage: Float?,
        val telCh3Current: Float?,
        // TRACEROUTE_APP (pkt_portnum == 70): RouteDiscovery.route
        val routeDiscovery: List<UInt>?,
        // Метрики приёма MeshPacket (rx_snr/rx_rssi): прошивка-радио
        // заполняет их при приёме пакета и передаёт клиенту «для
        // отображения» — уровень приёма пакета на НАШЕМ радио. null —
        // поле не передано (rx_rssi 0 — валидное показание)
        val rxSnr: Float?,
        val rxRssi: Int?,
        // Data.want_response: для POSITION_APP отличает входящий ping-запрос
        // уровня приёма (true) от обычного сообщения геопозиции (false)
        val wantResponse: Boolean,
        /** AdminMessage{get_module_config_response=8}: декодированная секция
            модуля (ADMIN_APP-ответ на get-запрос); null — не передана */
        val moduleConfig: ModuleConfigData?,
        /** AdminMessage{get_config_response=6}: секция PositionConfig;
            null — не передана */
        val positionConfig: PositionConfigData?,
        /** NODEINFO_APP (pkt_portnum == 4): payload = User владельца ноды-
            отправителя (периодическая рассылка/ответ на запрос/push профиля —
            единственный источник рантайм-данных нод вне дампов, находка S3).
            nodeinfoPresent — User декодирован (пустой payload валиден:
            пустой User); null-поля — не переданы (proto3 default omission) */
        val nodeinfoPresent: Boolean,
        val nodeinfoUserID: String?,
        val nodeinfoLongName: String?,
        val nodeinfoShortName: String?,
        val nodeinfoHwModel: Int?,
        val nodeinfoRole: Int?,
    ) : MeshEvent() {
        override fun equals(other: Any?) =
            this === other || (other is MeshPacketEvent && id == other.id &&
                from == other.from && payload.contentEquals(other.payload))

        override fun hashCode() = 31 * id.toInt() + from.hashCode()
    }

    /** type=NONE (moduleConfig, queueStatus и пр.) — не используется сессией */
    object Unknown : MeshEvent()
}

/** Полная LoRa-секция из события (для copy-modify-send) */
data class LoRaSection(
    val region: Int?,
    val modemPreset: Int?,
    val hopLimit: UInt?,
    val usePreset: Boolean,
    val bandwidth: UInt,
    val spreadFactor: UInt,
    val codingRate: UInt,
    val frequencyOffset: Float?,
    val txEnabled: Boolean,
    val txPower: Int,
    val channelNum: UInt,
    val overrideDutyCycle: Boolean,
    val sx126xRxBoostedGain: Boolean,
    val overrideFrequency: Float?,
    val paFanDisabled: Boolean,
    val ignoreIncoming: List<UInt>,
    val ignoreMqtt: Boolean,
    val configOkToMqtt: Boolean,
    val femLnaMode: UInt,
    val serialHalOnly: Boolean,
    val transparentMode: Boolean,
)

/** Секция модуля из ADMIN_APP-ответа (AdminMessage{8: ModuleConfig}).
    Поля секции заполнены только для module из ModuleConfigType; отсутствующие
    в JSON поля — proto3-default (0/false), что эквивалентно при
    copy-modify-send. Порт полей MeshcFromRadioEvent.mc_* (mesh_codec.h). */
data class ModuleConfigData(
    val module: Int, /* ModuleConfigType (MeshCBridge.ModuleConfigType) */
    val telemetry: ModuleTelemetryConfig?,
    val neighborInfo: ModuleNeighborInfoConfig?,
    val storeForward: ModuleStoreForwardConfig?,
    val externalNotification: ModuleExternalNotificationConfig?,
)

/** PositionConfig-секция (config.proto): из config-дампа (FromRadio.config)
    или ответа AdminMessage{get_config_response} — одни и те же JSON-ключи
    pos_cfg_*. Порт полей MeshcFromRadioEvent.pos_cfg_* (mesh_codec.h). */
data class PositionConfigData(
    val positionBroadcastSecs: UInt,
    val smartEnabled: Boolean,
    val fixedPosition: Boolean,
    val gpsEnabled: Boolean,
    val gpsUpdateInterval: UInt,
    val gpsAttemptTime: UInt,
    val positionFlags: UInt,
    val rxGpio: UInt,
    val txGpio: UInt,
    val smartMinDistance: UInt,
    val smartMinIntervalSecs: UInt,
    val gpsEnGpio: UInt,
    val gpsMode: UInt,
)

/** Парсер JSON-событий MeshC → MeshEvent (org.json: встроен в Android, есть в JVM-тестах) */
object MeshEventParser {

    // Типы событий из mesh_codec.h (MESHC_EVT_*)
    const val T_NONE = 0
    const val T_MY_INFO = 1
    const val T_NODE_INFO = 2
    const val T_CHANNEL = 3
    const val T_CONFIG_COMPLETE = 4
    const val T_CONFIG = 5
    const val T_METADATA = 6
    const val T_MESH_PACKET = 7

    /** PortNum (portnums.proto) */
    const val PORT_TEXT_MESSAGE = 1u
    const val PORT_NODEINFO = 4u
    const val PORT_POSITION_APP = 3u
    const val PORT_ROUTING = 5u
    const val PORT_ADMIN = 6u
    const val PORT_TELEMETRY = 67u
    const val PORT_TRACEROUTE = 70u

    /** Варианты Telemetry.variant (зеркало mesh_codec.h: MESHC_TEL_*) */
    const val TEL_DEVICE = 1
    const val TEL_ENVIRONMENT = 2
    const val TEL_POWER = 3

    const val BROADCAST_ADDR = 0xFFFFFFFFu

    fun parse(json: String): MeshEvent? {
        val o = try {
            JSONObject(json)
        } catch (e: Exception) {
            Diagnostics.log("MeshEventParser: bad JSON: ${e.message}")
            return null
        }
        return try {
            when (o.getInt("type")) {
                T_MY_INFO -> MeshEvent.MyInfo(
                    myNodeNum = o.getUInt("my_node_num"),
                    rebootCount = o.getUInt("reboot_count"),
                    nodedbCount = o.getUInt("nodedb_count"),
                    deviceId = o.optHex("device_id"),
                    firmwareEdition = if (o.has("firmware_edition")) o.getInt("firmware_edition") else null,
                )

                T_NODE_INFO -> MeshEvent.NodeInfo(
                    nodeNum = o.getUInt("node_num"),
                    longName = o.optString("long_name", ""),
                    shortName = o.optString("short_name", ""),
                    userID = o.optString("user_id", ""),
                    channel = if (o.has("channel")) o.getUInt("channel") else 0u,
                    snr = if (o.has("snr")) o.getDouble("snr").toFloat() else null,
                    lastHeard = if (o.has("last_heard")) o.getUInt("last_heard") else 0u,
                    hopsAway = if (o.has("hops_away")) o.getInt("hops_away") else null,
                    viaMqtt = o.optBoolean("via_mqtt", false),
                    hasPosition = o.has("latitude_i") || o.has("longitude_i") || o.has("altitude"),
                    latitudeI = if (o.has("latitude_i")) o.getInt("latitude_i") else null,
                    longitudeI = if (o.has("longitude_i")) o.getInt("longitude_i") else null,
                    altitude = if (o.has("altitude")) o.getInt("altitude") else null,
                    hasDeviceMetrics = o.has("battery_level") || o.has("voltage") ||
                        o.has("channel_utilization") || o.has("air_util_tx") ||
                        o.has("uptime_seconds"),
                    batteryLevel = if (o.has("battery_level")) o.getUInt("battery_level") else null,
                    voltage = if (o.has("voltage")) o.getDouble("voltage").toFloat() else null,
                    channelUtilization = if (o.has("channel_utilization")) o.getDouble("channel_utilization").toFloat() else null,
                    airUtilTx = if (o.has("air_util_tx")) o.getDouble("air_util_tx").toFloat() else null,
                    uptimeSeconds = if (o.has("uptime_seconds")) o.getUInt("uptime_seconds") else null,
                    hwModel = if (o.has("hw_model")) o.getInt("hw_model") else null,
                    role = if (o.has("role")) o.getInt("role") else null,
                )

                T_CHANNEL -> MeshEvent.Channel(
                    index = o.getUInt("ch_index"),
                    role = o.getUInt("ch_role"),
                    name = o.optString("ch_name", ""),
                    psk = o.optHexBytes("ch_psk"),
                )

                T_CONFIG_COMPLETE -> MeshEvent.ConfigComplete(o.getUInt("config_complete_id"))

                T_CONFIG -> MeshEvent.ConfigEvent(
                    bluetoothMode = if (o.has("bluetooth_mode")) o.getInt("bluetooth_mode") else null,
                    bluetoothFixedPin = if (o.has("bluetooth_fixed_pin")) o.getUInt("bluetooth_fixed_pin") else null,
                    lora = parseLora(o),
                    positionFixed = if (o.has("position_fixed")) o.getInt("position_fixed") != 0 else null,
                    positionConfig = parsePositionConfig(o),
                )

                T_METADATA -> MeshEvent.Metadata(o.optString("firmware_version", ""))

                T_MESH_PACKET -> MeshEvent.MeshPacketEvent(
                    from = o.getUInt("pkt_from"),
                    to = o.getUInt("pkt_to"),
                    channel = o.getUInt("pkt_channel"),
                    id = o.getUInt("pkt_id"),
                    portnum = o.getUInt("pkt_portnum"),
                    payload = o.optHexBytes("pkt_payload"),
                    requestID = if (o.has("pkt_request_id")) o.getUInt("pkt_request_id") else null,
                    replyID = if (o.has("pkt_reply_id")) o.getUInt("pkt_reply_id") else null,
                    emojiFlag = if (o.has("pkt_emoji_flag")) o.getUInt("pkt_emoji_flag") else 0u,
                    routingError = if (o.has("routing_error")) o.getInt("routing_error") else null,
                    isAdminResponse = o.optBoolean("is_admin_response", false),
                    cannedMessages = if (o.has("canned_messages")) o.getString("canned_messages") else null,
                    hasPosPayload = o.has("pos_latitude_i") || o.has("pos_longitude_i"),
                    posLatitudeI = if (o.has("pos_latitude_i")) o.getInt("pos_latitude_i") else null,
                    posLongitudeI = if (o.has("pos_longitude_i")) o.getInt("pos_longitude_i") else null,
                    posAltitude = if (o.has("pos_altitude")) o.getInt("pos_altitude") else null,
                    telKind = if (o.has("tel_kind")) o.getInt("tel_kind") else null,
                    telTime = if (o.has("tel_time")) o.getUInt("tel_time") else null,
                    telBatteryLevel = if (o.has("battery_level")) o.getUInt("battery_level") else null,
                    telVoltage = if (o.has("voltage")) o.getDouble("voltage").toFloat() else null,
                    telChannelUtilization = if (o.has("channel_utilization")) o.getDouble("channel_utilization").toFloat() else null,
                    telAirUtilTx = if (o.has("air_util_tx")) o.getDouble("air_util_tx").toFloat() else null,
                    telUptimeSeconds = if (o.has("uptime_seconds")) o.getUInt("uptime_seconds") else null,
                    telTemperature = if (o.has("tel_temperature")) o.getDouble("tel_temperature").toFloat() else null,
                    telHumidity = if (o.has("tel_humidity")) o.getDouble("tel_humidity").toFloat() else null,
                    telPressure = if (o.has("tel_pressure")) o.getDouble("tel_pressure").toFloat() else null,
                    telGasResistance = if (o.has("tel_gas_resistance")) o.getDouble("tel_gas_resistance").toFloat() else null,
                    telEnvVoltage = if (o.has("tel_env_voltage")) o.getDouble("tel_env_voltage").toFloat() else null,
                    telCurrent = if (o.has("tel_current")) o.getDouble("tel_current").toFloat() else null,
                    telIaq = if (o.has("tel_iaq")) o.getUInt("tel_iaq") else null,
                    telCh1Voltage = if (o.has("tel_ch1_voltage")) o.getDouble("tel_ch1_voltage").toFloat() else null,
                    telCh1Current = if (o.has("tel_ch1_current")) o.getDouble("tel_ch1_current").toFloat() else null,
                    telCh2Voltage = if (o.has("tel_ch2_voltage")) o.getDouble("tel_ch2_voltage").toFloat() else null,
                    telCh2Current = if (o.has("tel_ch2_current")) o.getDouble("tel_ch2_current").toFloat() else null,
                    telCh3Voltage = if (o.has("tel_ch3_voltage")) o.getDouble("tel_ch3_voltage").toFloat() else null,
                    telCh3Current = if (o.has("tel_ch3_current")) o.getDouble("tel_ch3_current").toFloat() else null,
                    routeDiscovery = if (o.has("route_discovery")) {
                        val arr = o.getJSONArray("route_discovery")
                        (0 until arr.length()).map { arr.getLong(it).toUInt() }
                    } else null,
                    rxSnr = if (o.has("pkt_rx_snr")) o.getDouble("pkt_rx_snr").toFloat() else null,
                    rxRssi = if (o.has("pkt_rx_rssi")) o.getInt("pkt_rx_rssi") else null,
                    wantResponse = o.optBoolean("pkt_want_response", false),
                    moduleConfig = parseModuleConfig(o),
                    positionConfig = parsePositionConfig(o),
                    // NODEINFO_APP: User ноды-отправителя (S3)
                    nodeinfoPresent = o.optBoolean("nodeinfo_present", false),
                    nodeinfoUserID = if (o.has("nodeinfo_user_id")) o.getString("nodeinfo_user_id") else null,
                    nodeinfoLongName = if (o.has("nodeinfo_long_name")) o.getString("nodeinfo_long_name") else null,
                    nodeinfoShortName = if (o.has("nodeinfo_short_name")) o.getString("nodeinfo_short_name") else null,
                    nodeinfoHwModel = if (o.has("nodeinfo_hw_model")) o.getInt("nodeinfo_hw_model") else null,
                    nodeinfoRole = if (o.has("nodeinfo_role")) o.getInt("nodeinfo_role") else null,
                )

                else -> MeshEvent.Unknown
            }
        } catch (e: Exception) {
            Diagnostics.log("MeshEventParser: parse error: ${e.message}")
            null
        }
    }

    private fun parseLora(o: JSONObject): LoRaSection? {
        val loraKeys = listOf(
            "lora_region", "lora_modem_preset", "lora_hop_limit", "lora_use_preset",
            "lora_bandwidth", "lora_spread_factor", "lora_coding_rate",
            "lora_frequency_offset", "lora_tx_enabled", "lora_tx_power", "lora_channel_num",
            "lora_override_duty_cycle", "lora_sx126x_rx_boosted_gain", "lora_override_frequency",
            "lora_pa_fan_disabled", "lora_ignore_incoming", "lora_ignore_mqtt",
            "lora_config_ok_to_mqtt", "lora_fem_lna_mode", "lora_serial_hal_only",
            "lora_transparent_mode",
        )
        if (loraKeys.none { o.has(it) }) return null
        val ignoreIncoming = mutableListOf<UInt>()
        if (o.has("lora_ignore_incoming")) {
            val arr = o.getJSONArray("lora_ignore_incoming")
            for (i in 0 until arr.length()) ignoreIncoming.add(arr.getLong(i).toUInt())
        }
        return LoRaSection(
            region = if (o.has("lora_region")) o.getInt("lora_region") else null,
            modemPreset = if (o.has("lora_modem_preset")) o.getInt("lora_modem_preset") else null,
            hopLimit = if (o.has("lora_hop_limit")) o.getUInt("lora_hop_limit") else null,
            usePreset = o.optBoolean("lora_use_preset", false),
            bandwidth = if (o.has("lora_bandwidth")) o.getUInt("lora_bandwidth") else 0u,
            spreadFactor = if (o.has("lora_spread_factor")) o.getUInt("lora_spread_factor") else 0u,
            codingRate = if (o.has("lora_coding_rate")) o.getUInt("lora_coding_rate") else 0u,
            frequencyOffset = if (o.has("lora_frequency_offset")) o.getDouble("lora_frequency_offset").toFloat() else null,
            txEnabled = o.optBoolean("lora_tx_enabled", false),
            txPower = if (o.has("lora_tx_power")) o.getInt("lora_tx_power") else 0,
            channelNum = if (o.has("lora_channel_num")) o.getUInt("lora_channel_num") else 0u,
            overrideDutyCycle = o.optBoolean("lora_override_duty_cycle", false),
            sx126xRxBoostedGain = o.optBoolean("lora_sx126x_rx_boosted_gain", false),
            overrideFrequency = if (o.has("lora_override_frequency")) o.getDouble("lora_override_frequency").toFloat() else null,
            paFanDisabled = o.optBoolean("lora_pa_fan_disabled", false),
            ignoreIncoming = ignoreIncoming,
            ignoreMqtt = o.optBoolean("lora_ignore_mqtt", false),
            configOkToMqtt = o.optBoolean("lora_config_ok_to_mqtt", false),
            femLnaMode = if (o.has("lora_fem_lna_mode")) o.getUInt("lora_fem_lna_mode") else 0u,
            serialHalOnly = o.optBoolean("lora_serial_hal_only", false),
            transparentMode = o.optBoolean("lora_transparent_mode", false),
        )
    }

    /** PositionConfig → PositionConfigData (ключи pos_cfg_*; отсутствует
        pos_cfg_present — секция не передана). Отсутствующие поля —
        proto3-default (0/false). */
    private fun parsePositionConfig(o: JSONObject): PositionConfigData? {
        if (!o.has("pos_cfg_present")) return null
        return PositionConfigData(
            positionBroadcastSecs = if (o.has("pos_cfg_broadcast_secs")) o.getUInt("pos_cfg_broadcast_secs") else 0u,
            smartEnabled = o.optBoolean("pos_cfg_smart_enabled", false),
            fixedPosition = o.optBoolean("pos_cfg_fixed_position", false),
            gpsEnabled = o.optBoolean("pos_cfg_gps_enabled", false),
            gpsUpdateInterval = if (o.has("pos_cfg_gps_update_interval")) o.getUInt("pos_cfg_gps_update_interval") else 0u,
            gpsAttemptTime = if (o.has("pos_cfg_gps_attempt_time")) o.getUInt("pos_cfg_gps_attempt_time") else 0u,
            positionFlags = if (o.has("pos_cfg_position_flags")) o.getUInt("pos_cfg_position_flags") else 0u,
            rxGpio = if (o.has("pos_cfg_rx_gpio")) o.getUInt("pos_cfg_rx_gpio") else 0u,
            txGpio = if (o.has("pos_cfg_tx_gpio")) o.getUInt("pos_cfg_tx_gpio") else 0u,
            smartMinDistance = if (o.has("pos_cfg_smart_min_distance")) o.getUInt("pos_cfg_smart_min_distance") else 0u,
            smartMinIntervalSecs = if (o.has("pos_cfg_smart_min_interval_secs")) o.getUInt("pos_cfg_smart_min_interval_secs") else 0u,
            gpsEnGpio = if (o.has("pos_cfg_gps_en_gpio")) o.getUInt("pos_cfg_gps_en_gpio") else 0u,
            gpsMode = if (o.has("pos_cfg_gps_mode")) o.getUInt("pos_cfg_gps_mode") else 0u,
        )
    }

    /** ADMIN_APP-ответ → ModuleConfigData (ключи mc_*; отсутствует mc_module
        — секция не передана). Секция определяется module (ModuleConfigType,
        admin.proto — константы MeshCBridge.ModuleConfigType); поля других
        секций — null. */
    private fun parseModuleConfig(o: JSONObject): ModuleConfigData? {
        if (!o.has("mc_module")) return null
        val module = o.getInt("mc_module")
        // ModuleConfigType (admin.proto): EXTNOTIF=2, STOREFORWARD=3,
        // TELEMETRY=5, NEIGHBORINFO=9 (литералы — без зависимости от
        // MeshCBridge в JVM-тестах парсера)
        val MC_EXTNOTIF = 2
        val MC_STOREFORWARD = 3
        val MC_TELEMETRY = 5
        val MC_NEIGHBORINFO = 9
        fun u(key: String): UInt =
            if (o.has(key)) o.getUInt(key) else 0u
        val telemetry = if (module == MC_TELEMETRY) {
            ModuleTelemetryConfig(
                deviceUpdateInterval = u("mc_tel_device_update_interval"),
                environmentUpdateInterval = u("mc_tel_environment_update_interval"),
                environmentMeasurementEnabled = o.optBoolean("mc_tel_environment_measurement_enabled", false),
                environmentScreenEnabled = o.optBoolean("mc_tel_environment_screen_enabled", false),
                environmentDisplayFahrenheit = o.optBoolean("mc_tel_environment_display_fahrenheit", false),
                airQualityEnabled = o.optBoolean("mc_tel_air_quality_enabled", false),
                airQualityInterval = u("mc_tel_air_quality_interval"),
                powerMeasurementEnabled = o.optBoolean("mc_tel_power_measurement_enabled", false),
                powerUpdateInterval = u("mc_tel_power_update_interval"),
                powerScreenEnabled = o.optBoolean("mc_tel_power_screen_enabled", false),
                healthMeasurementEnabled = o.optBoolean("mc_tel_health_measurement_enabled", false),
                healthUpdateInterval = u("mc_tel_health_update_interval"),
                healthScreenEnabled = o.optBoolean("mc_tel_health_screen_enabled", false),
                deviceTelemetryEnabled = o.optBoolean("mc_tel_device_telemetry_enabled", false),
                airQualityScreenEnabled = o.optBoolean("mc_tel_air_quality_screen_enabled", false),
            )
        } else null
        val neighborInfo = if (module == MC_NEIGHBORINFO) {
            ModuleNeighborInfoConfig(
                enabled = o.optBoolean("mc_ni_enabled", false),
                updateInterval = u("mc_ni_update_interval"),
                transmitOverLora = o.optBoolean("mc_ni_transmit_over_lora", false),
            )
        } else null
        val storeForward = if (module == MC_STOREFORWARD) {
            ModuleStoreForwardConfig(
                enabled = o.optBoolean("mc_sf_enabled", false),
                heartbeat = o.optBoolean("mc_sf_heartbeat", false),
                records = u("mc_sf_records"),
                historyReturnMax = u("mc_sf_history_return_max"),
                historyReturnWindow = u("mc_sf_history_return_window"),
                isServer = o.optBoolean("mc_sf_is_server", false),
            )
        } else null
        val externalNotification = if (module == MC_EXTNOTIF) {
            ModuleExternalNotificationConfig(
                enabled = o.optBoolean("mc_en_enabled", false),
                outputMs = u("mc_en_output_ms"),
                output = u("mc_en_output"),
                active = o.optBoolean("mc_en_active", false),
                alertMessage = o.optBoolean("mc_en_alert_message", false),
                alertBell = o.optBoolean("mc_en_alert_bell", false),
                usePwm = o.optBoolean("mc_en_use_pwm", false),
                outputVibra = u("mc_en_output_vibra"),
                outputBuzzer = u("mc_en_output_buzzer"),
                alertMessageVibra = o.optBoolean("mc_en_alert_message_vibra", false),
                alertMessageBuzzer = o.optBoolean("mc_en_alert_message_buzzer", false),
                alertBellVibra = o.optBoolean("mc_en_alert_bell_vibra", false),
                alertBellBuzzer = o.optBoolean("mc_en_alert_bell_buzzer", false),
                nagTimeout = u("mc_en_nag_timeout"),
                useI2SAsBuzzer = o.optBoolean("mc_en_use_i2s_as_buzzer", false),
            )
        } else null
        return ModuleConfigData(module, telemetry, neighborInfo, storeForward, externalNotification)
    }

    // ---- Хелперы ----

    private fun JSONObject.getUInt(key: String): UInt = getLong(key).toUInt()

    private fun JSONObject.optHex(key: String): String? {
        if (!has(key)) return null
        val hex = getString(key)
        return hex.ifEmpty { null }
    }

    private fun JSONObject.optHexBytes(key: String): ByteArray {
        if (!has(key)) return ByteArray(0)
        val hex = getString(key)
        if (hex.length % 2 != 0) return ByteArray(0)
        return ByteArray(hex.length / 2) { i ->
            ((Character.digit(hex[2 * i], 16) shl 4) + Character.digit(hex[2 * i + 1], 16)).toByte()
        }
    }
}
