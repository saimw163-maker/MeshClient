/*
 * mesh_emul.c — виртуальный radio-эмулятор Meshtastic (см. mesh_emul.h).
 *
 * Номера полей зеркалируют декодер MeshC (mesh_codec.c) — контракт
 * «эмулятор → байты → meshc_dec_from_radio» проверяется сценариями
 * паритет-харнесса (Tests/MeshCEmulatorTests ↔ android ParityScenarioTest).
 *
 * FromRadio: packet=2, my_info=3, node_info=4, config=5,
 *            config_complete_id=7, channel=10, metadata=13.
 * ToRadio:   packet=1, want_config_id=3.
 */
#include "mesh_emul.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>

#include "mesh_codec.h"
#include "mesh_proto.h"
#include "emul_json.h"

#define EMUL_ERR_CAP 256
#define EMUL_MAX_EVENT_BYTES 4096
/* Максимум событий в очереди (защита от неограниченного роста при
   некорректном раннер-цикле; сценарии намеренно малые). */
#define EMUL_MAX_QUEUE 512

#define EMUL_PORT_TEXT 1u
#define EMUL_PORT_POSITION 3u
#define EMUL_PORT_NODEINFO 4u
#define EMUL_PORT_ROUTING 5u
#define EMUL_PORT_ADMIN 6u
#define EMUL_PORT_TELEMETRY 67u
#define EMUL_PORT_TRACEROUTE 70u

typedef struct {
    int kind; /* MESHC_EMUL_BYTES / _DISCONNECT / _RECONNECT */
    uint8_t bytes[EMUL_MAX_EVENT_BYTES];
    size_t len;
} EmulEvent;

struct MeshcEmul {
    MjValue *root;        /* сценарий (владеет) */
    uint32_t my_node_num; /* адрес «my» в шагах */
    EmulEvent *queue;
    size_t q_head, q_tail, q_cap;
    uint32_t to_radio_count;
    uint32_t next_packet_id; /* авто-id пакетов эмулятора (детерминирован) */
    size_t last_event_len;   /* длина FromRadio последнего next_event (BYTES) */
    bool auto_ack;           /* сценарий: ACK/NAK на want_ack-пакеты сессии */
    int32_t auto_ack_error;  /* 0 = ACK (NONE); != 0 — причина NAK */
    const MjValue *want_cfg; /* массив шагов on_want_config (NULL — нет) */
    const MjValue *admin_get; /* объект on_admin_get (NULL — нет) */
};

/* ---- Ошибки ---- */

static void seterr(char *err, size_t cap, const char *msg) {
    if (err != NULL && cap > 0) snprintf(err, cap, "%s", msg != NULL ? msg : "?");
}

static void seterr2(char *err, size_t cap, const char *what, int step_idx) {
    if (err != NULL && cap > 0)
        snprintf(err, cap, "шаг #%d: %s", step_idx, what ? what : "?");
}

/* ---- Очередь событий ---- */

static bool queue_push(MeshcEmul *e, const EmulEvent *ev) {
    if (e->q_tail >= EMUL_MAX_QUEUE && e->q_head >= EMUL_MAX_QUEUE) return false;
    if (e->q_tail == e->q_cap) {
        size_t ncap = e->q_cap == 0 ? 16 : e->q_cap * 2;
        EmulEvent *nq = (EmulEvent *)realloc(e->queue, ncap * sizeof(EmulEvent));
        if (nq == NULL) return false;
        e->queue = nq;
        e->q_cap = ncap;
    }
    e->queue[e->q_tail++] = *ev;
    return true;
}

static bool queue_pop(MeshcEmul *e, EmulEvent *out) {
    if (e->q_head == e->q_tail) return false;
    *out = e->queue[e->q_head++];
    return true;
}

/* ---- Writer-хелперы (поля по номерам из mesh_codec.c) ---- */

static void put_varint_f(MeshcWriter *w, uint32_t field, uint64_t v) {
    meshc_writer_put_tag(w, field, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(w, v);
}

/* int32 как proto3 int32: отрицательные — 64-битное знаковое расширение */
static void put_i32_f(MeshcWriter *w, uint32_t field, int32_t v) {
    put_varint_f(w, field, (uint64_t)(int64_t)v);
}

static void put_fixed32_f(MeshcWriter *w, uint32_t field, uint32_t v) {
    meshc_writer_put_tag(w, field, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(w, v);
}

static void put_f32_f(MeshcWriter *w, uint32_t field, float f) {
    uint32_t bits;
    memcpy(&bits, &f, sizeof(bits));
    put_fixed32_f(w, field, bits);
}

static void put_bytes_f(MeshcWriter *w, uint32_t field, const uint8_t *p, size_t n) {
    meshc_writer_put_tag(w, field, MESHC_WIRE_LEN);
    meshc_writer_put_varint(w, n);
    meshc_writer_put_bytes(w, p, n);
}

static void put_str_f(MeshcWriter *w, uint32_t field, const char *s) {
    put_bytes_f(w, field, (const uint8_t *)s, strlen(s));
}

/* ---- hex ---- */

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* Декодирует hex в out; возвращает число байт или -1 (нечёт/не-hex/переполнение). */
static long hex_decode(const char *s, size_t slen, uint8_t *out, size_t cap) {
    if (slen % 2 != 0) return -1;
    size_t n = slen / 2;
    if (n > cap) return -1;
    for (size_t i = 0; i < n; i++) {
        int hi = hex_nibble(s[2 * i]);
        int lo = hex_nibble(s[2 * i + 1]);
        if (hi < 0 || lo < 0) return -1;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return (long)n;
}

/* ---- Адресация ---- */

/* Число или «my»/«broadcast». false — не распознано. */
static bool resolve_addr(const MjValue *v, uint32_t my_node_num, uint32_t *out) {
    if (v == NULL) return false;
    if (mj_is_num(v)) {
        double d = mj_num(v, 0);
        if (d < 0 || d > 4294967295.0) return false;
        *out = (uint32_t)d;
        return true;
    }
    const char *s = mj_str(v, NULL);
    if (s == NULL) return false;
    if (strcmp(s, "my") == 0) { *out = my_node_num; return true; }
    if (strcmp(s, "broadcast") == 0) { *out = MESHC_BROADCAST_ADDR; return true; }
    return false;
}

/* lat/lon в градусах → единицы 1e-7 (sfixed32). */
static int32_t deg_to_i(double deg) {
    return (int32_t)llround(deg * 1e7);
}

/* ---- Кодирование шагов ---- */

static bool enc_my_info_step(const MjValue *s, uint8_t *buf, size_t cap,
                             size_t *out_len, char *err, size_t err_cap) {
    (void)err; (void)err_cap;
    uint8_t mi[256];
    MeshcWriter w;
    meshc_writer_init(&w, mi, sizeof(mi));
    const MjValue *v;
    if ((v = mj_obj(s, "node_num")) != NULL) put_varint_f(&w, 1, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(s, "reboot_count")) != NULL) put_varint_f(&w, 8, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(s, "nodedb_count")) != NULL) put_varint_f(&w, 15, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(s, "firmware_edition")) != NULL) put_i32_f(&w, 14, (int32_t)mj_num(v, 0));
    if ((v = mj_obj(s, "device_id_hex")) != NULL) {
        const char *hx = mj_str(v, "");
        uint8_t idb[16];
        long n = hex_decode(hx, strlen(hx), idb, sizeof(idb));
        if (n < 0) { seterr(err, err_cap, "my_info: плохой device_id_hex"); return false; }
        put_bytes_f(&w, 12, idb, (size_t)n);
    }
    if (w.overflow) { seterr(err, err_cap, "my_info: переполнение"); return false; }
    MeshcWriter ow;
    meshc_writer_init(&ow, buf, cap);
    put_bytes_f(&ow, 3, mi, w.len); /* FromRadio.my_info */
    if (ow.overflow) { seterr(err, err_cap, "my_info: переполнение буфера"); return false; }
    *out_len = ow.len;
    return true;
}

