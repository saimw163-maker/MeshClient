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
#include "mesh_codec.h"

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
