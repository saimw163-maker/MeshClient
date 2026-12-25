package org.meshtastic.meshc

/**
 * JNI-мост MeshC — эталонный Kotlin-API для Android (этап 3 порта).
 *
 * Библиотека: libmeshc_jni.so (сборка NDK + CMake, см. Sources/MeshC/CMakeLists.txt).
 * Все методы — статические external; мост: Sources/MeshC/JNI/mesh_jni.c.
 *
 * Кодирование возвращает готовые ToRadio-байты (отправка — через BluetoothGatt,
 * этап 4). Декодирование: byte[] FromRadio → JSON-строка события (org.json);
 * null — ошибка декодирования (в Kotlin: лог + hex-дамп, как в macOS-версии).
 *
 * Формат JSON-события: плоский объект {"type": N, ...поля по типу} —
 * бинарные поля (payload, psk, device_id) — hex-строки; см. meshc_event_to_json.
 */
object MeshCBridge {

    init {
        // Тесты (JVM/хост): абсолютный путь через -Dmeshc.jni.lib=...
        val path = System.getProperty("meshc.jni.lib")
        if (path != null) {
            System.load(path)
        } else {
            System.loadLibrary("meshc_jni")
        }
    }

    // ---- Кодирование ToRadio (byte[]; null — ошибка кодирования) ----

    /** ToRadio{want_config_id} — запуск дампа конфигурации. */
    @JvmStatic external fun nativeEncodeWantConfigId(id: Int): ByteArray?

    /**
     * ToRadio{packet: MeshPacket{decoded: Data{TEXT_MESSAGE, text, reply_id, emoji}}}
     * @param replyId 0 — обычный текст; != 0 — ответ/reaction
     * @param emojiFlag 1 — tapback-реакция (payload = эмодзи)
     */
    @JvmStatic external fun nativeEncodeTextMessage(
        packetId: Int, to: Int, channel: Int, text: ByteArray,
        wantAck: Boolean, hopLimit: Int, replyId: Int, emojiFlag: Int
    ): ByteArray?

    /** Traceroute-запрос (TRACEROUTE_APP, portnum 70): Data{portnum, want_response=true},
        payload пуст, MeshPacket.want_ack=true (прошивка копирует его в ответ —
        надёжная доставка RouteDiscovery). Ответ ноды — пакет TRACEROUTE_APP
        с RouteDiscovery{route}.
        hopLimit=0 — пропустить поле (прошивка берёт дефолт ≤7 хопов). */
    @JvmStatic external fun nativeEncodeTracerouteRequest(
        packetId: Int, to: Int, channel: Int, hopLimit: Int
    ): ByteArray?

    /** Геопозиция сообщением (POSITION_APP, portnum 3):
        Data{portnum=POSITION_APP, payload=Position{latitude_i, longitude_i,
        altitude, time}} — протокольно-родной формат позиции Meshtastic.
        @param latI широта в единицах 1e-7 градуса (sfixed32)
        @param lonI долгота в единицах 1e-7 градуса (sfixed32)
        @param hasAlt писать ли поле altitude (иначе поле опускается)
        @param time epoch-секунды (0 — поле опускается)
        @param wantAck личное сообщение (ACK-статус доставки); broadcast — false
        @param wantResponse Data.want_response: «верни свою позицию одноадресно»
            (запрос уровня приёма; у обычных сообщений — false)
        @param hopLimit 3 (как у текстовых сообщений) */
    @JvmStatic external fun nativeEncodePositionMessage(
        packetId: Int, to: Int, channel: Int,
        latI: Int, lonI: Int,
        hasAlt: Boolean, alt: Int,
        time: Int,
        wantAck: Boolean, wantResponse: Boolean, hopLimit: Int
    ): ByteArray?

    /** AdminMessage{set_channel} — установка канала. psk/name — null для defaults. */
    @JvmStatic external fun nativeEncodeAdminSetChannel(
        myNodeNum: Int, packetId: Int, index: Int, role: Int,
        psk: ByteArray?, name: String?
    ): ByteArray?

    /** AdminMessage{set_owner} — имена владельца. */
    @JvmStatic external fun nativeEncodeAdminSetOwner(
        myNodeNum: Int, packetId: Int,
        userId: String, longName: String, shortName: String
    ): ByteArray?

    /** AdminMessage{set_config: BluetoothConfig}. */
    @JvmStatic external fun nativeEncodeAdminSetBluetooth(
        myNodeNum: Int, packetId: Int,
        enabled: Boolean, mode: Int, fixedPin: Int
    ): ByteArray?

    /**
     * AdminMessage{set_config: LoRaConfig} — полная секция (copy-modify-send).
     * ignoreIncoming — node-номера (Int; большие uint32 — отрицательные, как в Kotlin).
     */
    @JvmStatic external fun nativeEncodeAdminSetLora(
        myNodeNum: Int, packetId: Int,
        usePreset: Boolean, modemPreset: Int, bandwidth: Int, spreadFactor: Int,
        codingRate: Int, frequencyOffset: Float, region: Int, hopLimit: Int,
        txEnabled: Boolean, txPower: Int, channelNum: Int,
        overrideDutyCycle: Boolean, sx126xRxBoostedGain: Boolean,
        overrideFrequency: Float, paFanDisabled: Boolean, ignoreIncoming: IntArray,
        ignoreMqtt: Boolean, configOkToMqtt: Boolean, femLnaMode: Int,
        serialHalOnly: Boolean, transparentMode: Boolean
    ): ByteArray?

