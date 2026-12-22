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
}