/* DeviceMetrics{battery=1, voltage=2, channel_utilization=3, air_util_tx=4,
   uptime_seconds=5} — общий builder для node_info и TELEMETRY_APP. */
static size_t enc_device_metrics(const MjValue *src, uint8_t *buf, size_t cap) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    const MjValue *v;
    if ((v = mj_obj(src, "battery")) != NULL) put_varint_f(&w, 1, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(src, "voltage")) != NULL) put_f32_f(&w, 2, (float)mj_num(v, 0));
    if ((v = mj_obj(src, "channel_utilization")) != NULL) put_f32_f(&w, 3, (float)mj_num(v, 0));
    if ((v = mj_obj(src, "air_util_tx")) != NULL) put_f32_f(&w, 4, (float)mj_num(v, 0));
    if ((v = mj_obj(src, "uptime_seconds")) != NULL) put_varint_f(&w, 5, (uint64_t)mj_num(v, 0));
    return w.overflow ? 0 : w.len;
}

/* User{id=1, long_name=2, short_name=3, hw_model=5, role=7} */
static size_t enc_user(const MjValue *src, uint8_t *buf, size_t cap) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    const MjValue *v;
    if ((v = mj_obj(src, "user_id")) != NULL) put_str_f(&w, 1, mj_str(v, ""));
    if ((v = mj_obj(src, "long_name")) != NULL) put_str_f(&w, 2, mj_str(v, ""));
    if ((v = mj_obj(src, "short_name")) != NULL) put_str_f(&w, 3, mj_str(v, ""));
    if ((v = mj_obj(src, "hw_model")) != NULL) put_varint_f(&w, 5, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(src, "role")) != NULL) put_varint_f(&w, 7, (uint64_t)mj_num(v, 0));
    return w.overflow ? 0 : w.len;
}

/* Position{latitude_i=1 sfixed32, longitude_i=2 sfixed32, altitude=3 varint,
   time=4 fixed32} */
static size_t enc_position(const MjValue *src, uint8_t *buf, size_t cap) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    const MjValue *v;
    if ((v = mj_obj(src, "lat")) != NULL)
        put_fixed32_f(&w, 1, (uint32_t)deg_to_i(mj_num(v, 0)));
    if ((v = mj_obj(src, "lon")) != NULL)
        put_fixed32_f(&w, 2, (uint32_t)deg_to_i(mj_num(v, 0)));
    if ((v = mj_obj(src, "alt")) != NULL)
        put_i32_f(&w, 3, (int32_t)mj_num(v, 0));
    if ((v = mj_obj(src, "time")) != NULL) {
        uint32_t t = (uint32_t)mj_num(v, 0);
        if (t != 0) put_fixed32_f(&w, 4, t);
    }
    return w.overflow ? 0 : w.len;
}

static bool enc_node_info_step(const MjValue *s, uint8_t *buf, size_t cap,
                               size_t *out_len, char *err, size_t err_cap) {
    uint8_t ni[EMUL_MAX_EVENT_BYTES];
    MeshcWriter w;
    meshc_writer_init(&w, ni, sizeof(ni));
    const MjValue *v;
    uint8_t tmp[1024];
    size_t n;

    if ((v = mj_obj(s, "node_num")) == NULL) {
        seterr(err, err_cap, "node_info: node_num обязателен");
        return false;
    }
    put_varint_f(&w, 1, (uint64_t)mj_num(v, 0));

    if ((v = mj_obj(s, "long_name")) != NULL || (v = mj_obj(s, "short_name")) != NULL ||
        (v = mj_obj(s, "user_id")) != NULL || (v = mj_obj(s, "hw_model")) != NULL ||
        (v = mj_obj(s, "role")) != NULL) {
        n = enc_user(s, tmp, sizeof(tmp));
        if (n == 0) { seterr(err, err_cap, "node_info: user переполнение"); return false; }
        put_bytes_f(&w, 2, tmp, n);
    }
    if ((v = mj_obj(s, "lat")) != NULL || (v = mj_obj(s, "lon")) != NULL ||
        (v = mj_obj(s, "alt")) != NULL) {
        n = enc_position(s, tmp, sizeof(tmp));
        if (n == 0) { seterr(err, err_cap, "node_info: position переполнение"); return false; }
        put_bytes_f(&w, 3, tmp, n);
    }
    if ((v = mj_obj(s, "snr")) != NULL) put_f32_f(&w, 4, (float)mj_num(v, 0));
    if ((v = mj_obj(s, "last_heard")) != NULL) put_fixed32_f(&w, 5, (uint32_t)mj_num(v, 0));
    if ((v = mj_obj(s, "device")) != NULL || (v = mj_obj(s, "battery")) != NULL ||
        (v = mj_obj(s, "voltage")) != NULL) {
        n = enc_device_metrics(s, tmp, sizeof(tmp));
        if (n == 0) { seterr(err, err_cap, "node_info: device_metrics переполнение"); return false; }
        put_bytes_f(&w, 6, tmp, n);
    }
    if ((v = mj_obj(s, "channel")) != NULL) put_varint_f(&w, 7, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(s, "via_mqtt")) != NULL) put_varint_f(&w, 8, mj_bool(v, false) ? 1 : 0);
    if ((v = mj_obj(s, "hops_away")) != NULL) put_i32_f(&w, 9, (int32_t)mj_num(v, 0));
    if (w.overflow) { seterr(err, err_cap, "node_info: переполнение"); return false; }

    MeshcWriter ow;
    meshc_writer_init(&ow, buf, cap);
    put_bytes_f(&ow, 4, ni, w.len); /* FromRadio.node_info */
    if (ow.overflow) { seterr(err, err_cap, "node_info: переполнение буфера"); return false; }
    *out_len = ow.len;
    return true;
}