    /** AdminMessage{set_fixed_position} — фиксированные координаты. */
    @JvmStatic external fun nativeEncodeAdminSetFixedPosition(
        myNodeNum: Int, packetId: Int,
        latI: Int, lonI: Int, hasAlt: Boolean, alt: Int, time: Int
    ): ByteArray?

    /** AdminMessage{remove_fixed_position}. */
    @JvmStatic external fun nativeEncodeAdminRemoveFixedPosition(
        myNodeNum: Int, packetId: Int
    ): ByteArray?

    /**
     * AdminMessage{get_canned_message_module_messages_request=10: bool} —
     * запрос быстрых заготовок сообщений рации (CannedMessageModule).
     * Ответ — ADMIN_APP-пакет с AdminMessage{11: string} (строка сообщений
     * через '|'); в JSON-событии — ключ "canned_messages". ACK/NAK —
     * ROUTING по request_id (want_response несут все admin-запросы).
     */
    @JvmStatic external fun nativeEncodeAdminGetCannedMessages(
        myNodeNum: Int, packetId: Int
    ): ByteArray?

    /**
     * AdminMessage{set_canned_message_module_messages=36: string} — полная
     * новая строка сообщений через '|' (лимит admin-поля рации ~200
     * символов). Пустая строка — явная команда «очистить список». Прошивка
     * отвечает HANDLED (ACK/NAK по request_id), payload-ответа нет.
     */
    @JvmStatic external fun nativeEncodeAdminSetCannedMessages(
        myNodeNum: Int, packetId: Int, messages: String
    ): ByteArray?

    /**
     * AdminMessage{get_module_config_request=7: ModuleConfigType} — запрос
     * конфигурации модуля рации (Telemetry/NeighborInfo/StoreForward/
     * ExternalNotification). Ответ — ADMIN_APP-пакет с
     * AdminMessage{8: ModuleConfig{oneof}} (ПОЛНАЯ секция модуля);
     * в JSON-событии — ключи "mc_*" (mc_module + поля секции).
     * ACK/NAK не требуется: результат — сам payload-ответ (как canned).
     */
    @JvmStatic external fun nativeEncodeAdminGetModuleConfig(
        myNodeNum: Int, packetId: Int, moduleType: Int
    ): ByteArray?

    /** Номера ModuleConfigType (admin.proto) для модулей-редакторов */
    object ModuleConfigType {
        const val EXTNOTIF = 2
        const val STOREFORWARD = 3
        const val TELEMETRY = 5
        const val NEIGHBORINFO = 9
    }

    /**
     * AdminMessage{set_module_config=35}: ModuleConfig{telemetry=6} —
     * полная TelemetryConfig-секция (copy-modify-send: прошивка заменяет
     * секцию целиком). ACK/NAK по request_id; при успехе рация
     * перезагружается (~7 c).
     */
    @JvmStatic external fun nativeEncodeAdminSetTelemetry(
        myNodeNum: Int, packetId: Int,
        deviceUpdateInterval: Int, environmentUpdateInterval: Int,
        environmentMeasurementEnabled: Boolean, environmentScreenEnabled: Boolean,
        environmentDisplayFahrenheit: Boolean, airQualityEnabled: Boolean,
        airQualityInterval: Int, powerMeasurementEnabled: Boolean,
        powerUpdateInterval: Int, powerScreenEnabled: Boolean,
        healthMeasurementEnabled: Boolean, healthUpdateInterval: Int,
        healthScreenEnabled: Boolean, deviceTelemetryEnabled: Boolean,
        airQualityScreenEnabled: Boolean
    ): ByteArray?

    /**
     * AdminMessage{set_module_config=35}: ModuleConfig{neighbor_info=10} —
     * полная NeighborInfoConfig-секция. Прошивка клампит updateInterval:
     * < 14400 c (4 ч) → default 21600 c (6 ч).
     */
    @JvmStatic external fun nativeEncodeAdminSetNeighborInfo(
        myNodeNum: Int, packetId: Int,
        enabled: Boolean, updateInterval: Int, transmitOverLora: Boolean
    ): ByteArray?

    /**
     * AdminMessage{set_module_config=35}: ModuleConfig{store_forward=4} —
     * полная StoreForwardConfig-секция.
     */
    @JvmStatic external fun nativeEncodeAdminSetStoreForward(
        myNodeNum: Int, packetId: Int,
        enabled: Boolean, heartbeat: Boolean, records: Int,
        historyReturnMax: Int, historyReturnWindow: Int, isServer: Boolean
    ): ByteArray?

