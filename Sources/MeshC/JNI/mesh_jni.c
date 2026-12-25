/*
 * mesh_jni.c — JNI-мост MeshC для Android (этап 3 порта).
 *
 * Тонкий слой: Kotlin вызывает external-методы, мостmarshалирует
 * byte[]/String в C-вызовы ядра. События FromRadio возвращаются
 * JSON-строками (meshc_event_to_json) — Kotlin парсит org.json.
 *
 * Имена функций соответствуют классу org.meshtastic.meshc.MeshCBridge
 * (см. MeshCBridge.kt — эталонный Kotlin-API).
 */
#include <jni.h>
#include <string.h>
#include <stdint.h>
#include "mesh_codec.h"
#include "mesh_emul.h"

/* ---- Хелперы ---- */

static jbyteArray to_jbytes(JNIEnv *env, const uint8_t *data, size_t len) {
    jbyteArray arr = (*env)->NewByteArray(env, (jsize)len);
    if (arr == NULL) return NULL;
    (*env)->SetByteArrayRegion(env, arr, 0, (jsize)len, (const jbyte *)data);
    return arr;
}

/* ---- Кодирование: ToRadio byte[] (или NULL при ошибке) ---- */

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeWantConfigId(JNIEnv *env, jclass cls,
                                                               jint id) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_want_config_id(buf, sizeof(buf), (uint32_t)id);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeTextMessage(JNIEnv *env, jclass cls,
                                                              jint packetId, jint to,
                                                              jint channel, jbyteArray text,
                                                              jboolean wantAck, jint hopLimit,
                                                              jint replyId, jint emojiFlag) {
    (void)cls;
    jsize textLen = (*env)->GetArrayLength(env, text);
    jbyte *textBytes = (*env)->GetByteArrayElements(env, text, NULL);
    if (textBytes == NULL) return NULL;

    MeshcTextMessage msg;
    memset(&msg, 0, sizeof(msg));
    msg.packet_id = (uint32_t)packetId;
    msg.to = (uint32_t)to;
    msg.channel = (uint32_t)channel;
    msg.text = (const uint8_t *)textBytes;
    msg.text_len = (size_t)textLen;
    msg.want_ack = wantAck ? true : false;
    msg.hop_limit = (uint32_t)hopLimit;
    if (replyId != 0) {
        msg.reply_id = (uint32_t)replyId;
        msg.has_reply_id = true;
    }
    msg.emoji_flag = (uint32_t)emojiFlag;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_text_message(buf, sizeof(buf), &msg);
    (*env)->ReleaseByteArrayElements(env, text, textBytes, JNI_ABORT);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeTracerouteRequest(JNIEnv *env, jclass cls,
                                                                    jint packetId, jint to,
                                                                    jint channel, jint hopLimit) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_traceroute_request(buf, sizeof(buf),
                                            (uint32_t)packetId, (uint32_t)to,
                                            (uint32_t)channel, (uint32_t)hopLimit);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodePositionMessage(JNIEnv *env, jclass cls,
                                                                  jint packetId, jint to,
                                                                  jint channel,
                                                                  jint latI, jint lonI,
                                                                  jboolean hasAlt, jint alt,
                                                                  jint time,
                                                                  jboolean wantAck,
                                                                  jboolean wantResponse,
                                                                  jint hopLimit) {
    (void)cls;
    MeshcPositionMessage msg;
    memset(&msg, 0, sizeof(msg));
    msg.packet_id = (uint32_t)packetId;
    msg.to = (uint32_t)to;
    msg.channel = (uint32_t)channel;
    msg.latitude_i = (int32_t)latI;
    msg.longitude_i = (int32_t)lonI;
    msg.has_altitude = hasAlt ? true : false;
    msg.altitude = (int32_t)alt;
    msg.time = (uint32_t)time;
    msg.want_ack = wantAck ? true : false;
    msg.want_response = wantResponse ? true : false;
    msg.hop_limit = (uint32_t)hopLimit;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_position_message(buf, sizeof(buf), &msg);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetChannel(JNIEnv *env, jclass cls,
                                                                  jint myNodeNum, jint packetId,
                                                                  jint index, jint role,
                                                                  jbyteArray psk, jstring name) {
    (void)cls;
    MeshcAdminChannel ch;
    memset(&ch, 0, sizeof(ch));
    ch.packet_id = (uint32_t)packetId;
    ch.index = (int32_t)index;
    ch.role = (int32_t)role;

    jbyte *pskBytes = NULL;
    if (psk != NULL) {
        pskBytes = (*env)->GetByteArrayElements(env, psk, NULL);
        if (pskBytes == NULL) return NULL;
        ch.psk = (const uint8_t *)pskBytes;
        ch.psk_len = (size_t)(*env)->GetArrayLength(env, psk);
    }
    const char *nameChars = NULL;
    if (name != NULL) {
        nameChars = (*env)->GetStringUTFChars(env, name, NULL);
        if (nameChars == NULL) {
            if (pskBytes) (*env)->ReleaseByteArrayElements(env, psk, pskBytes, JNI_ABORT);
            return NULL;
        }
        ch.name = (const uint8_t *)nameChars;
        ch.name_len = strlen(nameChars);
    }

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_channel(buf, sizeof(buf), (uint32_t)myNodeNum, &ch);

    if (nameChars) (*env)->ReleaseStringUTFChars(env, name, nameChars);
    if (pskBytes) (*env)->ReleaseByteArrayElements(env, psk, pskBytes, JNI_ABORT);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetOwner(JNIEnv *env, jclass cls,
                                                                jint myNodeNum, jint packetId,
                                                                jstring userId, jstring longName,
                                                                jstring shortName) {
    (void)cls;
    const char *id = (*env)->GetStringUTFChars(env, userId, NULL);
    const char *lng = (*env)->GetStringUTFChars(env, longName, NULL);
    const char *shrt = (*env)->GetStringUTFChars(env, shortName, NULL);
    if (id == NULL || lng == NULL || shrt == NULL) {
        if (id) (*env)->ReleaseStringUTFChars(env, userId, id);
        if (lng) (*env)->ReleaseStringUTFChars(env, longName, lng);
        if (shrt) (*env)->ReleaseStringUTFChars(env, shortName, shrt);
        return NULL;
    }

    MeshcAdminOwner o;
    memset(&o, 0, sizeof(o));
    o.packet_id = (uint32_t)packetId;
    o.my_node_num = (uint32_t)myNodeNum;
    o.user_id = id;
    o.user_id_len = strlen(id);
    o.long_name = lng;
    o.long_name_len = strlen(lng);
    o.short_name = shrt;
    o.short_name_len = strlen(shrt);

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_owner(buf, sizeof(buf), &o);

    (*env)->ReleaseStringUTFChars(env, userId, id);
    (*env)->ReleaseStringUTFChars(env, longName, lng);
    (*env)->ReleaseStringUTFChars(env, shortName, shrt);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetBluetooth(JNIEnv *env, jclass cls,
                                                                    jint myNodeNum, jint packetId,
                                                                    jboolean enabled, jint mode,
                                                                    jint fixedPin) {
    (void)cls;
    MeshcAdminBluetooth bt;
    memset(&bt, 0, sizeof(bt));
    bt.packet_id = (uint32_t)packetId;
    bt.my_node_num = (uint32_t)myNodeNum;
    bt.enabled = enabled ? true : false;
    bt.mode = (uint32_t)mode;
    bt.fixed_pin = (uint32_t)fixedPin;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_bluetooth(buf, sizeof(buf), &bt);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetLora(JNIEnv *env, jclass cls,
                                                               jint myNodeNum, jint packetId,
                                                               jboolean usePreset, jint modemPreset,
                                                               jint bandwidth, jint spreadFactor,
                                                               jint codingRate, jfloat frequencyOffset,
                                                               jint region, jint hopLimit,
                                                               jboolean txEnabled, jint txPower,
                                                               jint channelNum,
                                                               jboolean overrideDutyCycle,
                                                               jboolean sx126xRxBoostedGain,
                                                               jfloat overrideFrequency,
                                                               jboolean paFanDisabled,
                                                               jintArray ignoreIncoming,
                                                               jboolean ignoreMqtt,
                                                               jboolean configOkToMqtt,
                                                               jint femLnaMode,
                                                               jboolean serialHalOnly,
                                                               jboolean transparentMode) {
    (void)cls;
    MeshcAdminLora lora;
    memset(&lora, 0, sizeof(lora));
    lora.packet_id = (uint32_t)packetId;
    lora.my_node_num = (uint32_t)myNodeNum;
    lora.use_preset = usePreset ? true : false;
    lora.modem_preset = (uint32_t)modemPreset;
    lora.bandwidth = (uint32_t)bandwidth;
    lora.spread_factor = (uint32_t)spreadFactor;
    lora.coding_rate = (uint32_t)codingRate;
    lora.frequency_offset = (float)frequencyOffset;
    lora.region = (uint32_t)region;
    lora.hop_limit = (uint32_t)hopLimit;
    lora.tx_enabled = txEnabled ? true : false;
    lora.tx_power = (int32_t)txPower;
    lora.channel_num = (uint32_t)channelNum;
    lora.override_duty_cycle = overrideDutyCycle ? true : false;
    lora.sx126x_rx_boosted_gain = sx126xRxBoostedGain ? true : false;
    lora.override_frequency = (float)overrideFrequency;
    lora.pa_fan_disabled = paFanDisabled ? true : false;
    lora.ignore_mqtt = ignoreMqtt ? true : false;
    lora.config_ok_to_mqtt = configOkToMqtt ? true : false;
    lora.fem_lna_mode = (uint32_t)femLnaMode;
    lora.serial_hal_only = serialHalOnly ? true : false;
    lora.transparent_mode = transparentMode ? true : false;

    jint *iiItems = NULL;
    if (ignoreIncoming != NULL) {
        iiItems = (*env)->GetIntArrayElements(env, ignoreIncoming, NULL);
        if (iiItems != NULL) {
            jsize iiLen = (*env)->GetArrayLength(env, ignoreIncoming);
            lora.ignore_incoming_count = (uint8_t)(iiLen < 4 ? iiLen : 4);
            /* Отрицательные Int (большие uint32 node-номеров) — как есть */
            uint32_t iiBuf[4]; /* стек: потокобезопасно (в отличие от static) */
            for (jsize i = 0; i < (jsize)lora.ignore_incoming_count; i++) {
                iiBuf[i] = (uint32_t)iiItems[i];
            }
            lora.ignore_incoming = iiBuf;
        }
    }

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_lora(buf, sizeof(buf), &lora);

    if (iiItems) (*env)->ReleaseIntArrayElements(env, ignoreIncoming, iiItems, JNI_ABORT);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetFixedPosition(JNIEnv *env, jclass cls,
                                                                        jint myNodeNum,
                                                                        jint packetId,
                                                                        jint latI, jint lonI,
                                                                        jboolean hasAlt, jint alt,
                                                                        jint time) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_fixed_position(buf, sizeof(buf),
                                                  (uint32_t)packetId, (uint32_t)myNodeNum,
                                                  (int32_t)latI, (int32_t)lonI,
                                                  hasAlt ? true : false, (int32_t)alt,
                                                  (uint32_t)time);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminRemoveFixedPosition(JNIEnv *env,
                                                                           jclass cls,
                                                                           jint myNodeNum,
                                                                           jint packetId) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_remove_fixed_position(buf, sizeof(buf),
                                                     (uint32_t)packetId, (uint32_t)myNodeNum);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

/* ---- Быстрые сообщения (CannedMessageModule) ----
   Запрос: AdminMessage{get_canned_message_module_messages_request=10};
   ответ — ADMIN_APP-пакет с полем 11 (строка через '|'), в JSON-событии —
   ключ "canned_messages". Установка: AdminMessage{set_canned_message_module_messages=36}. */
JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminGetCannedMessages(JNIEnv *env,
                                                                          jclass cls,
                                                                          jint myNodeNum,
                                                                          jint packetId) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_get_canned_messages(buf, sizeof(buf),
                                                    (uint32_t)packetId, (uint32_t)myNodeNum);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetCannedMessages(JNIEnv *env,
                                                                          jclass cls,
                                                                          jint myNodeNum,
                                                                          jint packetId,
                                                                          jstring messages) {
    (void)cls;
    const char *msgs = (*env)->GetStringUTFChars(env, messages, NULL);
    if (msgs == NULL) return NULL;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_canned_messages(buf, sizeof(buf),
                                                    (uint32_t)packetId, (uint32_t)myNodeNum,
                                                    (const uint8_t *)msgs, strlen(msgs));
    (*env)->ReleaseStringUTFChars(env, messages, msgs);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

/* ---- Конфигурации модулей (ModuleConfig, module_config.proto) ----
    Запрос: AdminMessage{get_module_config_request=7: ModuleConfigType};
    ответ — ADMIN_APP-пакет с AdminMessage{8: ModuleConfig{oneof}} (полная
    секция модуля), в JSON-событии — ключи "mc_*". Установка:
    AdminMessage{set_module_config=35} — полная секция (copy-modify-send);
    ACK/NAK по request_id, при успехе рация перезагружается (~7 c).
    PositionConfig живёт в config.proto (Config{position=2}): get_config_request=5
    / get_config_response=6 / set_config=34; ключи JSON — "pos_cfg_*". */
JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminGetModuleConfig(JNIEnv *env,
                                                                       jclass cls,
                                                                       jint myNodeNum,
                                                                       jint packetId,
                                                                       jint moduleType) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_get_module_config(buf, sizeof(buf),
                                                 (uint32_t)packetId, (uint32_t)myNodeNum,
                                                 (uint32_t)moduleType);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminGetPositionConfig(JNIEnv *env,
                                                                          jclass cls,
                                                                          jint myNodeNum,
                                                                          jint packetId) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_get_position_config(buf, sizeof(buf),
                                                   (uint32_t)packetId, (uint32_t)myNodeNum);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetTelemetry(JNIEnv *env, jclass cls,
                                                                    jint myNodeNum,
                                                                    jint packetId,
                                                                    jint deviceUpdateInterval,
                                                                    jint environmentUpdateInterval,
                                                                    jboolean environmentMeasurementEnabled,
                                                                    jboolean environmentScreenEnabled,
                                                                    jboolean environmentDisplayFahrenheit,
                                                                    jboolean airQualityEnabled,
                                                                    jint airQualityInterval,
                                                                    jboolean powerMeasurementEnabled,
                                                                    jint powerUpdateInterval,
                                                                    jboolean powerScreenEnabled,
                                                                    jboolean healthMeasurementEnabled,
                                                                    jint healthUpdateInterval,
                                                                    jboolean healthScreenEnabled,
                                                                    jboolean deviceTelemetryEnabled,
                                                                    jboolean airQualityScreenEnabled) {
    (void)cls;
    MeshcAdminTelemetry t;
    memset(&t, 0, sizeof(t));
    t.packet_id = (uint32_t)packetId;
    t.my_node_num = (uint32_t)myNodeNum;
    t.device_update_interval = (uint32_t)deviceUpdateInterval;
    t.environment_update_interval = (uint32_t)environmentUpdateInterval;
    t.environment_measurement_enabled = environmentMeasurementEnabled ? true : false;
    t.environment_screen_enabled = environmentScreenEnabled ? true : false;
    t.environment_display_fahrenheit = environmentDisplayFahrenheit ? true : false;
    t.air_quality_enabled = airQualityEnabled ? true : false;
    t.air_quality_interval = (uint32_t)airQualityInterval;
    t.power_measurement_enabled = powerMeasurementEnabled ? true : false;
    t.power_update_interval = (uint32_t)powerUpdateInterval;
    t.power_screen_enabled = powerScreenEnabled ? true : false;
    t.health_measurement_enabled = healthMeasurementEnabled ? true : false;
    t.health_update_interval = (uint32_t)healthUpdateInterval;
    t.health_screen_enabled = healthScreenEnabled ? true : false;
    t.device_telemetry_enabled = deviceTelemetryEnabled ? true : false;
    t.air_quality_screen_enabled = airQualityScreenEnabled ? true : false;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_telemetry(buf, sizeof(buf), &t);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetNeighborInfo(JNIEnv *env,
                                                                       jclass cls,
                                                                       jint myNodeNum,
                                                                       jint packetId,
                                                                       jboolean enabled,
                                                                       jint updateInterval,
                                                                       jboolean transmitOverLora) {
    (void)cls;
    MeshcAdminNeighborInfo ni;
    memset(&ni, 0, sizeof(ni));
    ni.packet_id = (uint32_t)packetId;
    ni.my_node_num = (uint32_t)myNodeNum;
    ni.enabled = enabled ? true : false;
    ni.update_interval = (uint32_t)updateInterval;
    ni.transmit_over_lora = transmitOverLora ? true : false;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_neighbor_info(buf, sizeof(buf), &ni);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetStoreForward(JNIEnv *env,
                                                                       jclass cls,
                                                                       jint myNodeNum,
                                                                       jint packetId,
                                                                       jboolean enabled,
                                                                       jboolean heartbeat,
                                                                       jint records,
                                                                       jint historyReturnMax,
                                                                       jint historyReturnWindow,
                                                                       jboolean isServer) {
    (void)cls;
    MeshcAdminStoreForward sf;
    memset(&sf, 0, sizeof(sf));
    sf.packet_id = (uint32_t)packetId;
    sf.my_node_num = (uint32_t)myNodeNum;
    sf.enabled = enabled ? true : false;
    sf.heartbeat = heartbeat ? true : false;
    sf.records = (uint32_t)records;
    sf.history_return_max = (uint32_t)historyReturnMax;
    sf.history_return_window = (uint32_t)historyReturnWindow;
    sf.is_server = isServer ? true : false;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_store_forward(buf, sizeof(buf), &sf);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetExternalNotification(JNIEnv *env,
                                                                               jclass cls,
                                                                               jint myNodeNum,
                                                                               jint packetId,
                                                                               jboolean enabled,
                                                                               jint outputMs,
                                                                               jint output,
                                                                               jboolean active,
                                                                               jboolean alertMessage,
                                                                               jboolean alertBell,
                                                                               jboolean usePwm,
                                                                               jint outputVibra,
                                                                               jint outputBuzzer,
                                                                               jboolean alertMessageVibra,
                                                                               jboolean alertMessageBuzzer,
                                                                               jboolean alertBellVibra,
                                                                               jboolean alertBellBuzzer,
                                                                               jint nagTimeout,
                                                                               jboolean useI2sAsBuzzer) {
    (void)cls;
    MeshcAdminExternalNotification en;
    memset(&en, 0, sizeof(en));
    en.packet_id = (uint32_t)packetId;
    en.my_node_num = (uint32_t)myNodeNum;
    en.enabled = enabled ? true : false;
    en.output_ms = (uint32_t)outputMs;
    en.output = (uint32_t)output;
    en.active = active ? true : false;
    en.alert_message = alertMessage ? true : false;
    en.alert_bell = alertBell ? true : false;
    en.use_pwm = usePwm ? true : false;
    en.output_vibra = (uint32_t)outputVibra;
    en.output_buzzer = (uint32_t)outputBuzzer;
    en.alert_message_vibra = alertMessageVibra ? true : false;
    en.alert_message_buzzer = alertMessageBuzzer ? true : false;
    en.alert_bell_vibra = alertBellVibra ? true : false;
    en.alert_bell_buzzer = alertBellBuzzer ? true : false;
    en.nag_timeout = (uint32_t)nagTimeout;
    en.use_i2s_as_buzzer = useI2sAsBuzzer ? true : false;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_external_notification(buf, sizeof(buf), &en);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminSetPositionConfig(JNIEnv *env,
                                                                          jclass cls,
                                                                          jint myNodeNum,
                                                                          jint packetId,
                                                                          jint positionBroadcastSecs,
                                                                          jboolean positionBroadcastSmartEnabled,
                                                                          jboolean fixedPosition,
                                                                          jboolean gpsEnabled,
                                                                          jint gpsUpdateInterval,
                                                                          jint gpsAttemptTime,
                                                                          jint positionFlags,
                                                                          jint rxGpio,
                                                                          jint txGpio,
                                                                          jint broadcastSmartMinimumDistance,
                                                                          jint broadcastSmartMinimumIntervalSecs,
                                                                          jint gpsEnGpio,
                                                                          jint gpsMode) {
    (void)cls;
    MeshcAdminPositionConfig p;
    memset(&p, 0, sizeof(p));
    p.packet_id = (uint32_t)packetId;
    p.my_node_num = (uint32_t)myNodeNum;
    p.position_broadcast_secs = (uint32_t)positionBroadcastSecs;
    p.position_broadcast_smart_enabled = positionBroadcastSmartEnabled ? true : false;
    p.fixed_position = fixedPosition ? true : false;
    p.gps_enabled = gpsEnabled ? true : false;
    p.gps_update_interval = (uint32_t)gpsUpdateInterval;
    p.gps_attempt_time = (uint32_t)gpsAttemptTime;
    p.position_flags = (uint32_t)positionFlags;
    p.rx_gpio = (uint32_t)rxGpio;
    p.tx_gpio = (uint32_t)txGpio;
    p.broadcast_smart_minimum_distance = (uint32_t)broadcastSmartMinimumDistance;
    p.broadcast_smart_minimum_interval_secs = (uint32_t)broadcastSmartMinimumIntervalSecs;
    p.gps_en_gpio = (uint32_t)gpsEnGpio;
    p.gps_mode = (uint32_t)gpsMode;

    uint8_t buf[MESHC_MAX_MSG_LEN];
    size_t n = meshc_enc_admin_set_position_config(buf, sizeof(buf), &p);
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

/* ---- Управление нодами: AdminMessage{field: uint32 node_num} ----
   adminField — номер поля AdminMessage (admin.proto):
   38 remove_by_nodenum, 39 set_favorite_node, 40 remove_favorite_node,
   47 set_ignored_node, 48 remove_ignored_node, 49 toggle_muted_node.
   Все шесть операций имеют одинаковую форму, поэтому один JNI-метод
   с диспетчеризацией по номеру поля (константы — MeshCBridge.NodeOpField). */
JNIEXPORT jbyteArray JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEncodeAdminNodeOp(JNIEnv *env, jclass cls,
                                                              jint myNodeNum, jint packetId,
                                                              jint adminField, jint nodeNum) {
    (void)cls;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    uint32_t my = (uint32_t)myNodeNum;
    uint32_t pid = (uint32_t)packetId;
    uint32_t node = (uint32_t)nodeNum;
    size_t n;
    switch (adminField) {
        case 38: n = meshc_enc_admin_remove_by_nodenum(buf, sizeof(buf), pid, my, node); break;
        case 39: n = meshc_enc_admin_set_favorite_node(buf, sizeof(buf), pid, my, node); break;
        case 40: n = meshc_enc_admin_remove_favorite_node(buf, sizeof(buf), pid, my, node); break;
        case 47: n = meshc_enc_admin_set_ignored_node(buf, sizeof(buf), pid, my, node); break;
        case 48: n = meshc_enc_admin_remove_ignored_node(buf, sizeof(buf), pid, my, node); break;
        case 49: n = meshc_enc_admin_toggle_muted_node(buf, sizeof(buf), pid, my, node); break;
        default: return NULL; /* неизвестное поле — не кодируем */
    }
    return n > 0 ? to_jbytes(env, buf, n) : NULL;
}

/* ---- Декодирование: FromRadio byte[] → JSON-строка события (NULL = ошибка) ---- */

JNIEXPORT jstring JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeDecodeFromRadio(JNIEnv *env, jclass cls,
                                                            jbyteArray bytes) {
    (void)cls;
    jsize len = (*env)->GetArrayLength(env, bytes);
    jbyte *data = (*env)->GetByteArrayElements(env, bytes, NULL);
    if (data == NULL) return NULL;

    MeshcFromRadioEvent evt;
    bool ok = meshc_dec_from_radio((const uint8_t *)data, (size_t)len, &evt);
    char json[8192];
    /* ВАЖНО: сериализация ДО ReleaseByteArrayElements — evt.pkt_payload
       указывает внутрь буфера Java-массива; после release это
       use-after-free (в хост-тесте дал "payload":"0000"). */
    size_t n = ok ? meshc_event_to_json(&evt, json, sizeof(json)) : 0;
    (*env)->ReleaseByteArrayElements(env, bytes, data, JNI_ABORT);
    if (!ok || n == 0) return NULL;
    return (*env)->NewStringUTF(env, json);
}

/* ---- Виртуальный radio-эмулятор (волна 1: паритет-харнесс без железа) ----
   Ручки — opaque-указатели (jlong). Ошибки — RuntimeException с текстом
   из C-слоя (сценарий невалиден / буфер мал). */

JNIEXPORT jlong JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEmulLoad(JNIEnv *env, jclass cls,
                                                      jstring json) {
    (void)cls;
    const char *s = (*env)->GetStringUTFChars(env, json, NULL);
    if (s == NULL) return 0;
    char err[256];
    MeshcEmul *e = NULL;
    bool ok = meshc_emul_load(&e, s, err, sizeof(err));
    (*env)->ReleaseStringUTFChars(env, json, s);
    if (!ok) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalArgumentException"),
                         err[0] ? err : "meshc_emul_load");
        return 0;
    }
    return (jlong)(intptr_t)e;
}

JNIEXPORT jint JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEmulNextEvent(JNIEnv *env, jclass cls,
                                                           jlong handle, jbyteArray buf) {
    (void)cls;
    MeshcEmul *e = (MeshcEmul *)(intptr_t)handle;
    if (e == NULL) return MESHC_EMUL_NONE;
    jsize cap = (*env)->GetArrayLength(env, buf);
    jbyte *data = (*env)->GetByteArrayElements(env, buf, NULL);
    if (data == NULL) return MESHC_EMUL_NONE;
    char err[256];
    err[0] = '\0';
    int kind = meshc_emul_next_event(e, (uint8_t *)data, (size_t)cap, err, sizeof(err));
    (*env)->ReleaseByteArrayElements(env, buf, data, 0);
    if (kind == MESHC_EMUL_BYTES && err[0] != '\0') {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"), err);
        return MESHC_EMUL_NONE;
    }
    return (jint)kind;
}

JNIEXPORT jboolean JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEmulFeedToRadio(JNIEnv *env, jclass cls,
                                                             jlong handle, jbyteArray data) {
    (void)cls;
    MeshcEmul *e = (MeshcEmul *)(intptr_t)handle;
    if (e == NULL) return JNI_FALSE;
    jsize len = (*env)->GetArrayLength(env, data);
    jbyte *bytes = (*env)->GetByteArrayElements(env, data, NULL);
    if (bytes == NULL) return JNI_FALSE;
    char err[256];
    err[0] = '\0';
    bool ok = meshc_emul_feed_to_radio(e, (const uint8_t *)bytes, (size_t)len,
                                       err, sizeof(err));
    (*env)->ReleaseByteArrayElements(env, data, bytes, JNI_ABORT);
    if (!ok) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"),
                         err[0] ? err : "meshc_emul_feed_to_radio");
        return JNI_FALSE;
    }
    return JNI_TRUE;
}

JNIEXPORT void JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEmulFree(JNIEnv *env, jclass cls,
                                                      jlong handle) {
    (void)env;
    (void)cls;
    meshc_emul_free((MeshcEmul *)(intptr_t)handle);
}

JNIEXPORT jlong JNICALL
Java_org_meshtastic_meshc_MeshCBridge_nativeEmulLastEventLen(JNIEnv *env, jclass cls,
                                                              jlong handle) {
    (void)env;
    (void)cls;
    return (jlong)meshc_emul_last_event_len((MeshcEmul *)(intptr_t)handle);
}