static bool enc_channel_step(const MjValue *s, uint8_t *buf, size_t cap,
                             size_t *out_len, char *err, size_t err_cap) {
    uint8_t ch[512];
    MeshcWriter w;
    meshc_writer_init(&w, ch, sizeof(ch));
    const MjValue *v;

    if ((v = mj_obj(s, "index")) == NULL) {
        seterr(err, err_cap, "channel: index обязателен");
        return false;
    }
    put_i32_f(&w, 1, (int32_t)mj_num(v, 0));

    /* settings=2: psk=2 (LEN), name=3 (LEN) */
    uint8_t st[256];
    MeshcWriter sw;
    meshc_writer_init(&sw, st, sizeof(st));
    bool has_settings = false;
    if ((v = mj_obj(s, "psk_hex")) != NULL) {
        const char *hx = mj_str(v, "");
        uint8_t psk[32];
        long n = hex_decode(hx, strlen(hx), psk, sizeof(psk));
        if (n < 0) { seterr(err, err_cap, "channel: плохой psk_hex"); return false; }
        put_bytes_f(&sw, 2, psk, (size_t)n);
        has_settings = true;
    }
    if ((v = mj_obj(s, "name")) != NULL) {
        put_str_f(&sw, 3, mj_str(v, ""));
        has_settings = true;
    }
    if (has_settings) {
        if (sw.overflow) { seterr(err, err_cap, "channel: settings переполнение"); return false; }
        put_bytes_f(&w, 2, st, sw.len);
    }
    if ((v = mj_obj(s, "role")) != NULL) put_varint_f(&w, 3, (uint64_t)mj_num(v, 0));
    if (w.overflow) { seterr(err, err_cap, "channel: переполнение"); return false; }

    MeshcWriter ow;
    meshc_writer_init(&ow, buf, cap);
    put_bytes_f(&ow, 10, ch, w.len); /* FromRadio.channel */
    if (ow.overflow) { seterr(err, err_cap, "channel: переполнение буфера"); return false; }
    *out_len = ow.len;
    return true;
}

static bool enc_config_step(const MjValue *s, uint8_t *buf, size_t cap,
                            size_t *out_len, char *err, size_t err_cap) {
    uint8_t cfg[1024];
    MeshcWriter w;
    meshc_writer_init(&w, cfg, sizeof(cfg));

    /* lora=6: полная секция (номера — parse_config в mesh_codec.c) */
    const MjValue *lora = mj_obj(s, "lora");
    if (lora != NULL && mj_type(lora) == MJ_OBJ) {
        uint8_t lr[512];
        MeshcWriter lw;
        meshc_writer_init(&lw, lr, sizeof(lr));
        const MjValue *v;
        if ((v = mj_obj(lora, "use_preset")) != NULL) put_varint_f(&lw, 1, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "modem_preset")) != NULL) put_i32_f(&lw, 2, (int32_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "bandwidth")) != NULL) put_varint_f(&lw, 3, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "spread_factor")) != NULL) put_varint_f(&lw, 4, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "coding_rate")) != NULL) put_varint_f(&lw, 5, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "frequency_offset")) != NULL) put_f32_f(&lw, 6, (float)mj_num(v, 0));
        if ((v = mj_obj(lora, "region")) != NULL) put_i32_f(&lw, 7, (int32_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "hop_limit")) != NULL) put_varint_f(&lw, 8, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "tx_enabled")) != NULL) put_varint_f(&lw, 9, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "tx_power")) != NULL) put_i32_f(&lw, 10, (int32_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "channel_num")) != NULL) put_varint_f(&lw, 11, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "override_duty_cycle")) != NULL) put_varint_f(&lw, 12, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "sx126x_rx_boosted_gain")) != NULL) put_varint_f(&lw, 13, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "override_frequency")) != NULL) put_f32_f(&lw, 14, (float)mj_num(v, 0));
        if ((v = mj_obj(lora, "pa_fan_disabled")) != NULL) put_varint_f(&lw, 15, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "ignore_mqtt")) != NULL) put_varint_f(&lw, 104, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "serial_hal_only")) != NULL) put_varint_f(&lw, 107, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "transparent_mode")) != NULL) put_varint_f(&lw, 108, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "config_ok_to_mqtt")) != NULL) put_varint_f(&lw, 105, mj_bool(v, false) ? 1 : 0);
        if ((v = mj_obj(lora, "fem_lna_mode")) != NULL) put_varint_f(&lw, 106, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(lora, "ignore_incoming")) != NULL && mj_type(v) == MJ_ARR) {
            /* UNPACKED-форма (декодер принимает обе; прошивка шлёт packed —
               packed-ветку проверяет отдельный сценарий через raw/hex) */
            for (size_t i = 0; i < mj_len(v); i++) {
                const MjValue *it = mj_arr(v, i);
                if (it != NULL) put_varint_f(&lw, 103, (uint64_t)mj_num(it, 0));
            }
        }
        if (lw.overflow) { seterr(err, err_cap, "config: lora переполнение"); return false; }
        put_bytes_f(&w, 6, lr, lw.len);
    }

    /* bluetooth=7: mode=2, fixed_pin=3 */
    const MjValue *bt = mj_obj(s, "bluetooth");
    if (bt != NULL && mj_type(bt) == MJ_OBJ) {
        uint8_t bb[64];
        MeshcWriter bw;
        meshc_writer_init(&bw, bb, sizeof(bb));
        const MjValue *v;
        if ((v = mj_obj(bt, "mode")) != NULL) put_varint_f(&bw, 2, (uint64_t)mj_num(v, 0));
        if ((v = mj_obj(bt, "fixed_pin")) != NULL) put_varint_f(&bw, 3, (uint64_t)mj_num(v, 0));
        if (bw.overflow) { seterr(err, err_cap, "config: bluetooth переполнение"); return false; }
        put_bytes_f(&w, 7, bb, bw.len);
    }
    if (w.overflow) { seterr(err, err_cap, "config: переполнение"); return false; }

    MeshcWriter ow;
    meshc_writer_init(&ow, buf, cap);
    put_bytes_f(&ow, 5, cfg, w.len); /* FromRadio.config */
    if (ow.overflow) { seterr(err, err_cap, "config: переполнение буфера"); return false; }
    *out_len = ow.len;
    return true;
}