    /**
     * AdminMessage{set_module_config=35}: ModuleConfig{external_notification=3}
     * — полная ExternalNotificationConfig-секция.
     */
    @JvmStatic external fun nativeEncodeAdminSetExternalNotification(
        myNodeNum: Int, packetId: Int,
        enabled: Boolean, outputMs: Int, output: Int, active: Boolean,
        alertMessage: Boolean, alertBell: Boolean, usePwm: Boolean,
        outputVibra: Int, outputBuzzer: Int,
        alertMessageVibra: Boolean, alertMessageBuzzer: Boolean,
        alertBellVibra: Boolean, alertBellBuzzer: Boolean,
        nagTimeout: Int, useI2sAsBuzzer: Boolean
    ): ByteArray?

    /**
     * AdminMessage{get_config_request=5: ConfigType POSITION_CONFIG=1} —
     * точечный перезапрос секции position (PositionConfig живёт в
     * config.proto, Config{position=2}, НЕ в ModuleConfig). Ответ —
     * AdminMessage{6: Config{position}}; в JSON-событии — ключи "pos_cfg_*".
     */
    @JvmStatic external fun nativeEncodeAdminGetPositionConfig(
        myNodeNum: Int, packetId: Int
    ): ByteArray?

    /**
     * AdminMessage{set_config=34}: Config{position=2} — полная
     * PositionConfig-секция (copy-modify-send). Прошивка заменяет секцию
     * целиком и перезагружает рацию; ACK/NAK по request_id.
     */
    @JvmStatic external fun nativeEncodeAdminSetPositionConfig(
        myNodeNum: Int, packetId: Int,
        positionBroadcastSecs: Int, positionBroadcastSmartEnabled: Boolean,
        fixedPosition: Boolean, gpsEnabled: Boolean,
        gpsUpdateInterval: Int, gpsAttemptTime: Int, positionFlags: Int,
        rxGpio: Int, txGpio: Int,
        broadcastSmartMinimumDistance: Int, broadcastSmartMinimumIntervalSecs: Int,
        gpsEnGpio: Int, gpsMode: Int
    ): ByteArray?

    /**
     * Управление нодами: AdminMessage{field: uint32 nodeNum} — единый
     * энкодер шести операций (номера полей — admin.proto, см. NodeOpField).
     * Неизвестный adminField → null.
     */
    @JvmStatic external fun nativeEncodeAdminNodeOp(
        myNodeNum: Int, packetId: Int, adminField: Int, nodeNum: Int
    ): ByteArray?

    /** Номера полей AdminMessage для операций над нодами (admin.proto) */
    object NodeOpField {
        const val REMOVE_BY_NODENUM = 38
        const val SET_FAVORITE_NODE = 39
        const val REMOVE_FAVORITE_NODE = 40
        const val SET_IGNORED_NODE = 47
        const val REMOVE_IGNORED_NODE = 48
        const val TOGGLE_MUTED_NODE = 49
    }

    // ---- Декодирование ----

    /**
     * FromRadio byte[] → JSON-строка события MeshcFromRadioEvent.
     * null — декодирование не удалось (логировать + hex-дамп байт).
     */
    @JvmStatic external fun nativeDecodeFromRadio(bytes: ByteArray): String?

    // ---- Виртуальный radio-эмулятор (волна 1: паритет-харнесс без железа) ----
    //
    // ЗЕРКАЛО Sources/MeshC/JNI/MeshCBridge.kt (эталон для регенерации
    // моста; рассинхрон ловит Scripts/check_jni_parity.sh). Ручка —
    // opaque Long (указатель C-структуры MeshcEmul). Цикл раннера:
    // load → nextEvent (доставка сессии) → feedToRadio (накопленный ToRadio
    // сессии) → пока есть события/ToRadio → free. Ошибки — RuntimeException
    // с текстом из C-слоя. Контракт: Sources/MeshCEmulator/include/mesh_emul.h.

    /** Типы событий meshc_emul_next_event. */
    object EmulEvent {
        const val NONE = 0
        const val BYTES = 1
        const val DISCONNECT = 2
        const val RECONNECT = 3
    }

    /** Загрузка сценария (JSON). IllegalArgumentException — невалидный сценарий. */
    @JvmStatic external fun nativeEmulLoad(json: String): Long

    /**
     * Следующее событие (pop). BYTES — FromRadio записан в buf (ёмкость ≥ 4096).
     * NONE — очередь пуста. Действия buf не используют.
     */
    @JvmStatic external fun nativeEmulNextEvent(handle: Long, buf: ByteArray): Int

    /** Кормление ToRadio-байтами сессии (want_config → дамп; admin get → ответ). */
    @JvmStatic external fun nativeEmulFeedToRadio(handle: Long, data: ByteArray): Boolean

    /** Длина FromRadio последнего события (nextEvent с BYTES) — точная
        длина для сессии/декодера. */
    @JvmStatic external fun nativeEmulLastEventLen(handle: Long): Long

    /** Освобождение ручной сценария. */
    @JvmStatic external fun nativeEmulFree(handle: Long)
}