static bool enc_metadata_step(const MjValue *s, uint8_t *buf, size_t cap,
                              size_t *out_len, char *err, size_t err_cap) {
    const MjValue *v = mj_obj(s, "firmware_version");
    if (v == NULL) { seterr(err, err_cap, "metadata: firmware_version обязателен"); return false; }
    uint8_t md[128];
    MeshcWriter w;
    meshc_writer_init(&w, md, sizeof(md));
    put_str_f(&w, 1, mj_str(v, ""));
    if (w.overflow) { seterr(err, err_cap, "metadata: переполнение"); return false; }
    MeshcWriter ow;
    meshc_writer_init(&ow, buf, cap);
    put_bytes_f(&ow, 13, md, w.len); /* FromRadio.metadata */
    if (ow.overflow) { seterr(err, err_cap, "metadata: переполнение буфера"); return false; }
    *out_len = ow.len;
    return true;
}

/* ---- Payload-билдеры пакетов ---- */

static bool enc_payload(const MjValue *s, uint32_t portnum,
                        uint8_t *buf, size_t cap, size_t *out_len,
                        char *err, size_t err_cap) {
    /* Escape-hatch: payload_hex перекрывает всё */
    const MjValue *vx = mj_obj(s, "payload_hex");
    if (vx != NULL) {
        const char *hx = mj_str(vx, "");
        long n = hex_decode(hx, strlen(hx), buf, cap);
        if (n < 0) { seterr(err, err_cap, "packet: плохой payload_hex"); return false; }
        *out_len = (size_t)n;
        return true;
    }
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    const MjValue *v;
    switch (portnum) {
    case EMUL_PORT_TEXT: {
        v = mj_obj(s, "text");
        if (v == NULL || !mj_is_str(v)) {
            seterr(err, err_cap, "packet text: поле text (строка) обязательно");
            return false;
        }
        const char *t = mj_str(v, "");
        size_t tl = strlen(t);
        if (tl > cap) { seterr(err, err_cap, "packet text: переполнение"); return false; }
        memcpy(buf, t, tl);
        *out_len = tl;
        return true;
    }
    case EMUL_PORT_POSITION: {
        size_t n = enc_position(s, buf, cap);
        if (n == 0) { seterr(err, err_cap, "packet position: переполнение"); return false; }
        *out_len = n;
        return true;
    }
    case EMUL_PORT_NODEINFO: {
        size_t n = enc_user(s, buf, cap);
        if (n == 0) { seterr(err, err_cap, "packet nodeinfo: переполнение"); return false; }
        *out_len = n;
        return true;
    }
    case EMUL_PORT_ROUTING: {
        /* Routing{error_reason=3}; 0 = ACK (NONE), != 0 — причина NAK */
        v = mj_obj(s, "routing_error");
        put_i32_f(&w, 3, v != NULL ? (int32_t)mj_num(v, 0) : 0);
        if (w.overflow) { seterr(err, err_cap, "packet routing: переполнение"); return false; }
        *out_len = w.len;
        return true;
    }
    case EMUL_PORT_TELEMETRY: {
        /* Telemetry{time=1 fixed32, device_metrics=2, environment_metrics=3,
           power_metrics=5} */
        uint8_t dm[256], em[512], pm[256];
        if ((v = mj_obj(s, "tel_time")) != NULL) put_fixed32_f(&w, 1, (uint32_t)mj_num(v, 0));
        const MjValue *td = mj_obj(s, "tel_device");
        if (td != NULL) {
            size_t n = enc_device_metrics(td, dm, sizeof(dm));
            if (n == 0) { seterr(err, err_cap, "packet telemetry: device переполнение"); return false; }
            put_bytes_f(&w, 2, dm, n);
        }
        const MjValue *te = mj_obj(s, "tel_env");
        if (te != NULL) {
            MeshcWriter ew;
            meshc_writer_init(&ew, em, sizeof(em));
            const MjValue *ev;
            if ((ev = mj_obj(te, "temperature")) != NULL) put_f32_f(&ew, 1, (float)mj_num(ev, 0));
            if ((ev = mj_obj(te, "humidity")) != NULL) put_f32_f(&ew, 2, (float)mj_num(ev, 0));
            if ((ev = mj_obj(te, "pressure")) != NULL) put_f32_f(&ew, 3, (float)mj_num(ev, 0));
            if ((ev = mj_obj(te, "gas_resistance")) != NULL) put_f32_f(&ew, 4, (float)mj_num(ev, 0));
            if ((ev = mj_obj(te, "voltage")) != NULL) put_f32_f(&ew, 5, (float)mj_num(ev, 0));
            if ((ev = mj_obj(te, "current")) != NULL) put_f32_f(&ew, 6, (float)mj_num(ev, 0));
            if ((ev = mj_obj(te, "iaq")) != NULL) put_varint_f(&ew, 7, (uint64_t)mj_num(ev, 0));
            if (ew.overflow) { seterr(err, err_cap, "packet telemetry: env переполнение"); return false; }
            put_bytes_f(&w, 3, em, ew.len);
        }
        const MjValue *tp = mj_obj(s, "tel_power");
        if (tp != NULL) {
            MeshcWriter pw;
            meshc_writer_init(&pw, pm, sizeof(pm));
            const MjValue *pv;
            static const char *pkeys[6] = {"ch1_voltage", "ch1_current", "ch2_voltage",
                                           "ch2_current", "ch3_voltage", "ch3_current"};
            for (int i = 0; i < 6; i++) {
                if ((pv = mj_obj(tp, pkeys[i])) != NULL)
                    put_f32_f(&pw, (uint32_t)(i + 1), (float)mj_num(pv, 0));
            }
            if (pw.overflow) { seterr(err, err_cap, "packet telemetry: power переполнение"); return false; }
            put_bytes_f(&w, 5, pm, pw.len);
        }
        *out_len = w.len;
        return true;
    }
    case EMUL_PORT_TRACEROUTE: {
        /* RouteDiscovery{route=1 repeated fixed32} — unpacked-форма
           (декодер принимает обе) */
        v = mj_obj(s, "route");
        if (v == NULL || mj_type(v) != MJ_ARR) {
            seterr(err, err_cap, "packet traceroute: route (массив) обязателен");
            return false;
        }
        for (size_t i = 0; i < mj_len(v); i++) {
            const MjValue *it = mj_arr(v, i);
            if (it != NULL) put_fixed32_f(&w, 1, (uint32_t)mj_num(it, 0));
        }
        if (w.overflow) { seterr(err, err_cap, "packet traceroute: переполнение"); return false; }
        *out_len = w.len;
        return true;
    }
    case EMUL_PORT_ADMIN: {
        v = mj_obj(s, "admin_hex");
        if (v == NULL) {
            seterr(err, err_cap, "packet admin: admin_hex обязателен");
            return false;
        }
        const char *hx = mj_str(v, "");
        long n = hex_decode(hx, strlen(hx), buf, cap);
        if (n < 0) { seterr(err, err_cap, "packet admin: плохой admin_hex"); return false; }
        *out_len = (size_t)n;
        return true;
    }
    default: {
        char msg[96];
        snprintf(msg, sizeof(msg), "packet: неизвестный portnum %u", portnum);
        seterr(err, err_cap, msg);
        return false;
    }
    }
}

static bool portnum_of_step(const MjValue *s, uint32_t *out) {
    const MjValue *p = mj_obj(s, "portnum");
    if (p == NULL) return false;
    if (mj_is_num(p)) {
        double d = mj_num(p, 0);
        if (d < 0 || d > 65535) return false;
        *out = (uint32_t)d;
        return true;
    }
    const char *name = mj_str(p, NULL);
    if (name == NULL) return false;
    if (strcmp(name, "text") == 0) { *out = EMUL_PORT_TEXT; return true; }
    if (strcmp(name, "position") == 0) { *out = EMUL_PORT_POSITION; return true; }
    if (strcmp(name, "nodeinfo") == 0) { *out = EMUL_PORT_NODEINFO; return true; }
    if (strcmp(name, "routing") == 0) { *out = EMUL_PORT_ROUTING; return true; }
    if (strcmp(name, "admin") == 0) { *out = EMUL_PORT_ADMIN; return true; }
    if (strcmp(name, "telemetry") == 0) { *out = EMUL_PORT_TELEMETRY; return true; }
    if (strcmp(name, "traceroute") == 0) { *out = EMUL_PORT_TRACEROUTE; return true; }
    return false;
}

static bool enc_packet_step(MeshcEmul *e, const MjValue *s,
                            uint8_t *buf, size_t cap, size_t *out_len,
                            char *err, size_t err_cap) {
    uint32_t portnum;
    if (!portnum_of_step(s, &portnum)) {
        seterr(err, err_cap, "packet: portnum (строка или число) обязателен");
        return false;
    }
    /* Data{portnum=1, payload=2, want_response=3, request_id=6, reply_id=7,
       emoji=8}; payload собирается отдельно (enc_payload пишет в начало буфера) */
    uint8_t payload[EMUL_MAX_EVENT_BYTES];
    size_t plen = 0;
    if (!enc_payload(s, portnum, payload, sizeof(payload), &plen, err, err_cap))
        return false;
    uint8_t data[EMUL_MAX_EVENT_BYTES];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    put_varint_f(&dw, 1, portnum);
    if (plen > 0) put_bytes_f(&dw, 2, payload, plen);
    const MjValue *v;
    if ((v = mj_obj(s, "want_response")) != NULL)
        put_varint_f(&dw, 3, mj_bool(v, false) ? 1 : 0);
    if ((v = mj_obj(s, "request_id")) != NULL)
        put_fixed32_f(&dw, 6, (uint32_t)mj_num(v, 0));
    if ((v = mj_obj(s, "reply_id")) != NULL) {
        uint32_t rid = (uint32_t)mj_num(v, 0);
        if (rid != 0) put_fixed32_f(&dw, 7, rid);
    }
    if ((v = mj_obj(s, "emoji")) != NULL && mj_bool(v, false))
        put_fixed32_f(&dw, 8, 1);
    if (dw.overflow) { seterr(err, err_cap, "packet: Data переполнение"); return false; }

    /* MeshPacket{from=1, to=2, channel=3, decoded=4, id=6, rx_snr=8,
       hop_limit=9, want_ack=10, rx_rssi=12} */
    uint8_t pkt[EMUL_MAX_EVENT_BYTES];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    uint32_t addr;
    if ((v = mj_obj(s, "from")) != NULL) {
        if (!resolve_addr(v, e->my_node_num, &addr)) {
            seterr(err, err_cap, "packet: from — число или my/broadcast");
            return false;
        }
        put_fixed32_f(&pw, 1, addr);
    }
    if ((v = mj_obj(s, "to")) != NULL) {
        if (!resolve_addr(v, e->my_node_num, &addr)) {
            seterr(err, err_cap, "packet: to — число или my/broadcast");
            return false;
        }
        put_fixed32_f(&pw, 2, addr);
    }
    if ((v = mj_obj(s, "channel")) != NULL)
        put_varint_f(&pw, 3, (uint64_t)mj_num(v, 0));
    put_bytes_f(&pw, 4, data, dw.len);
    if ((v = mj_obj(s, "id")) != NULL) {
        put_fixed32_f(&pw, 6, (uint32_t)mj_num(v, 0));
    } else {
        put_fixed32_f(&pw, 6, e->next_packet_id);
    }
    e->next_packet_id++;
    if ((v = mj_obj(s, "rx_snr")) != NULL) put_f32_f(&pw, 8, (float)mj_num(v, 0));
    if ((v = mj_obj(s, "hop_limit")) != NULL) put_varint_f(&pw, 9, (uint64_t)mj_num(v, 0));
    if ((v = mj_obj(s, "want_ack")) != NULL)
        put_varint_f(&pw, 10, mj_bool(v, false) ? 1 : 0);
    if ((v = mj_obj(s, "rx_rssi")) != NULL)
        put_i32_f(&pw, 12, (int32_t)mj_num(v, 0));
    if (pw.overflow) { seterr(err, err_cap, "packet: MeshPacket переполнение"); return false; }

    MeshcWriter ow;
    meshc_writer_init(&ow, buf, cap);
    put_bytes_f(&ow, 2, pkt, pw.len); /* FromRadio.packet */
    if (ow.overflow) { seterr(err, err_cap, "packet: переполнение буфера"); return false; }
    *out_len = ow.len;
    return true;
}

/* ---- Диспетчер шагов ---- */

/* cc_id: -1 — подстановки нет; иначе id для config_complete "want_config".
   int64_t: id запроса — uint32 (может быть > INT32_MAX; int-сентинел -1
   терял бы большие id — баг parity-прогона 25.12). */
static bool enc_step(MeshcEmul *e, const MjValue *step, int64_t cc_id,
                     uint8_t *buf, size_t cap, size_t *out_len,
                     char *err, size_t err_cap) {
    const MjValue *vt = mj_obj(step, "type");
    if (vt == NULL || !mj_is_str(vt)) {
        seterr(err, err_cap, "шаг: поле type (строка) обязательно");
        return false;
    }
    const char *t = mj_str(vt, "");
    if (strcmp(t, "my_info") == 0)
        return enc_my_info_step(step, buf, cap, out_len, err, err_cap);
    if (strcmp(t, "node_info") == 0)
        return enc_node_info_step(step, buf, cap, out_len, err, err_cap);
    if (strcmp(t, "channel") == 0)
        return enc_channel_step(step, buf, cap, out_len, err, err_cap);
    if (strcmp(t, "config") == 0)
        return enc_config_step(step, buf, cap, out_len, err, err_cap);
    if (strcmp(t, "metadata") == 0)
        return enc_metadata_step(step, buf, cap, out_len, err, err_cap);
    if (strcmp(t, "packet") == 0)
        return enc_packet_step(e, step, buf, cap, out_len, err, err_cap);
    if (strcmp(t, "config_complete") == 0) {
        const MjValue *vi = mj_obj(step, "id");
        uint32_t id;
        if (vi == NULL) {
            if (cc_id < 0) {
                seterr(err, err_cap, "config_complete: id обязателен вне on_want_config");
                return false;
            }
            id = (uint32_t)cc_id;
        } else if (mj_is_str(vi) && strcmp(mj_str(vi, ""), "want_config") == 0) {
            if (cc_id < 0) {
                seterr(err, err_cap,
                       "config_complete: id=want_config допустим только в on_want_config");
                return false;
            }
            id = (uint32_t)(int64_t)cc_id;
        } else if (mj_is_num(vi)) {
            id = (uint32_t)mj_num(vi, 0);
        } else {
            seterr(err, err_cap, "config_complete: id — число или want_config");
            return false;
        }
        MeshcWriter ow;
        meshc_writer_init(&ow, buf, cap);
        put_varint_f(&ow, 7, id); /* FromRadio.config_complete_id */
        if (ow.overflow) { seterr(err, err_cap, "config_complete: переполнение"); return false; }
        *out_len = ow.len;
        return true;
    }
    if (strcmp(t, "raw") == 0) {
        const MjValue *vh = mj_obj(step, "hex");
        if (vh == NULL) { seterr(err, err_cap, "raw: hex обязателен"); return false; }
        const char *hx = mj_str(vh, "");
        long n = hex_decode(hx, strlen(hx), buf, cap);
        if (n < 0) { seterr(err, err_cap, "raw: плохой hex"); return false; }
        *out_len = (size_t)n;
        return true;
    }
    {
        char msg[128];
        snprintf(msg, sizeof(msg), "шаг: неизвестный type '%s'", t);
        seterr(err, err_cap, msg);
    }
    return false;
}

/* ---- Публичный API ---- */

bool meshc_emul_load(MeshcEmul **out, const char *json, char *err, size_t err_cap) {
    if (out == NULL) return false;
    *out = NULL;
    char jerr[EMUL_ERR_CAP];
    MjValue *root = mj_parse(json, jerr, sizeof(jerr));
    if (root == NULL) {
        seterr(err, err_cap, jerr);
        return false;
    }
    if (mj_type(root) != MJ_OBJ) {
        seterr(err, err_cap, "сценарий: корень — объект");
        mj_free(root);
        return false;
    }
    MeshcEmul *e = (MeshcEmul *)calloc(1, sizeof(MeshcEmul));
    if (e == NULL) {
        seterr(err, err_cap, "OOM");
        mj_free(root);
        return false;
    }
    e->root = root;
    e->my_node_num = (uint32_t)mj_num(mj_obj(root, "my_node_num"), 0);
    e->next_packet_id = 1000;
    e->auto_ack = mj_bool(mj_obj(root, "auto_ack"), false);
    e->auto_ack_error = (int32_t)mj_num(mj_obj(root, "auto_ack_error"), 0);

    const MjValue *emits = mj_obj(root, "emits");
    if (emits != NULL && mj_type(emits) == MJ_ARR) {
        for (size_t i = 0; i < mj_len(emits); i++) {
            const MjValue *step = mj_arr(emits, i);
            if (step == NULL || mj_type(step) != MJ_OBJ) {
                seterr2(err, err_cap, "шаг не объект", (int)i);
                meshc_emul_free(e);
                return false;
            }
            const MjValue *vt = mj_obj(step, "type");
            const char *t = mj_str(vt, "");
            if (strcmp(t, "disconnect") == 0 || strcmp(t, "reconnect") == 0) {
                EmulEvent ev;
                ev.kind = strcmp(t, "disconnect") == 0 ? MESHC_EMUL_DISCONNECT
                                                       : MESHC_EMUL_RECONNECT;
                ev.len = 0;
                if (!queue_push(e, &ev)) {
                    seterr(err, err_cap, "очередь событий переполнена");
                    meshc_emul_free(e);
                    return false;
                }
                continue;
            }
            uint8_t buf[EMUL_MAX_EVENT_BYTES];
            size_t len = 0;
            char serr[EMUL_ERR_CAP];
            if (!enc_step(e, step, -1, buf, sizeof(buf), &len, serr, sizeof(serr))) {
                seterr2(err, err_cap, serr, (int)i);
                meshc_emul_free(e);
                return false;
            }
            EmulEvent ev;
            ev.kind = MESHC_EMUL_BYTES;
            ev.len = len;
            memcpy(ev.bytes, buf, len);
            if (!queue_push(e, &ev)) {
                seterr(err, err_cap, "очередь событий переполнена");
                meshc_emul_free(e);
                return false;
            }
        }
    }
    e->want_cfg = mj_obj(root, "on_want_config");
    if (e->want_cfg != NULL && mj_type(e->want_cfg) != MJ_ARR) {
        seterr(err, err_cap, "on_want_config: массив шагов");
        meshc_emul_free(e);
        return false;
    }
    e->admin_get = mj_obj(root, "on_admin_get");
    if (e->admin_get != NULL && mj_type(e->admin_get) != MJ_OBJ) {
        seterr(err, err_cap, "on_admin_get: объект");
        meshc_emul_free(e);
        return false;
    }
    *out = e;
    return true;
}

void meshc_emul_free(MeshcEmul *e) {
    if (e == NULL) return;
    mj_free(e->root);
    free(e->queue);
    free(e);
}

int meshc_emul_next_event(MeshcEmul *e, uint8_t *buf, size_t cap,
                          char *err, size_t err_cap) {
    if (e == NULL) return MESHC_EMUL_NONE;
    EmulEvent ev;
    if (!queue_pop(e, &ev)) return MESHC_EMUL_NONE;
    if (ev.kind == MESHC_EMUL_BYTES) {
        e->last_event_len = ev.len;
        if (buf == NULL || cap < ev.len) {
            seterr(err, err_cap, "next_event: буфер меньше события");
            return MESHC_EMUL_BYTES; /* событие извлечено; данные потеряны — ошибка раннера */
        }
        memcpy(buf, ev.bytes, ev.len);
    }
    return ev.kind;
}

size_t meshc_emul_last_event_len(const MeshcEmul *e) {
    return e == NULL ? 0 : e->last_event_len;
}

size_t meshc_emul_pending_count(const MeshcEmul *e) {
    return e == NULL ? 0 : e->q_tail - e->q_head;
}

uint32_t meshc_emul_to_radio_count(const MeshcEmul *e) {
    return e == NULL ? 0 : e->to_radio_count;
}

/* ---- Ответ на want_config ---- */

static bool respond_want_config(MeshcEmul *e, uint32_t id, char *err, size_t err_cap) {
    if (e->want_cfg == NULL) return true;
    for (size_t i = 0; i < mj_len(e->want_cfg); i++) {
        const MjValue *step = mj_arr(e->want_cfg, i);
        /* Действия раннера допустимы и внутри on_want_config (сценарий
           реконнекта: дамп → disconnect → reconnect → второй дамп) */
        const MjValue *vt = mj_obj(step, "type");
        const char *t = mj_str(vt, "");
        if (strcmp(t, "disconnect") == 0 || strcmp(t, "reconnect") == 0) {
            EmulEvent av;
            av.kind = strcmp(t, "disconnect") == 0 ? MESHC_EMUL_DISCONNECT
                                                   : MESHC_EMUL_RECONNECT;
            av.len = 0;
            if (!queue_push(e, &av)) {
                seterr(err, err_cap, "очередь событий переполнена");
                return false;
            }
            continue;
        }
        uint8_t buf[EMUL_MAX_EVENT_BYTES];
        size_t len = 0;
        char serr[EMUL_ERR_CAP];
        if (!enc_step(e, step, (int64_t)id, buf, sizeof(buf), &len, serr, sizeof(serr))) {
            seterr2(err, err_cap, serr, (int)i);
            return false;
        }
        EmulEvent ev;
        ev.kind = MESHC_EMUL_BYTES;
        ev.len = len;
        memcpy(ev.bytes, buf, len);
        if (!queue_push(e, &ev)) {
            seterr(err, err_cap, "очередь событий переполнена");
            return false;
        }
    }
    return true;
}

/* ---- Разбор ToRadio ---- */

/* Ищет в AdminMessage get-запросы; выставляет флаги и request_id. */
static void scan_admin_message(const uint8_t *p, size_t n, uint32_t request_id,
                               bool *is_canned, bool *is_module, bool *is_config) {
    MeshcReader r;
    meshc_reader_init(&r, p, n);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        if (wire == MESHC_WIRE_VARINT) {
            uint64_t v = meshc_reader_read_varint(&r);
            if (field == 10) *is_canned = v != 0;
            else if (field == 7) *is_module = v != 0;
            else if (field == 5) *is_config = v != 0;
        } else {
            if (!meshc_reader_skip_field(&r, wire)) return;
        }
        if (r.error) return;
    }
    (void)request_id;
}

/* Ставит в очередь ADMIN_APP-ответ (canned-строка или raw AdminMessage-hex). */
static bool queue_admin_response(MeshcEmul *e, const uint8_t *admin_msg, size_t admin_len,
                                 uint32_t request_id, char *err, size_t err_cap) {
    uint8_t data[1024];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    put_varint_f(&dw, 1, EMUL_PORT_ADMIN);
    put_bytes_f(&dw, 2, admin_msg, admin_len);
    if (request_id != 0) put_fixed32_f(&dw, 6, request_id);
    if (dw.overflow) { seterr(err, err_cap, "admin-ответ: Data переполнение"); return false; }

    uint8_t pkt[1024];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    put_fixed32_f(&pw, 1, e->my_node_num); /* from */
    put_fixed32_f(&pw, 2, e->my_node_num); /* to */
    put_bytes_f(&pw, 4, data, dw.len);
    put_fixed32_f(&pw, 6, e->next_packet_id);
    e->next_packet_id++;
    if (pw.overflow) { seterr(err, err_cap, "admin-ответ: MeshPacket переполнение"); return false; }

    uint8_t fr[EMUL_MAX_EVENT_BYTES];
    MeshcWriter ow;
    meshc_writer_init(&ow, fr, sizeof(fr));
    put_bytes_f(&ow, 2, pkt, pw.len);
    if (ow.overflow) { seterr(err, err_cap, "admin-ответ: переполнение"); return false; }

    EmulEvent ev;
    ev.kind = MESHC_EMUL_BYTES;
    ev.len = ow.len;
    memcpy(ev.bytes, fr, ow.len);
    if (!queue_push(e, &ev)) {
        seterr(err, err_cap, "очередь событий переполнена");
        return false;
    }
    return true;
}

/* Авто-ACK/NAK (сценарий auto_ack): рация подтверждает want_ack-пакеты
   сессии routing-пакетом {request_id = id исходного пакета, error_reason}.
   Сессия коррелирует по pkt_request_id (pendingAcks) — см. handlePacketEvent. */
static bool queue_auto_ack(MeshcEmul *e, uint32_t pkt_id, uint32_t to, int32_t error) {
    uint8_t routing[16];
    MeshcWriter rw;
    meshc_writer_init(&rw, routing, sizeof(routing));
    put_i32_f(&rw, 3, error); /* Routing{error_reason=3} */
    if (rw.overflow) return false;

    uint8_t data[64];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    put_varint_f(&dw, 1, EMUL_PORT_ROUTING);
    put_bytes_f(&dw, 2, routing, rw.len);
    put_fixed32_f(&dw, 6, pkt_id); /* Data.request_id = id исходного пакета */
    if (dw.overflow) return false;

    uint8_t pkt[128];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    put_fixed32_f(&pw, 1, to != MESHC_BROADCAST_ADDR ? to : e->my_node_num);
    put_fixed32_f(&pw, 2, e->my_node_num);
    put_bytes_f(&pw, 4, data, dw.len);
    put_fixed32_f(&pw, 6, e->next_packet_id);
    e->next_packet_id++;
    if (pw.overflow) return false;

    uint8_t fr[512];
    MeshcWriter ow;
    meshc_writer_init(&ow, fr, sizeof(fr));
    put_bytes_f(&ow, 2, pkt, pw.len); /* FromRadio.packet */
    if (ow.overflow) return false;

    EmulEvent ev;
    ev.kind = MESHC_EMUL_BYTES;
    ev.len = ow.len;
    memcpy(ev.bytes, fr, ow.len);
    return queue_push(e, &ev);
}

static bool handle_to_radio_packet(MeshcEmul *e, const uint8_t *pkt, size_t pkt_len,
                                   char *err, size_t err_cap) {
    /* MeshPacket: to (2, fixed32), decoded (4), id (6, fixed32),
       want_ack (10). Поля идут не по порядку (decoded раньше id) —
       полный проход без break. */
    MeshcReader r;
    meshc_reader_init(&r, pkt, pkt_len);
    const uint8_t *data = NULL;
    size_t data_len = 0;
    uint32_t pkt_id = 0, pkt_to = 0;
    bool want_ack = false;
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return true; /* битый пакет — тишина */
        if (field == 2 && wire == MESHC_WIRE_FIXED32) {
            pkt_to = meshc_reader_read_fixed32(&r);
        } else if (field == 4 && wire == MESHC_WIRE_LEN) {
            data = meshc_reader_read_bytes(&r, &data_len);
        } else if (field == 6 && wire == MESHC_WIRE_FIXED32) {
            pkt_id = meshc_reader_read_fixed32(&r);
        } else if (field == 10 && wire == MESHC_WIRE_VARINT) {
            want_ack = meshc_reader_read_varint(&r) != 0;
        } else if (!meshc_reader_skip_field(&r, wire)) {
            return true;
        }
    }
    if (data == NULL) return true;

    /* Data → portnum (1), payload (2), request_id (6 fixed32) */
    MeshcReader dr;
    meshc_reader_init(&dr, data, data_len);
    uint32_t portnum = 0, request_id = 0;
    const uint8_t *payload = NULL;
    size_t payload_len = 0;
    while (meshc_reader_has_more(&dr)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&dr, &field, &wire)) return true;
        if (field == 1 && wire == MESHC_WIRE_VARINT) portnum = (uint32_t)meshc_reader_read_varint(&dr);
        else if (field == 2 && wire == MESHC_WIRE_LEN) payload = meshc_reader_read_bytes(&dr, &payload_len);
        else if (field == 6 && wire == MESHC_WIRE_FIXED32) request_id = meshc_reader_read_fixed32(&dr);
        else if (!meshc_reader_skip_field(&dr, wire)) return true;
        if (dr.error) return true;
    }
    /* Авто-ACK/NAK на отправку сессии (want_ack-пакеты; admin-запросы
       коррелируются иначе — payload-ответ/pending-флаг) */
    if (e->auto_ack && want_ack && portnum != EMUL_PORT_ADMIN) {
        if (!queue_auto_ack(e, pkt_id, pkt_to, e->auto_ack_error)) {
            seterr(err, err_cap, "auto_ack: очередь переполнена");
            return false;
        }
        return true;
    }

    if (portnum != EMUL_PORT_ADMIN || payload == NULL || e->admin_get == NULL)
        return true;

    bool is_canned = false, is_module = false, is_config = false;
    scan_admin_message(payload, payload_len, request_id, &is_canned, &is_module, &is_config);
    if (!is_canned && !is_module && !is_config) return true;

    /* приоритет: canned → module → config (первый настроенный ответ) */
    if (is_canned) {
        const MjValue *vm = mj_obj(e->admin_get, "canned_messages");
        if (vm != NULL && mj_is_str(vm)) {
            uint8_t am[512];
            MeshcWriter aw;
            meshc_writer_init(&aw, am, sizeof(am));
            put_str_f(&aw, 11, mj_str(vm, "")); /* AdminMessage{get_canned..._response=11} */
            if (aw.overflow) { seterr(err, err_cap, "admin-ответ: canned переполнение"); return false; }
            return queue_admin_response(e, am, aw.len, request_id, err, err_cap);
        }
    }
    if (is_module) {
        const MjValue *vh = mj_obj(e->admin_get, "module_config_hex");
        if (vh != NULL) {
            uint8_t am[512];
            long n = hex_decode(mj_str(vh, ""), strlen(mj_str(vh, "")), am, sizeof(am));
            if (n < 0) { seterr(err, err_cap, "on_admin_get: плохой module_config_hex"); return false; }
            return queue_admin_response(e, am, (size_t)n, request_id, err, err_cap);
        }
    }
    if (is_config) {
        const MjValue *vh = mj_obj(e->admin_get, "config_hex");
        if (vh != NULL) {
            uint8_t am[512];
            long n = hex_decode(mj_str(vh, ""), strlen(mj_str(vh, "")), am, sizeof(am));
            if (n < 0) { seterr(err, err_cap, "on_admin_get: плохой config_hex"); return false; }
            return queue_admin_response(e, am, (size_t)n, request_id, err, err_cap);
        }
    }
    /* Не настроено — тишина («рация не ответила») */
    return true;
}

bool meshc_emul_feed_to_radio(MeshcEmul *e, const uint8_t *data, size_t len,
                              char *err, size_t err_cap) {
    if (e == NULL) return false;
    MeshcReader r;
    meshc_reader_init(&r, data, len);
    bool fed = false;
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) {
            seterr(err, err_cap, "ToRadio: битый тег");
            return false;
        }
        if (field == 3 && wire == MESHC_WIRE_VARINT) {
            uint32_t id = (uint32_t)meshc_reader_read_varint(&r);
            fed = true;
            if (!respond_want_config(e, id, err, err_cap)) return false;
        } else if (field == 1 && wire == MESHC_WIRE_LEN) {
            size_t n = 0;
            const uint8_t *pkt = meshc_reader_read_bytes(&r, &n);
            if (pkt == NULL) {
                seterr(err, err_cap, "ToRadio: packet обрезан");
                return false;
            }
            fed = true;
            if (!handle_to_radio_packet(e, pkt, n, err, err_cap)) return false;
        } else {
            if (!meshc_reader_skip_field(&r, wire)) {
                seterr(err, err_cap, "ToRadio: поле с ошибкой пропуска");
                return false;
            }
        }
        if (r.error) {
            seterr(err, err_cap, "ToRadio: ошибка разбора");
            return false;
        }
    }
    if (fed) e->to_radio_count++;
    return true;
}
