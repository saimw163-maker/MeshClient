/*
 * MeshCCtests — pure-C прогон ядра MeshC.
 *
 * Те же сценарии, что и в Swift-наборе (MeshCTests), но без зависимостей:
 * собираются хостовым clang, Android NDK и Linux-компилятором.
 * Запуск: .build/ctests/meshc_ctests_host (или Scripts/run_ctests.sh).
 *
 * Покрывает: varint (golden/fuzz/errors), реальные сбойные пакеты из
 * живого дампа firmware 2.7.19, неизвестные LEN-поля, goldens кодирования,
 * decoding reaction/routing/nodeinfo-пакетов.
 */
#include "mesh_codec.h"
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

static int g_checks = 0;
static int g_failures = 0;

#define CHECK(cond, name) do { \
    g_checks++; \
    if (!(cond)) { g_failures++; \
        printf("  x %s (строка %d)\n", name, __LINE__); } \
} while (0)

#define EXPECT_U64(actual, expected, name) do { \
    g_checks++; \
    unsigned long long a_ = (unsigned long long)(actual); \
    unsigned long long e_ = (unsigned long long)(expected); \
    if (a_ != e_) { g_failures++; \
        printf("  x %s: %llu != %llu (строка %d)\n", name, a_, e_, __LINE__); } \
} while (0)

#define EXPECT_STR(actual, expected, name) do { \
    g_checks++; \
    if (strcmp((actual), (expected)) != 0) { g_failures++; \
        printf("  x %s: \"%s\" != \"%s\" (строка %d)\n", (actual), (expected), name, __LINE__); } \
} while (0)

/* ------------------------------------------------------------------ */
/* Хелперы телеметрии                                                  */
/* ------------------------------------------------------------------ */
static uint32_t tel_f32bits(float f) {
    uint32_t bits;
    memcpy(&bits, &f, sizeof(bits));
    return bits;
}

#define CHECK_F(actual, lo, hi, name) do { \
    g_checks++; \
    float a_ = (actual); \
    if (!(a_ > (lo) && a_ < (hi))) { g_failures++; \
        printf("  x %s: %f вне (%f, %f) (строка %d)\n", name, (double)a_, \
               (double)(lo), (double)(hi), __LINE__); } \
} while (0)

/* ------------------------------------------------------------------ */
/* Varint: golden vectors + asm vs reference + round-trip              */
/* ------------------------------------------------------------------ */
static void test_varint_golden(void) {
    struct { uint64_t value; uint8_t bytes[10]; size_t len; } vectors[] = {
        { 0ULL,                    {0x00}, 1 },
        { 1ULL,                    {0x01}, 1 },
        { 127ULL,                  {0x7F}, 1 },
        { 128ULL,                  {0x80, 0x01}, 2 },
        { 300ULL,                  {0xAC, 0x02}, 2 },
        { 16383ULL,                {0xFF, 0x7F}, 2 },
        { 16384ULL,                {0x80, 0x80, 0x01}, 3 },
        { 268435455ULL,            {0xFF, 0xFF, 0xFF, 0x7F}, 4 },
        { 268435456ULL,            {0x80, 0x80, 0x80, 0x80, 0x01}, 5 },
        { 4294967295ULL,           {0xFF, 0xFF, 0xFF, 0xFF, 0x0F}, 5 },
        { 18446744073709551615ULL, {0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x01}, 10 },
    };
    for (size_t i = 0; i < sizeof(vectors)/sizeof(vectors[0]); i++) {
        uint8_t out[16];
        memset(out, 0xEE, sizeof(out));
        size_t n = meshc_varint_encode(vectors[i].value, out);
        EXPECT_U64(n, vectors[i].len, "golden: длина");
        CHECK(n == vectors[i].len && memcmp(out, vectors[i].bytes, vectors[i].len) == 0,
              "golden: байты");
        uint8_t ref[16];
        size_t nr = meshc_varint_encode_ref(vectors[i].value, ref);
        CHECK(nr == n && memcmp(ref, out, n) == 0, "golden: asm == reference");
        uint64_t back = 0;
        size_t dn = meshc_varint_decode(out, n, &back);
        EXPECT_U64(dn, n, "golden: decode длина");
        EXPECT_U64(back, vectors[i].value, "golden: round-trip");
    }
}

static void test_varint_fuzz(void) {
    uint64_t state = 0x12345678ABCDEF01ULL;
    for (int i = 0; i < 200000; i++) {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17;
        uint8_t a[16], b[16];
        size_t na = meshc_varint_encode(state, a);
        size_t nb = meshc_varint_encode_ref(state, b);
        g_checks += 2;
        if (na != nb || memcmp(a, b, na) != 0) {
            g_failures++; printf("  x fuzz encode, итерация %d\n", i);
        }
        uint64_t da = 0, db = 0;
        size_t dna = meshc_varint_decode(a, na, &da);
        size_t dnb = meshc_varint_decode_ref(a, na, &db);
        g_checks += 2;
        if (dna != dnb || da != db || da != state) {
            g_failures++; printf("  x fuzz decode, итерация %d\n", i);
        }
    }
}

static void test_varint_errors(void) {
    uint64_t out = 12345;
    uint8_t empty[1] = {0};
    EXPECT_U64(meshc_varint_decode(empty, 0, &out), 0, "ошибка: пустой ввод");
    uint8_t trunc[2] = {0x80, 0x80};
    EXPECT_U64(meshc_varint_decode(trunc, 2, &out), 0, "ошибка: обрезанный varint");
    uint8_t overflow[11];
    memset(overflow, 0x80, 10); overflow[10] = 0x01;
    EXPECT_U64(meshc_varint_decode(overflow, 11, &out), 0, "ошибка: 11 байт");
    uint8_t ten[10];
    memset(ten, 0x80, 10);
    EXPECT_U64(meshc_varint_decode(ten, 10, &out), 0, "ошибка: 10 continuation-байт");
    /* asm и reference должны одинаково отказывать */
    CHECK(meshc_varint_decode_ref(overflow, 11, &out) == 0, "ошибка: ref согласен");
}

/* ------------------------------------------------------------------ */
/* Реальные сбойные пакеты из живого дампа firmware 2.7.19             */
/* (diag-лог 2026-12-15; регрессия бага двойного пропуска LEN-полей)   */
/* ------------------------------------------------------------------ */
static void test_captured_packets(void) {
    static const uint8_t p0[] = {0x4a, 0x02, 0x42, 0x00};
    static const uint8_t p1[] = {0x4a, 0x02, 0x6a, 0x00};
    static const uint8_t p2[] = {0x4a, 0x02, 0x1a, 0x00};
    static const uint8_t p3[] = {0x4a, 0x02, 0x12, 0x00};
    static const uint8_t p4[] = {0x4a, 0x02, 0x4a, 0x00};
    static const uint8_t p5[] = {0x4a, 0x08, 0x32, 0x06, 0x08, 0xff, 0xff, 0xff, 0xff, 0x07};
    static const uint8_t p6[] = {0x4a, 0x06, 0x62, 0x04, 0x10, 0x2d, 0x38, 0x01};
    static const uint8_t p7[] = {0x4a, 0x04, 0x3a, 0x02, 0x48, 0x01};
    static const uint8_t p8[] = {0x4a, 0x0c, 0x5a, 0x0a, 0x10, 0x0a, 0x18, 0xa9, 0x01,
                                 0x20, 0x5f, 0x28, 0x84, 0x01};
    static const uint8_t p9[] = {0x2a, 0x0f, 0x1a, 0x0d, 0x20, 0x3c, 0x30, 0xff, 0xff,
                                 0xff, 0xff, 0x0f, 0x38, 0xac, 0x02, 0x40, 0x0a};
    static const uint8_t p10[] = {0x1a, 0x15, 0x08, 0x84, 0xbf, 0xa5, 0xdd, 0x0b, 0x40, 0x0c,
                                  0x58, 0xf8, 0xeb, 0x01, 0x6a, 0x05,
                                  't','b','e','a','m','x','n'};
    const uint8_t *packets[] = {p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10};
    const size_t sizes[] = {sizeof(p0), sizeof(p1), sizeof(p2), sizeof(p3), sizeof(p4),
                            sizeof(p5), sizeof(p6), sizeof(p7), sizeof(p8), sizeof(p9),
                            sizeof(p10)};
    for (size_t i = 0; i < sizeof(packets)/sizeof(packets[0]); i++) {
        MeshcFromRadioEvent evt;
        bool ok = meshc_dec_from_radio(packets[i], sizes[i], &evt);
        CHECK(ok, "captured: пакет декодируется");
    }
    /* p10 — my_info с pio_env: проверяем распознавание */
    MeshcFromRadioEvent evt;
    meshc_dec_from_radio(p10, sizeof(p10), &evt);
    EXPECT_U64(evt.type, MESHC_EVT_MY_INFO, "captured: my_info распознан");
    EXPECT_U64(evt.reboot_count, 12, "captured: reboot_count");
}

/* ------------------------------------------------------------------ */
/* Незнакомые LEN-поля (pio_env, public_key, хвостовые)                */
/* ------------------------------------------------------------------ */
static void test_unknown_len_fields(void) {
    uint8_t mi[64];
    MeshcWriter mw;
    meshc_writer_init(&mw, mi, sizeof(mi));
    meshc_writer_put_tag(&mw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 3148439428);
    meshc_writer_put_tag(&mw, 8, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 5);
    meshc_writer_put_message(&mw, 13, (const uint8_t *)"tbeamxn", 7); /* pio_env */

    uint8_t pkt[128];
    MeshcWriter w;
    meshc_writer_init(&w, pkt, sizeof(pkt));
    meshc_writer_put_message(&w, 3, mi, mw.len);
    /* Незнакомое поле: field 99, LEN 2 */
    meshc_writer_put_tag(&w, 99, MESHC_WIRE_LEN);
    meshc_writer_put_varint(&w, 2);
    meshc_writer_put_u8(&w, 0x00);
    meshc_writer_put_u8(&w, 0x00);
    CHECK(!w.overflow, "unknown LEN: сборка без overflow");

    MeshcFromRadioEvent evt;
    bool ok = meshc_dec_from_radio(pkt, w.len, &evt);
    CHECK(ok, "unknown LEN: my_info + pio_env + хвост декодируются");
    EXPECT_U64(evt.my_node_num, 3148439428, "unknown LEN: my_node_num сохранён");
    EXPECT_U64(evt.reboot_count, 5, "unknown LEN: reboot_count сохранён");
}

/* ------------------------------------------------------------------ */
/* Goldens кодирования                                                  */
/* ------------------------------------------------------------------ */
static void test_encode_goldens(void) {
    uint8_t buf[32];
    size_t n = meshc_enc_want_config_id(buf, sizeof(buf), 12345);
    uint8_t expected[] = {0x18, 0xB9, 0x60};
    CHECK(n == 3 && memcmp(buf, expected, 3) == 0, "golden: want_config_id");
}

/* ------------------------------------------------------------------ */
/* Reactions: FromRadio{packet{decoded{portnum=1, reply_id, emoji}}}    */
/* ------------------------------------------------------------------ */
static void test_reaction_decode(void) {
    uint8_t data[64];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 1); /* portnum TEXT_MESSAGE */
    meshc_writer_put_tag(&dw, 2, MESHC_WIRE_LEN);
    meshc_writer_put_varint(&dw, 2);
    meshc_writer_put_u8(&dw, 'h');
    meshc_writer_put_u8(&dw, 'i');
    meshc_writer_put_tag(&dw, 7, MESHC_WIRE_FIXED32); /* reply_id */
    meshc_writer_put_fixed32(&dw, 0xABCD1234u);
    meshc_writer_put_tag(&dw, 8, MESHC_WIRE_FIXED32); /* Data.emoji */
    meshc_writer_put_fixed32(&dw, 1);

    uint8_t pkt[96];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 555); /* from (fixed32) */
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 21);  /* id (fixed32) */
    meshc_writer_put_message(&pw, 4, data, dw.len);

    uint8_t fr[160];
    MeshcWriter fw;
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 2, pkt, pw.len);

    MeshcFromRadioEvent evt;
    bool ok = meshc_dec_from_radio(fr, fw.len, &evt);
    CHECK(ok, "reaction: декодирован");
    EXPECT_U64(evt.pkt_portnum, 1, "reaction: portnum");
    EXPECT_U64(evt.pkt_reply_id, 0xABCD1234u, "reaction: reply_id");
    EXPECT_U64(evt.pkt_emoji_flag, 1, "reaction: emoji flag");
    EXPECT_U64(evt.pkt_id, 21, "reaction: packet id");
    CHECK(evt.pkt_payload_len == 2 && evt.pkt_payload[0] == 'h' && evt.pkt_payload[1] == 'i',
          "reaction: payload");
}

/* ------------------------------------------------------------------ */
/* Routing NAK + NodeInfo с позицией/метриками                          */
/* ------------------------------------------------------------------ */
static void test_routing_and_nodeinfo(void) {
    /* Routing{error_reason=3} */
    uint8_t routing[8];
    MeshcWriter rw;
    meshc_writer_init(&rw, routing, sizeof(routing));
    meshc_writer_put_tag(&rw, 3, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&rw, 3);

    uint8_t data[32];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 5); /* portnum ROUTING */
    meshc_writer_put_message(&dw, 2, routing, rw.len);

    uint8_t pkt[96];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 555); /* from (fixed32) */
    meshc_writer_put_tag(&pw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 0xFFFFFFFFu); /* to broadcast */
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 22);  /* id (fixed32) */
    meshc_writer_put_message(&pw, 4, data, dw.len);

    uint8_t fr[160];
    MeshcWriter fw;
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 2, pkt, pw.len);

    MeshcFromRadioEvent evt;
    bool ok = meshc_dec_from_radio(fr, fw.len, &evt);
    CHECK(ok, "routing: декодирован");
    EXPECT_U64(evt.pkt_portnum, 5, "routing: portnum");
    EXPECT_U64(evt.routing_error, 3, "routing: error_reason");
    EXPECT_U64(evt.pkt_from, 555, "routing: from");
    EXPECT_U64(evt.pkt_to, 0xFFFFFFFFu, "routing: to broadcast");

    /* NodeInfo{num=999, position, device_metrics, hops_away=2} */
    uint8_t pos[16];
    MeshcWriter posw;
    meshc_writer_init(&posw, pos, sizeof(pos));
    meshc_writer_put_tag(&posw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&posw, 532443100u);
    meshc_writer_put_tag(&posw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&posw, 501858300u);
    meshc_writer_put_tag(&posw, 3, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&posw, 150);

    uint8_t metrics[16];
    MeshcWriter mw;
    meshc_writer_init(&mw, metrics, sizeof(metrics));
    meshc_writer_put_tag(&mw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 87);

    uint8_t ni[96];
    MeshcWriter nw;
    meshc_writer_init(&nw, ni, sizeof(ni));
    meshc_writer_put_tag(&nw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&nw, 999);
    meshc_writer_put_message(&nw, 3, pos, posw.len);
    meshc_writer_put_message(&nw, 6, metrics, mw.len);
    meshc_writer_put_tag(&nw, 9, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&nw, 2);

    uint8_t fr2[192];
    MeshcWriter fw2;
    meshc_writer_init(&fw2, fr2, sizeof(fr2));
    meshc_writer_put_message(&fw2, 4, ni, nw.len);

    MeshcFromRadioEvent evt2;
    ok = meshc_dec_from_radio(fr2, fw2.len, &evt2);
    CHECK(ok, "nodeinfo: декодирован");
    EXPECT_U64(evt2.node_num, 999, "nodeinfo: num");
    CHECK(evt2.has_position && evt2.has_latitude && evt2.has_longitude, "nodeinfo: флаги позиции");
    EXPECT_U64(evt2.latitude_i, 532443100, "nodeinfo: latitude_i");
    EXPECT_U64(evt2.longitude_i, 501858300, "nodeinfo: longitude_i");
    CHECK(evt2.has_altitude, "nodeinfo: has_altitude");
    EXPECT_U64(evt2.altitude, 150, "nodeinfo: altitude");
    CHECK(evt2.has_device_metrics, "nodeinfo: device_metrics");
    EXPECT_U64(evt2.battery_level, 87, "nodeinfo: battery_level");
    EXPECT_U64(evt2.node_hops_away, 2, "nodeinfo: hops_away");
}


/* ------------------------------------------------------------------ */
/* NODEINFO_APP mesh-пакет: User из payload (находка S3)               */
/* ------------------------------------------------------------------ */
/* Хелпер: обёртка Data{portnum, payload} → MeshPacket{from, to, id} →
   FromRadio{packet}; возвращает FromRadio-байты в bufer. */
static size_t wrap_nodeinfo_packet(uint8_t *data, size_t data_len,
                                   uint32_t from, uint32_t to, uint32_t id,
                                   uint8_t *out, size_t out_cap) {
    uint8_t pkt[256];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, from);
    meshc_writer_put_tag(&pw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, to);
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, id);
    meshc_writer_put_message(&pw, 4, data, data_len);
    if (out_cap < pw.len + 2) return 0;
    out[0] = 0x12; /* FromRadio.packet = field 2, wire LEN */
    out[1] = (uint8_t)pw.len; /* длина < 128 — однобайтовый varint */
    memcpy(out + 2, pkt, pw.len);
    return pw.len + 2;
}

static void test_nodeinfo_packet(void) {
    /* Полный User: id/long/short/hw_model/role + неизвестное LEN-поле 12 */
    uint8_t user[96];
    MeshcWriter uw;
    meshc_writer_init(&uw, user, sizeof(user));
    meshc_writer_put_message(&uw, 1, (const uint8_t *)"!a1b2c3d4", 9);
    meshc_writer_put_message(&uw, 2, (const uint8_t *)"hbb_5f84", 8);
    meshc_writer_put_message(&uw, 3, (const uint8_t *)"HB", 2);
    meshc_writer_put_message(&uw, 12, (const uint8_t *)"xx", 2); /* пропустить */
    meshc_writer_put_tag(&uw, 5, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&uw, 5); /* hw_model */
    meshc_writer_put_tag(&uw, 7, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&uw, 2); /* role */

    uint8_t data[160];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 4); /* Data.portnum = NODEINFO_APP */
    meshc_writer_put_message(&dw, 2, user, uw.len);

    uint8_t fr[320];
    size_t fr_len = wrap_nodeinfo_packet(data, dw.len, 555, 0xFFFFFFFFu, 22,
                                         fr, sizeof(fr));
    CHECK(fr_len > 0, "nodeinfo-packet: обёртка собрана");

    MeshcFromRadioEvent evt;
    bool ok = meshc_dec_from_radio(fr, fr_len, &evt);
    CHECK(ok, "nodeinfo-packet: декодирован");
    CHECK(evt.type == MESHC_EVT_MESH_PACKET, "nodeinfo-packet: type=MESH_PACKET");
    EXPECT_U64(evt.pkt_portnum, 4, "nodeinfo-packet: portnum");
    EXPECT_U64(evt.pkt_from, 555, "nodeinfo-packet: from");
    CHECK(evt.has_nodeinfo_user, "nodeinfo-packet: has_nodeinfo_user");
    EXPECT_STR(evt.user_id, "!a1b2c3d4", "nodeinfo-packet: user id");
    EXPECT_STR(evt.long_name, "hbb_5f84", "nodeinfo-packet: long_name");
    EXPECT_STR(evt.short_name, "HB", "nodeinfo-packet: short_name");
    EXPECT_U64(evt.hw_model, 5, "nodeinfo-packet: hw_model");
    EXPECT_U64(evt.role, 2, "nodeinfo-packet: role");

    /* JSON: nodeinfo_* ключи (мост JNI/Android) */
    char buf[2048];
    size_t n = meshc_event_to_json(&evt, buf, sizeof(buf));
    CHECK(n > 0, "nodeinfo-packet: сериализован");
    CHECK(strstr(buf, "\"nodeinfo_present\":true") != NULL, "json: nodeinfo_present");
    CHECK(strstr(buf, "\"nodeinfo_user_id\":\"!a1b2c3d4\"") != NULL, "json: nodeinfo_user_id");
    CHECK(strstr(buf, "\"nodeinfo_long_name\":\"hbb_5f84\"") != NULL, "json: nodeinfo_long_name");
    CHECK(strstr(buf, "\"nodeinfo_short_name\":\"HB\"") != NULL, "json: nodeinfo_short_name");
    CHECK(strstr(buf, "\"nodeinfo_hw_model\":5") != NULL, "json: nodeinfo_hw_model");
    CHECK(strstr(buf, "\"nodeinfo_role\":2") != NULL, "json: nodeinfo_role");

    /* Пустой User (payload длины 0 — валиден): флаг выставлен, поля пустые */
    uint8_t data2[16];
    MeshcWriter dw2;
    meshc_writer_init(&dw2, data2, sizeof(data2));
    meshc_writer_put_tag(&dw2, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw2, 4);
    meshc_writer_put_tag(&dw2, 2, MESHC_WIRE_LEN); /* payload, len=0 */
    meshc_writer_put_varint(&dw2, 0);
    uint8_t fr2[320];
    size_t fr2_len = wrap_nodeinfo_packet(data2, dw2.len, 777, 0xFFFFFFFFu, 23,
                                          fr2, sizeof(fr2));
    ok = meshc_dec_from_radio(fr2, fr2_len, &evt);
    CHECK(ok, "nodeinfo-packet: пустой User декодирован");
    CHECK(evt.has_nodeinfo_user, "nodeinfo-packet: пустой User — флаг");
    EXPECT_STR(evt.long_name, "", "nodeinfo-packet: пустой User — long_name");
    EXPECT_U64(evt.hw_model, -1, "nodeinfo-packet: пустой User — hw_model=-1");
    n = meshc_event_to_json(&evt, buf, sizeof(buf));
    CHECK(n > 0 && strstr(buf, "\"nodeinfo_present\":true") != NULL,
          "json: пустой User — nodeinfo_present");
    CHECK(strstr(buf, "\"nodeinfo_hw_model\"") == NULL,
          "json: пустой User — без hw_model ключа");

    /* Битый User (обрезанное LEN-поле): пакет валиден, флаг не выставлен,
       JSON без nodeinfo_* ключей (сессия данные проигнорирует) */
    uint8_t badUser[] = {0x0A, 0xFF}; /* field 1, LEN=255 — за пределами буфера */
    uint8_t data3[16];
    MeshcWriter dw3;
    meshc_writer_init(&dw3, data3, sizeof(data3));
    meshc_writer_put_tag(&dw3, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw3, 4);
    meshc_writer_put_message(&dw3, 2, badUser, sizeof(badUser));
    uint8_t fr3[320];
    size_t fr3_len = wrap_nodeinfo_packet(data3, dw3.len, 888, 0xFFFFFFFFu, 24,
                                          fr3, sizeof(fr3));
    ok = meshc_dec_from_radio(fr3, fr3_len, &evt);
    CHECK(ok, "nodeinfo-packet: битый User — пакет валиден");
    CHECK(!evt.has_nodeinfo_user, "nodeinfo-packet: битый User — без флага");
    n = meshc_event_to_json(&evt, buf, sizeof(buf));
    CHECK(n > 0 && strstr(buf, "nodeinfo_present") == NULL,
          "json: битый User — без nodeinfo ключей");
}


/* ------------------------------------------------------------------ */
/* JSON-сериализация событий (JNI-мост, этап 3)                        */
/* ------------------------------------------------------------------ */
static void test_event_to_json(void) {
    char buf[2048];
    MeshcFromRadioEvent evt;

    /* my_info с pio_env (перехваченный пакет из регрессии) */
    static const uint8_t myInfo[] = {0x1a, 0x15, 0x08, 0x84, 0xbf, 0xa5, 0xdd, 0x0b, 0x40, 0x0c,
                                     0x58, 0xf8, 0xeb, 0x01, 0x6a, 0x05,
                                     't','b','e','a','m','x','n'};
    bool ok = meshc_dec_from_radio(myInfo, sizeof(myInfo), &evt);
    CHECK(ok, "json: my_info декодирован");
    size_t n = meshc_event_to_json(&evt, buf, sizeof(buf));
    CHECK(n > 0, "json: my_info сериализован");
    CHECK(strstr(buf, "\"type\":1") != NULL, "json: type=MY_INFO");
    CHECK(strstr(buf, "\"my_node_num\":3148439428") != NULL, "json: my_node_num");
    CHECK(strstr(buf, "\"reboot_count\":12") != NULL, "json: reboot_count");

    /* moduleConfig → type NONE → только {"type":0} */
    static const uint8_t modCfg[] = {0x4a, 0x02, 0x42, 0x00};
    ok = meshc_dec_from_radio(modCfg, sizeof(modCfg), &evt);
    CHECK(ok, "json: moduleConfig декодирован");
    n = meshc_event_to_json(&evt, buf, sizeof(buf));
    CHECK(n > 0 && strcmp(buf, "{\"type\":0}") == 0, "json: NONE = только type");

    /* MeshPacket: routing NAK (собираем как в test_routing_and_nodeinfo) */
    uint8_t routing[8];
    MeshcWriter rw;
    meshc_writer_init(&rw, routing, sizeof(routing));
    meshc_writer_put_tag(&rw, 3, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&rw, 3);
    uint8_t data[32];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 5);
    meshc_writer_put_message(&dw, 2, routing, rw.len);
    uint8_t pkt[96];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 555);
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 22);
    meshc_writer_put_message(&pw, 4, data, dw.len);
    uint8_t fr[160];
    MeshcWriter fw;
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 2, pkt, pw.len);
    ok = meshc_dec_from_radio(fr, fw.len, &evt);
    CHECK(ok, "json: routing-пакет декодирован");
    n = meshc_event_to_json(&evt, buf, sizeof(buf));
    CHECK(n > 0, "json: routing-пакет сериализован");
    CHECK(strstr(buf, "\"pkt_from\":555") != NULL, "json: pkt_from");
    CHECK(strstr(buf, "\"pkt_portnum\":5") != NULL, "json: pkt_portnum");
    CHECK(strstr(buf, "\"routing_error\":3") != NULL, "json: routing_error");
    CHECK(strstr(buf, "\"pkt_payload\":\"") != NULL, "json: payload hex");

    /* Переполнение буфера → 0 */
    char small[8];
    n = meshc_event_to_json(&evt, small, sizeof(small));
    CHECK(n == 0, "json: переполнение → 0");
}

/* ------------------------------------------------------------------ */
/* TELEMETRY_APP: варианты device/environment/power + неизвестный       */
/* ------------------------------------------------------------------ */
/* FromRadio{packet{decoded{portnum=67, payload=Telemetry}}} */
static void feed_telemetry(const uint8_t *telemetry, size_t tel_len,
                           MeshcFromRadioEvent *evt) {
    uint8_t data[160];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 67); /* portnum TELEMETRY_APP */
    meshc_writer_put_message(&dw, 2, telemetry, tel_len);

    uint8_t pkt[224];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 555); /* from */
    meshc_writer_put_tag(&pw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 0xFFFFFFFFu); /* to broadcast */
    meshc_writer_put_tag(&pw, 3, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&pw, 0); /* channel */
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 31); /* id */
    meshc_writer_put_message(&pw, 4, data, dw.len); /* decoded */

    uint8_t fr[288];
    MeshcWriter fw;
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 2, pkt, pw.len);

    bool ok = meshc_dec_from_radio(fr, fw.len, evt);
    CHECK(ok, "telemetry: FromRadio декодирован");
    EXPECT_U64(evt->pkt_portnum, 67, "telemetry: portnum");
}

static void test_telemetry_decode(void) {
    MeshcFromRadioEvent evt;
    uint8_t body[64], tel[96];
    MeshcWriter mw, tw;
    char json[1024];
    size_t n;

    /* DeviceMetrics{battery=87, voltage=4.05, channel_util=6.158,
       air_util=1.319, uptime=9370} + Telemetry.time.
       Масштаб: прошивка 2.7.x шлёт channel_utilization/air_util_tx В
       ПРОЦЕНТАХ 0–100 (не долях 0–1) — сверено с живым узлом и
       официальным клиентом (6.158 → «6.2%») */
    meshc_writer_init(&mw, body, sizeof(body));
    meshc_writer_put_tag(&mw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 87);
    meshc_writer_put_tag(&mw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(4.05f));
    meshc_writer_put_tag(&mw, 3, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(6.158f));
    meshc_writer_put_tag(&mw, 4, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(1.319f));
    meshc_writer_put_tag(&mw, 5, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 9370);

    meshc_writer_init(&tw, tel, sizeof(tel));
    meshc_writer_put_tag(&tw, 1, MESHC_WIRE_FIXED32); /* time */
    meshc_writer_put_fixed32(&tw, 1734400000u);
    meshc_writer_put_message(&tw, 2, body, mw.len); /* device_metrics */

    feed_telemetry(tel, tw.len, &evt);
    CHECK(evt.has_tel_payload, "telemetry device: has_tel_payload");
    EXPECT_U64(evt.tel_kind, MESHC_TEL_DEVICE, "telemetry device: kind");
    EXPECT_U64(evt.tel_time, 1734400000u, "telemetry device: time");
    CHECK(evt.has_device_metrics, "telemetry device: has_device_metrics");
    EXPECT_U64(evt.battery_level, 87, "telemetry device: battery");
    CHECK_F(evt.voltage, 4.04f, 4.06f, "telemetry device: voltage");
    CHECK_F(evt.channel_utilization, 6.15f, 6.16f, "telemetry device: channel_utilization");
    CHECK_F(evt.air_util_tx, 1.31f, 1.32f, "telemetry device: air_util_tx");
    CHECK(evt.has_uptime_seconds && evt.uptime_seconds == 9370,
          "telemetry device: uptime");

    n = meshc_event_to_json(&evt, json, sizeof(json));
    CHECK(n > 0, "telemetry device: JSON сериализован");
    CHECK(strstr(json, "\"tel_kind\":1") != NULL, "telemetry device: JSON tel_kind");
    CHECK(strstr(json, "\"battery_level\":87") != NULL, "telemetry device: JSON battery");
    CHECK(strstr(json, "\"uptime_seconds\":9370") != NULL, "telemetry device: JSON uptime");

    /* EnvironmentMetrics{temperature=21.5, humidity=48.25, pressure=1009.3,
       gas=120.0, voltage=3.71, current=0.045, iaq=75} */
    meshc_writer_init(&mw, body, sizeof(body));
    meshc_writer_put_tag(&mw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(21.5f));
    meshc_writer_put_tag(&mw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(48.25f));
    meshc_writer_put_tag(&mw, 3, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(1009.3f));
    meshc_writer_put_tag(&mw, 4, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(120.0f));
    meshc_writer_put_tag(&mw, 5, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(3.71f));
    meshc_writer_put_tag(&mw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(0.045f));
    meshc_writer_put_tag(&mw, 7, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 75);

    meshc_writer_init(&tw, tel, sizeof(tel));
    meshc_writer_put_message(&tw, 3, body, mw.len); /* environment_metrics */

    feed_telemetry(tel, tw.len, &evt);
    CHECK(evt.has_tel_payload, "telemetry env: has_tel_payload");
    EXPECT_U64(evt.tel_kind, MESHC_TEL_ENVIRONMENT, "telemetry env: kind");
    CHECK(evt.has_tel_temperature, "telemetry env: has temperature");
    CHECK_F(evt.tel_temperature, 21.4f, 21.6f, "telemetry env: temperature");
    CHECK(evt.has_tel_humidity, "telemetry env: has humidity");
    CHECK_F(evt.tel_humidity, 48.0f, 48.5f, "telemetry env: humidity");
    CHECK(evt.has_tel_pressure, "telemetry env: has pressure");
    CHECK_F(evt.tel_pressure, 1009.0f, 1009.6f, "telemetry env: pressure");
    CHECK(evt.has_tel_gas_resistance, "telemetry env: has gas_resistance");
    CHECK_F(evt.tel_gas_resistance, 119.0f, 121.0f, "telemetry env: gas_resistance");
    CHECK(evt.has_tel_env_voltage, "telemetry env: has voltage");
    CHECK_F(evt.tel_env_voltage, 3.70f, 3.72f, "telemetry env: voltage");
    CHECK(evt.has_tel_current, "telemetry env: has current");
    CHECK_F(evt.tel_current, 0.044f, 0.046f, "telemetry env: current");
    CHECK(evt.has_tel_iaq && evt.tel_iaq == 75, "telemetry env: iaq");

    n = meshc_event_to_json(&evt, json, sizeof(json));
    CHECK(n > 0, "telemetry env: JSON сериализован");
    CHECK(strstr(json, "\"tel_temperature\":21.500") != NULL,
          "telemetry env: JSON temperature");
    CHECK(strstr(json, "\"tel_iaq\":75") != NULL, "telemetry env: JSON iaq");

    /* PowerMetrics{ch1=5.12V/0.25A, ch2=3.3V/0.1A} (ch3 не передан) */
    meshc_writer_init(&mw, body, sizeof(body));
    meshc_writer_put_tag(&mw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(5.12f));
    meshc_writer_put_tag(&mw, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(0.25f));
    meshc_writer_put_tag(&mw, 3, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(3.3f));
    meshc_writer_put_tag(&mw, 4, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&mw, tel_f32bits(0.1f));

    meshc_writer_init(&tw, tel, sizeof(tel));
    meshc_writer_put_message(&tw, 5, body, mw.len); /* power_metrics */

    feed_telemetry(tel, tw.len, &evt);
    CHECK(evt.has_tel_payload, "telemetry power: has_tel_payload");
    EXPECT_U64(evt.tel_kind, MESHC_TEL_POWER, "telemetry power: kind");
    CHECK_F(evt.tel_ch1_voltage, 5.11f, 5.13f, "telemetry power: ch1 voltage");
    CHECK_F(evt.tel_ch1_current, 0.24f, 0.26f, "telemetry power: ch1 current");
    CHECK_F(evt.tel_ch2_voltage, 3.29f, 3.31f, "telemetry power: ch2 voltage");
    CHECK_F(evt.tel_ch2_current, 0.09f, 0.11f, "telemetry power: ch2 current");
    CHECK(isnan(evt.tel_ch3_voltage) && isnan(evt.tel_ch3_current),
          "telemetry power: ch3 не передан (NaN)");

    n = meshc_event_to_json(&evt, json, sizeof(json));
    CHECK(n > 0, "telemetry power: JSON сериализован");
    CHECK(strstr(json, "\"tel_ch1_voltage\":5.120") != NULL,
          "telemetry power: JSON ch1");
    CHECK(strstr(json, "\"tel_ch3_voltage\"") == NULL,
          "telemetry power: JSON ch3 пропущен");

    /* Неизвестный вариант (local_stats=6) → has_tel_payload=false, без crash */
    meshc_writer_init(&mw, body, sizeof(body));
    meshc_writer_put_tag(&mw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&mw, 42);
    meshc_writer_init(&tw, tel, sizeof(tel));
    meshc_writer_put_message(&tw, 6, body, mw.len); /* local_stats */
    feed_telemetry(tel, tw.len, &evt);
    CHECK(!evt.has_tel_payload, "telemetry unknown: has_tel_payload=false");
    EXPECT_U64(evt.tel_kind, 0, "telemetry unknown: kind=0");
    n = meshc_event_to_json(&evt, json, sizeof(json));
    CHECK(n > 0 && strstr(json, "tel_kind") == NULL,
          "telemetry unknown: JSON без tel-полей");
}

/* ------------------------------------------------------------------ */
/* Управление нодами: AdminMessage{uint32}-операции — структурная      */
/* проверка ToRadio-байтов (ToRadio → MeshPacket → Data → Admin)       */
/* ------------------------------------------------------------------ */

/* Минимальный TLV-ридер для тестов: одно поле за проход */
typedef struct {
    uint32_t field;
    uint32_t wire;
    uint64_t varint;
    uint32_t fixed32;
    const uint8_t *bytes;
    size_t len;
    bool found;
} TestField;

static bool test_read_varint(const uint8_t *buf, size_t len, size_t *pos, uint64_t *out) {
    uint64_t v = 0;
    int shift = 0;
    while (*pos < len && shift <= 63) {
        uint8_t b = buf[(*pos)++];
        v |= (uint64_t)(b & 0x7F) << shift;
        if ((b & 0x80) == 0) { *out = v; return true; }
        shift += 7;
    }
    return false;
}

static bool test_next_field(const uint8_t *buf, size_t len, size_t *pos, TestField *f) {
    memset(f, 0, sizeof(*f));
    if (*pos >= len) return false;
    uint64_t tag = 0;
    if (!test_read_varint(buf, len, pos, &tag)) return false;
    f->field = (uint32_t)(tag >> 3);
    f->wire = (uint32_t)(tag & 7u);
    if (f->wire == 0) {
        if (!test_read_varint(buf, len, pos, &f->varint)) return false;
    } else if (f->wire == 1) { /* fixed64 — в наших тестах не встречается */
        if (*pos + 8 > len) return false;
        *pos += 8;
    } else if (f->wire == 2) {
        uint64_t l = 0;
        if (!test_read_varint(buf, len, pos, &l)) return false;
        if (*pos + l > len) return false;
        f->bytes = buf + *pos;
        f->len = (size_t)l;
        *pos += (size_t)l;
    } else if (f->wire == 5) { /* fixed32 */
        if (*pos + 4 > len) return false;
        memcpy(&f->fixed32, buf + *pos, 4);
        *pos += 4;
    } else {
        return false;
    }
    f->found = true;
    return true;
}

static void test_node_admin_encoders(void) {
    struct OpCase {
        size_t (*enc)(uint8_t *, size_t, uint32_t, uint32_t, uint32_t);
        uint32_t field;
        const char *name;
    };
    const struct OpCase ops[] = {
        { meshc_enc_admin_remove_by_nodenum,    38, "remove_by_nodenum" },
        { meshc_enc_admin_set_favorite_node,    39, "set_favorite_node" },
        { meshc_enc_admin_remove_favorite_node, 40, "remove_favorite_node" },
        { meshc_enc_admin_set_ignored_node,     47, "set_ignored_node" },
        { meshc_enc_admin_remove_ignored_node,  48, "remove_ignored_node" },
        { meshc_enc_admin_toggle_muted_node,    49, "toggle_muted_node" },
    };
    const uint32_t MY = 0xA1B2C3D4u, NODE = 0x12345678u, PID = 0xDEADBEEFu;
    uint8_t buf[512];
    char name[96];

    for (size_t i = 0; i < sizeof(ops) / sizeof(ops[0]); i++) {
        size_t n = ops[i].enc(buf, sizeof(buf), PID, MY, NODE);
        snprintf(name, sizeof(name), "%s: закодирован", ops[i].name);
        CHECK(n > 0, name);
        if (n == 0) continue;

        /* ToRadio { packet=1 } */
        size_t pos = 0;
        TestField f;
        CHECK(test_next_field(buf, n, &pos, &f) && f.found && f.field == 1 && f.wire == 2,
              "nodeops: ToRadio.packet");

        /* MeshPacket { to=2 fixed32, decoded=4 LEN, id=6 fixed32 } */
        size_t ppos = 0;
        /* Буфер пакета — в отдельные переменные: f перезаписывается в цикле */
        const uint8_t *pkt = f.bytes;
        size_t pkt_len = f.len;
        TestField p_to, p_dec, p_id;
        bool got_to = false, got_dec = false, got_id = false;
        while (test_next_field(pkt, pkt_len, &ppos, &f)) {
            if (f.field == 2 && f.wire == 5) { p_to = f; got_to = true; }
            else if (f.field == 4 && f.wire == 2) { p_dec = f; got_dec = true; }
            else if (f.field == 6 && f.wire == 5) { p_id = f; got_id = true; }
        }
        snprintf(name, sizeof(name), "%s: MeshPacket.to == my_node_num", ops[i].name);
        CHECK(got_to && p_to.fixed32 == MY, name);
        snprintf(name, sizeof(name), "%s: MeshPacket.id == packet_id", ops[i].name);
        CHECK(got_id && p_id.fixed32 == PID, name);
        snprintf(name, sizeof(name), "%s: MeshPacket.decoded есть", ops[i].name);
        CHECK(got_dec, name);
        if (!got_dec) continue;

        /* Data { portnum=1 varint, payload=2 LEN } */
        size_t dpos = 0;
        uint32_t portnum = 0;
        const uint8_t *payload = NULL;
        size_t payload_len = 0;
        bool got_port = false, got_payload = false;
        while (test_next_field(p_dec.bytes, p_dec.len, &dpos, &f)) {
            if (f.field == 1 && f.wire == 0) { portnum = (uint32_t)f.varint; got_port = true; }
            else if (f.field == 2 && f.wire == 2) { payload = f.bytes; payload_len = f.len; got_payload = true; }
        }
        snprintf(name, sizeof(name), "%s: Data.portnum == ADMIN_APP", ops[i].name);
        CHECK(got_port && portnum == MESHC_PORT_ADMIN, name);
        snprintf(name, sizeof(name), "%s: Data.payload есть", ops[i].name);
        CHECK(got_payload && payload_len > 0, name);
        if (!got_payload) continue;

        /* AdminMessage { field: varint NODE } — payload ровно tag+varint */
        size_t apos = 0;
        uint64_t tag = 0, val = 0;
        bool ok = test_read_varint(payload, payload_len, &apos, &tag)
               && test_read_varint(payload, payload_len, &apos, &val)
               && apos == payload_len;
        snprintf(name, sizeof(name), "%s: AdminMessage field == %u", ops[i].name, ops[i].field);
        CHECK(ok && (tag >> 3) == ops[i].field && (tag & 7u) == 0, name);
        snprintf(name, sizeof(name), "%s: AdminMessage value == node_num", ops[i].name);
        CHECK(ok && val == NODE, name);

        /* Переполнение буфера → 0 */
        uint8_t tiny[4];
        snprintf(name, sizeof(name), "%s: переполнение → 0", ops[i].name);
        CHECK(ops[i].enc(tiny, sizeof(tiny), PID, MY, NODE) == 0, name);
    }
}

/* ------------------------------------------------------------------ */
/* Traceroute: запрос (кодирование) + RouteDiscovery-декодирование    */
/* ------------------------------------------------------------------ */
static void test_traceroute_decode(void) {
    /* RouteDiscovery{route=[111,222,333]} — repeated fixed32 (tag 0x0D) */
    uint8_t rd[32];
    MeshcWriter rw;
    meshc_writer_init(&rw, rd, sizeof(rd));
    uint32_t nodes[] = {111, 222, 333};
    for (int i = 0; i < 3; i++) {
        meshc_writer_put_tag(&rw, 1, MESHC_WIRE_FIXED32);
        meshc_writer_put_fixed32(&rw, nodes[i]);
    }

    uint8_t data[64];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 70); /* portnum TRACEROUTE_APP */
    meshc_writer_put_message(&dw, 2, rd, rw.len);

    uint8_t pkt[96];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 777); /* from */
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 31); /* id */
    meshc_writer_put_message(&pw, 4, data, dw.len);

    uint8_t fr[160];
    MeshcWriter fw;
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 2, pkt, pw.len);

    MeshcFromRadioEvent evt;
    bool ok = meshc_dec_from_radio(fr, fw.len, &evt);
    CHECK(ok, "traceroute: декодирован");
    CHECK(evt.has_route_discovery, "traceroute: has_route_discovery");
    EXPECT_U64(evt.route_count, 3, "traceroute: route_count");
    EXPECT_U64(evt.route[0], 111, "traceroute: route[0]");
    EXPECT_U64(evt.route[1], 222, "traceroute: route[1]");
    EXPECT_U64(evt.route[2], 333, "traceroute: route[2]");

    char json[512];
    size_t n = meshc_event_to_json(&evt, json, sizeof(json));
    CHECK(n > 0, "traceroute: JSON сериализован");
    CHECK(strstr(json, "\"route_discovery\":[111,222,333]") != NULL,
          "traceroute: JSON route");

    /* Запрос кодируется (структура ToRadio{packet} проверяется
       SwiftProtobuf-тестом MeshCTests: ToRadio.packet — поле 1, а
       meshc_dec_from_radio разбирает layout FromRadio) */
    uint8_t buf[64];
    size_t q = meshc_enc_traceroute_request(buf, sizeof(buf), 42, 777, 1, 0);
    CHECK(q > 0, "traceroute: запрос закодирован");

    /* Пустой RouteDiscovery (LEN 0) — валидный ответ: route_count=0,
       has_route_discovery=true («прямое соединение», семантика
       meshtastic-python) */
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, 70);
    meshc_writer_put_message(&dw, 2, rd, 0);
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 777);
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 31);
    meshc_writer_put_message(&pw, 4, data, dw.len);
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 2, pkt, pw.len);
    MeshcFromRadioEvent evt3;
    bool ok3 = meshc_dec_from_radio(fr, fw.len, &evt3);
    CHECK(ok3, "traceroute empty: декодирован");
    CHECK(evt3.has_route_discovery, "traceroute empty: has_route_discovery");
    EXPECT_U64(evt3.route_count, 0, "traceroute empty: route_count");
}

/* ------------------------------------------------------------------ */
/* Геопозиция (POSITION_APP): кодирование сообщения + структурный разбор */
/* ------------------------------------------------------------------ */

typedef struct {
    bool to_ok, channel_ok, id_ok, hop_ok, want_ack, decoded_ok;
    uint32_t to, channel, id, hop;
    bool portnum_ok, payload_ok;
    uint32_t portnum;
    bool lat_ok, lon_ok, alt_ok, time_ok;
    int32_t lat, lon, alt;
    uint32_t time;
} PositionParse;

/* Структурный разбор ToRadio{packet} → MeshPacket → Data → Position
   (номера полей — mesh.proto: MeshPacket{to=2,channel=3,decoded=4,id=6,
   hop_limit=9,want_ack=10}, Data{portnum=1,payload=2},
   Position{latitude_i=1,longitude_i=2,altitude=3,time=4}) */
static PositionParse parse_position_to_radio(const uint8_t *buf, size_t n) {
    PositionParse p;
    memset(&p, 0, sizeof(p));

    MeshcReader r;
    meshc_reader_init(&r, buf, n);
    uint32_t field, wire;
    if (!meshc_reader_read_tag(&r, &field, &wire) || r.error ||
        field != 1 || wire != MESHC_WIRE_LEN) {
        return p;
    }
    size_t plen;
    const uint8_t *pkt = meshc_reader_read_bytes(&r, &plen);
    if (!pkt) return p;

    MeshcReader pr;
    meshc_reader_init(&pr, pkt, plen);
    const uint8_t *data = NULL;
    size_t data_len = 0;
    while (meshc_reader_has_more(&pr)) {
        uint32_t f, w;
        if (!meshc_reader_read_tag(&pr, &f, &w)) break;
        switch (f) {
        case 2:
            if (w == MESHC_WIRE_FIXED32) { p.to = meshc_reader_read_fixed32(&pr); p.to_ok = true; }
            else return p;
            break;
        case 3:
            p.channel = (uint32_t)meshc_reader_read_varint(&pr); p.channel_ok = true;
            break;
        case 4: {
            size_t dl;
            const uint8_t *d = meshc_reader_read_bytes(&pr, &dl);
            data = d; data_len = dl; p.decoded_ok = (d != NULL);
            if (!d) return p;
            break;
        }
        case 6:
            if (w == MESHC_WIRE_FIXED32) { p.id = meshc_reader_read_fixed32(&pr); p.id_ok = true; }
            else return p;
            break;
        case 9:
            p.hop = (uint32_t)meshc_reader_read_varint(&pr); p.hop_ok = true;
            break;
        case 10:
            meshc_reader_read_varint(&pr); p.want_ack = true;
            break;
        default:
            if (!meshc_reader_skip_field(&pr, w)) return p;
            break;
        }
        if (pr.error) return p;
    }
    if (!data) return p;

    MeshcReader dr;
    meshc_reader_init(&dr, data, data_len);
    const uint8_t *pos = NULL;
    size_t pos_len = 0;
    while (meshc_reader_has_more(&dr)) {
        uint32_t f, w;
        if (!meshc_reader_read_tag(&dr, &f, &w)) break;
        if (f == 1 && w == MESHC_WIRE_VARINT) {
            p.portnum = (uint32_t)meshc_reader_read_varint(&dr);
            p.portnum_ok = true;
        } else if (f == 2 && w == MESHC_WIRE_LEN) {
            pos = meshc_reader_read_bytes(&dr, &pos_len);
            p.payload_ok = (pos != NULL);
            if (!pos) return p;
        } else {
            if (!meshc_reader_skip_field(&dr, w)) return p;
        }
        if (dr.error) return p;
    }
    if (!pos) return p;

    MeshcReader posr;
    meshc_reader_init(&posr, pos, pos_len);
    while (meshc_reader_has_more(&posr)) {
        uint32_t f, w;
        if (!meshc_reader_read_tag(&posr, &f, &w)) break;
        switch (f) {
        case 1:
            if (w == MESHC_WIRE_FIXED32) { p.lat = (int32_t)meshc_reader_read_fixed32(&posr); p.lat_ok = true; }
            else return p;
            break;
        case 2:
            if (w == MESHC_WIRE_FIXED32) { p.lon = (int32_t)meshc_reader_read_fixed32(&posr); p.lon_ok = true; }
            else return p;
            break;
        case 3:
            p.alt = (int32_t)(int64_t)meshc_reader_read_varint(&posr); p.alt_ok = true;
            break;
        case 4:
            if (w == MESHC_WIRE_FIXED32) { p.time = meshc_reader_read_fixed32(&posr); p.time_ok = true; }
            else return p;
            break;
        default:
            if (!meshc_reader_skip_field(&posr, w)) return p;
            break;
        }
        if (posr.error) return p;
    }
    return p;
}

static void test_position_message(void) {
    /* Личное сообщение: координаты, высота, время, want_ack, hop_limit */
    uint8_t buf[256];
    MeshcPositionMessage msg;
    memset(&msg, 0, sizeof(msg));
    msg.packet_id = 42;
    msg.to = 777;
    msg.channel = 1;
    msg.latitude_i = 532443100;
    msg.longitude_i = 501858300;
    msg.has_altitude = true;
    msg.altitude = 120;
    msg.time = 1735000000;
    msg.want_ack = true;
    msg.hop_limit = 3;
    size_t n = meshc_enc_position_message(buf, sizeof(buf), &msg);
    CHECK(n > 0, "position: закодировано");

    PositionParse p = parse_position_to_radio(buf, n);
    CHECK(p.to_ok && p.to == 777, "position: to");
    CHECK(p.channel_ok && p.channel == 1, "position: channel");
    CHECK(p.id_ok && p.id == 42, "position: id");
    CHECK(p.hop_ok && p.hop == 3, "position: hop_limit");
    CHECK(p.want_ack, "position: want_ack");
    CHECK(p.decoded_ok, "position: decoded");
    CHECK(p.portnum_ok && p.portnum == MESHC_PORT_POSITION_APP, "position: portnum == 3");
    CHECK(p.payload_ok, "position: payload");
    CHECK(p.lat_ok && p.lat == 532443100, "position: latitude_i");
    CHECK(p.lon_ok && p.lon == 501858300, "position: longitude_i");
    CHECK(p.alt_ok && p.alt == 120, "position: altitude");
    CHECK(p.time_ok && p.time == 1735000000, "position: time");

    /* Broadcast без высоты и времени: отрицательные координаты (sfixed32 —
       двоичный дополнительный код), altitude/time опускаются (proto3) */
    memset(&msg, 0, sizeof(msg));
    msg.packet_id = 43;
    msg.to = MESHC_BROADCAST_ADDR;
    msg.channel = 2;
    msg.latitude_i = -532443100;
    msg.longitude_i = -501858300;
    msg.has_altitude = false;
    msg.time = 0;
    msg.want_ack = false;
    msg.hop_limit = 3;
    size_t n2 = meshc_enc_position_message(buf, sizeof(buf), &msg);
    CHECK(n2 > 0, "position negative: закодировано");

    PositionParse p2 = parse_position_to_radio(buf, n2);
    CHECK(p2.to_ok && p2.to == MESHC_BROADCAST_ADDR, "position negative: to broadcast");
    CHECK(p2.channel_ok && p2.channel == 2, "position negative: channel");
    CHECK(p2.portnum_ok && p2.portnum == MESHC_PORT_POSITION_APP, "position negative: portnum");
    CHECK(p2.lat_ok && p2.lat == -532443100, "position negative: latitude_i");
    CHECK(p2.lon_ok && p2.lon == -501858300, "position negative: longitude_i");
    CHECK(!p2.alt_ok, "position negative: altitude опущено");
    CHECK(!p2.time_ok, "position negative: time опущено");
    CHECK(!p2.want_ack, "position negative: want_ack опущено");
}

/*
 * Аксессоры при cap=0: не должны ничего писать в буфер.
 * Регрессия: copy_field при cap=0 переполнял cap-1 до SIZE_MAX и memcpy-ил
 * всю строку в буфер нулевой ёмкости; meshc_evt_device_id_hex и
 * meshc_event_to_json писали out[0]='\0' без проверки cap.
 */
static void test_cap_zero_accessors(void) {
    MeshcFromRadioEvent evt;
    memset(&evt, 0, sizeof(evt));
    strcpy(evt.long_name, "test");
    evt.device_id_len = 4;
    evt.device_id[0] = 0xAB;

    char guard_buf[1] = {'X'};
    CHECK(meshc_evt_long_name(&evt, guard_buf, 0) == 0, "cap=0: long_name -> 0");
    CHECK(guard_buf[0] == 'X', "cap=0: long_name не пишет в буфер");
    CHECK(meshc_evt_device_id_hex(&evt, guard_buf, 0) == 0, "cap=0: device_id_hex -> 0");
    CHECK(guard_buf[0] == 'X', "cap=0: device_id_hex не пишет в буфер");
    CHECK(meshc_event_to_json(&evt, guard_buf, 0) == 0, "cap=0: event_to_json -> 0");
    CHECK(guard_buf[0] == 'X', "cap=0: event_to_json не пишет в буфер");
    strcpy(evt.canned_messages, "test");
    CHECK(meshc_evt_canned_messages(&evt, guard_buf, 0) == 0, "cap=0: canned_messages -> 0");
    CHECK(guard_buf[0] == 'X', "cap=0: canned_messages не пишет в буфер");

    /* cap=1: только NUL, без переполнения */
    guard_buf[0] = 'X';
    CHECK(meshc_evt_long_name(&evt, guard_buf, 1) == 0, "cap=1: long_name -> 0 (только NUL)");
    CHECK(guard_buf[0] == '\0', "cap=1: long_name пишет NUL");
    CHECK(meshc_evt_canned_messages(&evt, guard_buf, 1) == 0, "cap=1: canned_messages -> 0 (только NUL)");
    CHECK(guard_buf[0] == '\0', "cap=1: canned_messages пишет NUL");
}

/* ------------------------------------------------------------------ */
/* Быстрые сообщения (CannedMessageModule): энкодеры get/set +          */
/* декод ADMIN_APP-ответа (AdminMessage{11: string})                   */
/* ------------------------------------------------------------------ */

/* FromRadio{packet{decoded{portnum=ADMIN_APP, payload=AdminMessage{11:
   messages}}}} — ответ на get-запрос */
static size_t build_canned_response(uint8_t *buf, size_t cap, const char *messages) {
    uint8_t admin[768];
    MeshcWriter aw;
    meshc_writer_init(&aw, admin, sizeof(admin));
    meshc_writer_put_message(&aw, 11, (const uint8_t *)messages, strlen(messages));

    uint8_t data[832];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, MESHC_PORT_ADMIN);
    meshc_writer_put_message(&dw, 2, admin, aw.len);

    uint8_t pkt[896];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 7); /* from */
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 42); /* id */
    meshc_writer_put_message(&pw, 4, data, dw.len);

    MeshcWriter fw;
    meshc_writer_init(&fw, buf, cap);
    meshc_writer_put_message(&fw, 2, pkt, pw.len);
    return fw.overflow ? 0 : fw.len;
}

static void test_canned_messages(void) {
    const uint32_t MY = 0xA1B2C3D4u, PID = 0xDEADBEEFu;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    char name[128];

    /* ---- 1. Запрос get_canned: структура ToRadio → MeshPacket → Data →
       AdminMessage{10: bool true} ---- */
    size_t n = meshc_enc_admin_get_canned_messages(buf, sizeof(buf), PID, MY);
    CHECK(n > 0, "canned get: закодирован");
    if (n > 0) {
        size_t pos = 0;
        TestField f;
        CHECK(test_next_field(buf, n, &pos, &f) && f.found && f.field == 1 && f.wire == 2,
              "canned get: ToRadio.packet");
        const uint8_t *pkt = f.bytes;
        size_t pkt_len = f.len;
        TestField p_to, p_dec, p_id;
        bool got_to = false, got_dec = false, got_id = false;
        /* Позиция обхода пакета — отдельная: pos уже за пределами поля */
        size_t ppos = 0;
        while (test_next_field(pkt, pkt_len, &ppos, &f)) {
            if (f.field == 2 && f.wire == 5) { p_to = f; got_to = true; }
            else if (f.field == 4 && f.wire == 2) { p_dec = f; got_dec = true; }
            else if (f.field == 6 && f.wire == 5) { p_id = f; got_id = true; }
        }
        snprintf(name, sizeof(name), "canned get: MeshPacket.to == my_node_num");
        CHECK(got_to && p_to.fixed32 == MY, name);
        snprintf(name, sizeof(name), "canned get: MeshPacket.id == packet_id");
        CHECK(got_id && p_id.fixed32 == PID, name);
        CHECK(got_dec, "canned get: MeshPacket.decoded есть");
        if (got_dec) {
            uint32_t portnum = 0;
            bool got_port = false, got_want_resp = false, got_payload = false;
            const uint8_t *payload = NULL;
            size_t payload_len = 0;
            size_t dpos = 0;
            while (test_next_field(p_dec.bytes, p_dec.len, &dpos, &f)) {
                if (f.field == 1 && f.wire == 0) { portnum = (uint32_t)f.varint; got_port = true; }
                else if (f.field == 3 && f.wire == 0) { got_want_resp = f.varint == 1; }
                else if (f.field == 2 && f.wire == 2) {
                    payload = f.bytes; payload_len = f.len; got_payload = true;
                }
            }
            snprintf(name, sizeof(name), "canned get: Data.portnum == ADMIN_APP");
            CHECK(got_port && portnum == MESHC_PORT_ADMIN, name);
            CHECK(got_want_resp, "canned get: Data.want_response=true (ACK/NAK по request_id)");
            CHECK(got_payload && payload_len > 0, "canned get: Data.payload есть");
            if (got_payload) {
                /* AdminMessage payload ровно tag(10,VARINT)+1: golden-байты
                   (tag 80 = 0x50 — один байт, < 128; значение 1) */
                static const uint8_t golden[] = {0x50, 0x01};
                snprintf(name, sizeof(name), "canned get: AdminMessage{10: true} golden");
                CHECK(payload_len == sizeof(golden)
                      && memcmp(payload, golden, sizeof(golden)) == 0, name);
            }
        }
        /* Переполнение буфера → 0 */
        uint8_t tiny[4];
        CHECK(meshc_enc_admin_get_canned_messages(tiny, sizeof(tiny), PID, MY) == 0,
              "canned get: переполнение → 0");
    }

    /* ---- 2. Установка set_canned: AdminMessage{36: string} ---- */
    const char *msgs = "A|B";
    n = meshc_enc_admin_set_canned_messages(buf, sizeof(buf), PID, MY,
                                            (const uint8_t *)msgs, strlen(msgs));
    CHECK(n > 0, "canned set: закодирован");
    if (n > 0) {
        size_t pos = 0;
        TestField f;
        CHECK(test_next_field(buf, n, &pos, &f) && f.found && f.field == 1 && f.wire == 2,
              "canned set: ToRadio.packet");
        const uint8_t *pkt = f.bytes;
        size_t pkt_len = f.len;
        TestField p_dec;
        bool got_dec = false;
        size_t ppos = 0;
        while (test_next_field(pkt, pkt_len, &ppos, &f)) {
            if (f.field == 4 && f.wire == 2) { p_dec = f; got_dec = true; }
        }
        CHECK(got_dec, "canned set: MeshPacket.decoded есть");
        if (got_dec) {
            uint32_t portnum = 0;
            bool got_port = false, got_payload = false;
            const uint8_t *payload = NULL;
            size_t payload_len = 0;
            size_t dpos = 0;
            while (test_next_field(p_dec.bytes, p_dec.len, &dpos, &f)) {
                if (f.field == 1 && f.wire == 0) { portnum = (uint32_t)f.varint; got_port = true; }
                else if (f.field == 2 && f.wire == 2) {
                    payload = f.bytes; payload_len = f.len; got_payload = true;
                }
            }
            snprintf(name, sizeof(name), "canned set: Data.portnum == ADMIN_APP");
            CHECK(got_port && portnum == MESHC_PORT_ADMIN, name);
            CHECK(got_payload && payload_len > 0, "canned set: Data.payload есть");
            if (got_payload) {
                /* AdminMessage payload = tag(36,LEN)+len+"A|B" */
                static const uint8_t golden[] = {0xA2, 0x02, 0x03, 'A', '|', 'B'};
                snprintf(name, sizeof(name), "canned set: AdminMessage{36: \"A|B\"} golden");
                CHECK(payload_len == sizeof(golden)
                      && memcmp(payload, golden, sizeof(golden)) == 0, name);
            }
        }
    }

    /* ---- 3. Пустая строка: tag(36,LEN)+len=0 — явная команда «очистить» ---- */
    n = meshc_enc_admin_set_canned_messages(buf, sizeof(buf), PID, MY, NULL, 0);
    CHECK(n > 0, "canned set (пусто): закодирован");
    if (n > 0) {
        size_t pos = 0;
        TestField f;
        CHECK(test_next_field(buf, n, &pos, &f) && f.found && f.field == 1 && f.wire == 2,
              "canned set (пусто): ToRadio.packet");
        const uint8_t *pkt = f.bytes;
        size_t pkt_len = f.len;
        TestField p_dec;
        bool got_dec = false;
        size_t ppos = 0;
        while (test_next_field(pkt, pkt_len, &ppos, &f)) {
            if (f.field == 4 && f.wire == 2) { p_dec = f; got_dec = true; }
        }
        CHECK(got_dec, "canned set (пусто): decoded есть");
        if (got_dec) {
            bool got_payload = false;
            const uint8_t *payload = NULL;
            size_t payload_len = 0;
            size_t dpos = 0;
            while (test_next_field(p_dec.bytes, p_dec.len, &dpos, &f)) {
                if (f.field == 2 && f.wire == 2) {
                    payload = f.bytes; payload_len = f.len; got_payload = true;
                }
            }
            /* Proto3-default omission запрещён: поле 36 есть, длина 0 */
            static const uint8_t golden[] = {0xA2, 0x02, 0x00};
            snprintf(name, sizeof(name), "canned set (пусто): AdminMessage{36: \"\"} golden");
            CHECK(got_payload && payload_len == sizeof(golden)
                  && memcmp(payload, golden, sizeof(golden)) == 0, name);
        }
    }

    /* ---- 4. Декод ответа: строка через '|' ---- */
    uint8_t fr[1024];
    MeshcFromRadioEvent evt;
    size_t frn = build_canned_response(fr, sizeof(fr), "Помогите|Ок|Извините");
    CHECK(frn > 0, "canned decode: пакет собран");
    bool ok = meshc_dec_from_radio(fr, frn, &evt);
    CHECK(ok, "canned decode: FromRadio декодирован");
    CHECK(evt.type == MESHC_EVT_MESH_PACKET, "canned decode: type mesh_packet");
    CHECK(evt.is_admin_response, "canned decode: admin-ответ распознан");
    CHECK(evt.has_canned_messages, "canned decode: поле 11 передано");
    {
        char out[MESHC_MAX_CANNED_LEN];
        size_t len = meshc_evt_canned_messages(&evt, out, sizeof(out));
        snprintf(name, sizeof(name), "canned decode: строка через '|' (длина %zu)", len);
        CHECK(len == strlen("Помогите|Ок|Извините")
              && strcmp(out, "Помогите|Ок|Извините") == 0, name);
    }

    /* ---- 5. Пустая строка ответа (список рации пуст) ---- */
    frn = build_canned_response(fr, sizeof(fr), "");
    ok = meshc_dec_from_radio(fr, frn, &evt);
    CHECK(ok && evt.has_canned_messages, "canned decode: пустая строка — поле передано");
    {
        char out[MESHC_MAX_CANNED_LEN];
        size_t len = meshc_evt_canned_messages(&evt, out, sizeof(out));
        CHECK(len == 0 && out[0] == '\0', "canned decode: пустая строка → пустой accessor");
    }

    /* ---- 6. Строка без разделителя ---- */
    frn = build_canned_response(fr, sizeof(fr), "Одно сообщение");
    ok = meshc_dec_from_radio(fr, frn, &evt);
    CHECK(ok && evt.has_canned_messages, "canned decode: без разделителя — поле передано");
    {
        char out[MESHC_MAX_CANNED_LEN];
        size_t len = meshc_evt_canned_messages(&evt, out, sizeof(out));
        CHECK(len == strlen("Одно сообщение")
              && strcmp(out, "Одно сообщение") == 0, "canned decode: строка без '|'");
    }

    /* ---- 7. Незнакомые поля AdminMessage молча пропускаются ---- */
    {
        /* AdminMessage{ 7: LEN(garbage), 11: "x|y", 99: LEN(2) } */
        uint8_t admin[64];
        MeshcWriter aw;
        meshc_writer_init(&aw, admin, sizeof(admin));
        meshc_writer_put_tag(&aw, 7, MESHC_WIRE_LEN);
        meshc_writer_put_varint(&aw, 3);
        meshc_writer_put_u8(&aw, 0x01);
        meshc_writer_put_u8(&aw, 0x02);
        meshc_writer_put_u8(&aw, 0x03);
        meshc_writer_put_message(&aw, 11, (const uint8_t *)"x|y", 3);
        meshc_writer_put_tag(&aw, 99, MESHC_WIRE_LEN);
        meshc_writer_put_varint(&aw, 2);
        meshc_writer_put_u8(&aw, 0xAA);
        meshc_writer_put_u8(&aw, 0xBB);

        uint8_t data[128];
        MeshcWriter dw;
        meshc_writer_init(&dw, data, sizeof(data));
        meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&dw, MESHC_PORT_ADMIN);
        meshc_writer_put_message(&dw, 2, admin, aw.len);

        uint8_t pkt[192];
        MeshcWriter pw;
        meshc_writer_init(&pw, pkt, sizeof(pkt));
        meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
        meshc_writer_put_fixed32(&pw, 7);
        meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
        meshc_writer_put_fixed32(&pw, 43);
        meshc_writer_put_message(&pw, 4, data, dw.len);

        MeshcWriter fw;
        meshc_writer_init(&fw, fr, sizeof(fr));
        meshc_writer_put_message(&fw, 2, pkt, pw.len);
        ok = meshc_dec_from_radio(fr, fw.len, &evt);
        CHECK(ok, "canned decode: незнакомые поля не ломают разбор");
        CHECK(evt.has_canned_messages, "canned decode: поле 11 найдено среди мусора");
        char out[MESHC_MAX_CANNED_LEN];
        size_t len = meshc_evt_canned_messages(&evt, out, sizeof(out));
        CHECK(len == 3 && strcmp(out, "x|y") == 0, "canned decode: строка при наличии мусора");
    }

    /* ---- 8. Обрезка сверх ёмкости события ---- */
    {
        char long_str[MESHC_MAX_CANNED_LEN + 200];
        memset(long_str, 'z', sizeof(long_str) - 1);
        long_str[sizeof(long_str) - 1] = '\0';
        frn = build_canned_response(fr, sizeof(fr), long_str);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok && evt.has_canned_messages, "canned decode: длинная строка декодирована");
        char out[MESHC_MAX_CANNED_LEN];
        size_t len = meshc_evt_canned_messages(&evt, out, sizeof(out));
        CHECK(len == MESHC_MAX_CANNED_LEN - 1, "canned decode: обрезка до MESHC_MAX_CANNED_LEN-1");
    }

    /* ---- 9. JSON события содержит canned_messages ---- */
    {
        frn = build_canned_response(fr, sizeof(fr), "A|B");
        meshc_dec_from_radio(fr, frn, &evt);
        char json[2048];
        size_t jn = meshc_event_to_json(&evt, json, sizeof(json));
        CHECK(jn > 0, "canned json: сериализовано");
        CHECK(jn > 0 && strstr(json, "\"canned_messages\":\"A|B\"") != NULL,
              "canned json: ключ canned_messages");
    }
}

/* ------------------------------------------------------------------ */
/* Конфигурации модулей (ModuleConfig / PositionConfig)                */
/* ------------------------------------------------------------------ */

/* Из закодированного ToRadio извлечь payload AdminMessage
   (ToRadio.packet → MeshPacket.decoded → Data.payload). NULL — нет.
   ВАЖНО: границы уровней сохраняются в локальные переменные — f.bytes/f.len
   перезаписываются каждым test_next_field (для fixed32-полей — NULL). */
static const uint8_t *extract_admin_payload(const uint8_t *toradio, size_t len,
                                            size_t *out_len) {
    TestField f;
    size_t pos = 0;
    if (!test_next_field(toradio, len, &pos, &f) || !f.found ||
        f.field != 1 || f.wire != 2) return NULL;
    const uint8_t *pkt = f.bytes;
    size_t pkt_len = f.len;
    size_t ppos = 0;
    while (test_next_field(pkt, pkt_len, &ppos, &f)) {
        if (f.field == 4 && f.wire == 2) { /* MeshPacket.decoded */
            const uint8_t *dec = f.bytes;
            size_t dec_len = f.len;
            size_t dpos = 0;
            while (test_next_field(dec, dec_len, &dpos, &f)) {
                if (f.field == 2 && f.wire == 2) { /* Data.payload */
                    *out_len = f.len;
                    return f.bytes;
                }
            }
        }
    }
    return NULL;
}

/* AdminMessage payload → FromRadio{packet{from=7, id=42, decoded{ADMIN_APP}}} */
static size_t build_admin_response(uint8_t *buf, size_t cap,
                                   const uint8_t *admin, size_t admin_len) {
    uint8_t data[832];
    MeshcWriter dw;
    meshc_writer_init(&dw, data, sizeof(data));
    meshc_writer_put_tag(&dw, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&dw, MESHC_PORT_ADMIN);
    meshc_writer_put_message(&dw, 2, admin, admin_len);

    uint8_t pkt[896];
    MeshcWriter pw;
    meshc_writer_init(&pw, pkt, sizeof(pkt));
    meshc_writer_put_tag(&pw, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 7); /* from */
    meshc_writer_put_tag(&pw, 6, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&pw, 42); /* id */
    meshc_writer_put_message(&pw, 4, data, dw.len);

    MeshcWriter fw;
    meshc_writer_init(&fw, buf, cap);
    meshc_writer_put_message(&fw, 2, pkt, pw.len);
    return fw.overflow ? 0 : fw.len;
}

static void test_module_config(void) {
    const uint32_t MY = 0xA1B2C3D4u, PID = 0xDEADBEEFu;
    uint8_t buf[MESHC_MAX_MSG_LEN];
    char name[128];
    uint8_t fr[1024];
    MeshcFromRadioEvent evt;
    bool ok;
    size_t n = 0, alen = 0;
    const uint8_t *admin;

    /* ---- 1. Запрос get_module_config: AdminMessage{7: type} ---- */
    n = meshc_enc_admin_get_module_config(buf, sizeof(buf), PID, MY,
                                          MESHC_MC_TELEMETRY_CONFIG);
    CHECK(n > 0, "mc get: закодирован");
    if (n > 0) {
        admin = extract_admin_payload(buf, n, &alen);
        /* tag(7,VARINT) = 7<<3 = 0x38; значение = ModuleConfigType TELEMETRY=5 */
        static const uint8_t golden_tel[] = {0x38, 0x05};
        snprintf(name, sizeof(name), "mc get telemetry: AdminMessage{7: 5} golden");
        CHECK(admin != NULL && alen == sizeof(golden_tel)
              && memcmp(admin, golden_tel, alen) == 0, name);
    }
    /* neighbor info: тип 9 */
    n = meshc_enc_admin_get_module_config(buf, sizeof(buf), PID, MY,
                                          MESHC_MC_NEIGHBORINFO_CONFIG);
    admin = extract_admin_payload(buf, n, &alen);
    {
        static const uint8_t golden_ni[] = {0x38, 0x09};
        CHECK(admin != NULL && alen == sizeof(golden_ni)
              && memcmp(admin, golden_ni, alen) == 0,
              "mc get neighbor_info: AdminMessage{7: 9} golden");
    }
    /* Запрос position config: AdminMessage{5: ConfigType POSITION=1} */
    n = meshc_enc_admin_get_position_config(buf, sizeof(buf), PID, MY);
    CHECK(n > 0, "mc get position: закодирован");
    admin = extract_admin_payload(buf, n, &alen);
    {
        static const uint8_t golden_pos[] = {0x28, 0x01};
        CHECK(admin != NULL && alen == sizeof(golden_pos)
              && memcmp(admin, golden_pos, alen) == 0,
              "mc get position: AdminMessage{5: 1} golden");
    }
    /* Обёртка: want_response=true (ответ без него прошивка не шлёт) */
    n = meshc_enc_admin_get_module_config(buf, sizeof(buf), PID, MY,
                                          MESHC_MC_TELEMETRY_CONFIG);
    {
        TestField f;
        size_t pos = 0;
        bool got_wr = false, got_to = false, got_id = false;
        CHECK(test_next_field(buf, n, &pos, &f) && f.field == 1 && f.wire == 2,
              "mc get: ToRadio.packet");
        const uint8_t *pkt = f.bytes;
        size_t pkt_len = f.len;
        size_t ppos = 0;
        while (test_next_field(pkt, pkt_len, &ppos, &f)) {
            if (f.field == 2 && f.wire == 5) got_to = f.fixed32 == MY;
            else if (f.field == 6 && f.wire == 5) got_id = f.fixed32 == PID;
            else if (f.field == 4 && f.wire == 2) {
                const uint8_t *dec = f.bytes;
                size_t dec_len = f.len;
                size_t dpos = 0;
                while (test_next_field(dec, dec_len, &dpos, &f)) {
                    if (f.field == 3 && f.wire == 0) got_wr = f.varint == 1;
                }
            }
        }
        CHECK(got_to, "mc get: MeshPacket.to == my_node_num");
        CHECK(got_id, "mc get: MeshPacket.id == packet_id");
        CHECK(got_wr, "mc get: Data.want_response=true");
    }
    /* Переполнение → 0 */
    {
        uint8_t tiny[4];
        CHECK(meshc_enc_admin_get_module_config(tiny, sizeof(tiny), PID, MY, 5) == 0,
              "mc get: переполнение → 0");
        CHECK(meshc_enc_admin_get_position_config(tiny, sizeof(tiny), PID, MY) == 0,
              "mc get position: переполнение → 0");
    }

    /* ---- 2. Установка: полные секции, proto3 default omission ---- */
    /* TelemetryConfig{device_update_interval=3600, environment_measurement_enabled=true}:
       тело = tag(1)+varint(3600=[0x90,0x1C]) + tag(3)+1 = 5 байт;
       ModuleConfig{telemetry=6}: tag 0x32 + len 5;
       AdminMessage{set_module_config=35}: tag = 35<<3|2 = 282 → [0x9A, 0x02] */
    {
        MeshcAdminTelemetry t;
        memset(&t, 0, sizeof(t));
        t.packet_id = PID; t.my_node_num = MY;
        t.device_update_interval = 3600;
        t.environment_measurement_enabled = true;
        n = meshc_enc_admin_set_telemetry(buf, sizeof(buf), &t);
        CHECK(n > 0, "mc set telemetry: закодирован");
        admin = extract_admin_payload(buf, n, &alen);
        static const uint8_t golden[] = {0x9A, 0x02, 0x07,
                                         0x32, 0x05, 0x08, 0x90, 0x1C, 0x18, 0x01};
        snprintf(name, sizeof(name), "mc set telemetry: golden (%zu байт)", alen);
        CHECK(admin != NULL && alen == sizeof(golden)
              && memcmp(admin, golden, alen) == 0, name);
    }
    /* NeighborInfoConfig{enabled=true, update_interval=21600}:
       varint(21600) = [0xE0, 0xA8, 0x01]; тело 6 байт;
       ModuleConfig{neighbor_info=10}: tag 0x52 + len 6 */
    {
        MeshcAdminNeighborInfo ni;
        memset(&ni, 0, sizeof(ni));
        ni.packet_id = PID; ni.my_node_num = MY;
        ni.enabled = true;
        ni.update_interval = 21600;
        n = meshc_enc_admin_set_neighbor_info(buf, sizeof(buf), &ni);
        CHECK(n > 0, "mc set neighbor_info: закодирован");
        admin = extract_admin_payload(buf, n, &alen);
        static const uint8_t golden[] = {0x9A, 0x02, 0x08,
                                         0x52, 0x06, 0x08, 0x01, 0x10, 0xE0, 0xA8, 0x01};
        CHECK(admin != NULL && alen == sizeof(golden)
              && memcmp(admin, golden, alen) == 0,
              "mc set neighbor_info: golden");
    }
    /* StoreForwardConfig{enabled=true, records=100}:
       ModuleConfig{store_forward=4}: tag 0x22 + len 4 */
    {
        MeshcAdminStoreForward sf;
        memset(&sf, 0, sizeof(sf));
        sf.packet_id = PID; sf.my_node_num = MY;
        sf.enabled = true;
        sf.records = 100;
        n = meshc_enc_admin_set_store_forward(buf, sizeof(buf), &sf);
        CHECK(n > 0, "mc set store_forward: закодирован");
        admin = extract_admin_payload(buf, n, &alen);
        static const uint8_t golden[] = {0x9A, 0x02, 0x06,
                                         0x22, 0x04, 0x08, 0x01, 0x18, 0x64};
        CHECK(admin != NULL && alen == sizeof(golden)
              && memcmp(admin, golden, alen) == 0,
              "mc set store_forward: golden");
    }
    /* ExternalNotificationConfig{enabled=true, output_ms=1000}:
       varint(1000) = [0xE8, 0x07]; ModuleConfig{external_notification=3}:
       tag 0x1A + len 6 */
    {
        MeshcAdminExternalNotification en;
        memset(&en, 0, sizeof(en));
        en.packet_id = PID; en.my_node_num = MY;
        en.enabled = true;
        en.output_ms = 1000;
        n = meshc_enc_admin_set_external_notification(buf, sizeof(buf), &en);
        CHECK(n > 0, "mc set external_notification: закодирован");
        admin = extract_admin_payload(buf, n, &alen);
        static const uint8_t golden[] = {0x9A, 0x02, 0x07,
                                         0x1A, 0x05, 0x08, 0x01, 0x10, 0xE8, 0x07};
        CHECK(admin != NULL && alen == sizeof(golden)
              && memcmp(admin, golden, alen) == 0,
              "mc set external_notification: golden");
    }
    /* PositionConfig{position_broadcast_secs=3600, smart_enabled=true}:
       Config{position=2}: tag 0x12 + len 5;
       AdminMessage{set_config=34}: tag = 34<<3|2 = 274 → [0x92, 0x02] */
    {
        MeshcAdminPositionConfig p;
        memset(&p, 0, sizeof(p));
        p.packet_id = PID; p.my_node_num = MY;
        p.position_broadcast_secs = 3600;
        p.position_broadcast_smart_enabled = true;
        n = meshc_enc_admin_set_position_config(buf, sizeof(buf), &p);
        CHECK(n > 0, "mc set position_config: закодирован");
        admin = extract_admin_payload(buf, n, &alen);
        static const uint8_t golden[] = {0x92, 0x02, 0x07,
                                         0x12, 0x05, 0x08, 0x90, 0x1C, 0x10, 0x01};
        CHECK(admin != NULL && alen == sizeof(golden)
              && memcmp(admin, golden, alen) == 0,
              "mc set position_config: golden");
    }
    /* Пустые структуры (все нули): секция пустая (len=0) — поле oneof
       присутствует (прошивка заменяет секцию на дефолты) */
    {
        MeshcAdminNeighborInfo ni;
        memset(&ni, 0, sizeof(ni));
        ni.packet_id = PID; ni.my_node_num = MY;
        n = meshc_enc_admin_set_neighbor_info(buf, sizeof(buf), &ni);
        CHECK(n > 0, "mc set neighbor_info (пусто): закодирован");
        admin = extract_admin_payload(buf, n, &alen);
        static const uint8_t golden[] = {0x9A, 0x02, 0x02, 0x52, 0x00};
        CHECK(admin != NULL && alen == sizeof(golden)
              && memcmp(admin, golden, alen) == 0,
              "mc set neighbor_info (пусто): ModuleConfig{10: len 0}");
    }

    /* ---- 3. Декод get_module_config_response (telemetry) ---- */
    {
        /* TelemetryConfig{1: 3600, 2: 7200, 3: true}: varint(7200)=[0xA0,0x38] */
        uint8_t tel[32];
        MeshcWriter tw;
        meshc_writer_init(&tw, tel, sizeof(tel));
        meshc_writer_put_tag(&tw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 3600);
        meshc_writer_put_tag(&tw, 2, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 7200);
        meshc_writer_put_tag(&tw, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 1);

        uint8_t mc[64];
        MeshcWriter mw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 6, tel, tw.len); /* telemetry */

        uint8_t adm[96];
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len); /* get_module_config_response */

        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        CHECK(frn > 0, "mc decode: пакет собран");
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok, "mc decode: FromRadio декодирован");
        CHECK(evt.is_admin_response, "mc decode: admin-ответ распознан");
        CHECK(evt.mc_present, "mc decode: секция получена");
        CHECK(evt.mc_module == (int32_t)MESHC_MC_TELEMETRY_CONFIG,
              "mc decode: module == TELEMETRY");
        CHECK(evt.mc_tel_device_update_interval == 3600, "mc decode: device_update_interval");
        CHECK(evt.mc_tel_environment_update_interval == 7200, "mc decode: environment_update_interval");
        CHECK(evt.mc_tel_environment_measurement_enabled, "mc decode: environment_measurement_enabled");
        CHECK(!evt.mc_tel_device_telemetry_enabled, "mc decode: отсутствующий bool = false");
        CHECK(evt.mc_tel_power_update_interval == UINT32_MAX, "mc decode: сентинел power_update_interval");
        CHECK(evt.mc_tel_health_update_interval == UINT32_MAX, "mc decode: сентинел health_update_interval");
    }

    /* ---- 4. Декод neighbor_info / store_forward / external_notification ---- */
    {
        uint8_t ni_body[16], mc[32], adm[64];
        /* NeighborInfoConfig{enabled=true, update_interval=14400,
           transmit_over_lora=true} */
        MeshcWriter nw;
        meshc_writer_init(&nw, ni_body, sizeof(ni_body));
        meshc_writer_put_tag(&nw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&nw, 1);
        meshc_writer_put_tag(&nw, 2, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&nw, 14400);
        meshc_writer_put_tag(&nw, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&nw, 1);
        MeshcWriter mw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 10, ni_body, nw.len);
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok && evt.mc_present && evt.mc_module == (int32_t)MESHC_MC_NEIGHBORINFO_CONFIG,
              "mc decode: neighbor_info распознан");
        CHECK(evt.mc_ni_enabled && evt.mc_ni_update_interval == 14400
              && evt.mc_ni_transmit_over_lora, "mc decode: поля neighbor_info");
    }
    {
        uint8_t sf_body[32], mc[64], adm[96];
        MeshcWriter sw;
        meshc_writer_init(&sw, sf_body, sizeof(sf_body));
        meshc_writer_put_tag(&sw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&sw, 1);
        meshc_writer_put_tag(&sw, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&sw, 250);
        meshc_writer_put_tag(&sw, 6, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&sw, 1);
        MeshcWriter mw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 4, sf_body, sw.len);
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok && evt.mc_present && evt.mc_module == (int32_t)MESHC_MC_STOREFORWARD_CONFIG,
              "mc decode: store_forward распознан");
        CHECK(evt.mc_sf_enabled && evt.mc_sf_records == 250 && evt.mc_sf_is_server
              && !evt.mc_sf_heartbeat, "mc decode: поля store_forward");
    }
    {
        uint8_t en_body[32], mc[64], adm[96];
        MeshcWriter ew;
        meshc_writer_init(&ew, en_body, sizeof(en_body));
        meshc_writer_put_tag(&ew, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&ew, 1);
        meshc_writer_put_tag(&ew, 2, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&ew, 500);
        meshc_writer_put_tag(&ew, 14, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&ew, 60);
        MeshcWriter mw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 3, en_body, ew.len);
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok && evt.mc_present && evt.mc_module == (int32_t)MESHC_MC_EXTNOTIF_CONFIG,
              "mc decode: external_notification распознан");
        CHECK(evt.mc_en_enabled && evt.mc_en_output_ms == 500
              && evt.mc_en_nag_timeout == 60 && !evt.mc_en_use_pwm,
              "mc decode: поля external_notification");
    }

    /* ---- 5. Незнакомая секция модуля (mqtt) — пропускается ---- */
    {
        uint8_t garbage[8], mc[32], adm[64];
        MeshcWriter gw;
        meshc_writer_init(&gw, garbage, sizeof(garbage));
        meshc_writer_put_tag(&gw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&gw, 1); /* enabled (bool) */
        MeshcWriter mw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 1, garbage, gw.len); /* mqtt — не декодируем */
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok, "mc decode: незнакомая секция не ломает разбор");
        CHECK(!evt.mc_present && evt.mc_module == -1,
              "mc decode: незнакомая секция — mc_present=false");
    }

    /* ---- 6. PositionConfig: ответ get_config_response и config-дамп ---- */
    {
        /* PositionConfig{1: 3600, 2: true, 3: true} */
        uint8_t pos_body[32];
        MeshcWriter pw;
        meshc_writer_init(&pw, pos_body, sizeof(pos_body));
        meshc_writer_put_tag(&pw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&pw, 3600);
        meshc_writer_put_tag(&pw, 2, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&pw, 1);
        meshc_writer_put_tag(&pw, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&pw, 1);
        /* Config{position = 2} */
        uint8_t cfg[64];
        MeshcWriter cw;
        meshc_writer_init(&cw, cfg, sizeof(cfg));
        meshc_writer_put_message(&cw, 2, pos_body, pw.len);
        /* Путь 1: AdminMessage{get_config_response = 6: Config} */
        uint8_t adm[96];
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 6, cfg, cw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok && evt.has_pos_config, "pos decode: get_config_response распознан");
        CHECK(evt.pos_cfg_broadcast_secs == 3600 && evt.pos_cfg_smart_enabled
              && evt.pos_cfg_fixed_position && evt.position_fixed == 1,
              "pos decode: поля PositionConfig (ответ)");
        CHECK(evt.pos_cfg_gps_update_interval == UINT32_MAX,
              "pos decode: сентинел gps_update_interval");
        /* Путь 2: config-дамп FromRadio.config (field 5) → Config{position} */
        {
            uint8_t frdump[256];
            MeshcWriter fw;
            meshc_writer_init(&fw, frdump, sizeof(frdump));
            meshc_writer_put_message(&fw, 5, cfg, cw.len);
            ok = meshc_dec_from_radio(frdump, fw.len, &evt);
            CHECK(ok && evt.type == MESHC_EVT_CONFIG && evt.has_pos_config,
                  "pos decode: config-дамп распознан");
            CHECK(evt.pos_cfg_broadcast_secs == 3600 && evt.pos_cfg_fixed_position
                  && evt.position_fixed == 1, "pos decode: поля PositionConfig (дамп)");
        }
    }

    /* ---- 7. Round-trip copy-modify-send: decode → encode → decode ---- */
    {
        /* Ответ: TelemetryConfig{1: 3600, 2: 7200, 14: true} */
        uint8_t tel[32];
        MeshcWriter tw;
        meshc_writer_init(&tw, tel, sizeof(tel));
        meshc_writer_put_tag(&tw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 3600);
        meshc_writer_put_tag(&tw, 2, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 7200);
        meshc_writer_put_tag(&tw, 14, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 1);
        uint8_t mc[64];
        MeshcWriter mw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 6, tel, tw.len);
        uint8_t adm[96];
        MeshcWriter aw;
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        ok = meshc_dec_from_radio(fr, frn, &evt);
        CHECK(ok && evt.mc_present, "round-trip: исходный ответ декодирован");

        /* Правка: device_update_interval 3600 → 900 (остальное — как есть) */
        MeshcAdminTelemetry t;
        memset(&t, 0, sizeof(t));
        t.packet_id = PID; t.my_node_num = MY;
        t.device_update_interval = 900;
        t.environment_update_interval = evt.mc_tel_environment_update_interval;
        t.environment_measurement_enabled = evt.mc_tel_environment_measurement_enabled;
        t.environment_screen_enabled = evt.mc_tel_environment_screen_enabled;
        t.environment_display_fahrenheit = evt.mc_tel_environment_display_fahrenheit;
        t.air_quality_enabled = evt.mc_tel_air_quality_enabled;
        t.air_quality_interval = evt.mc_tel_air_quality_interval == UINT32_MAX
                                   ? 0 : evt.mc_tel_air_quality_interval;
        t.power_measurement_enabled = evt.mc_tel_power_measurement_enabled;
        t.power_update_interval = evt.mc_tel_power_update_interval == UINT32_MAX
                                    ? 0 : evt.mc_tel_power_update_interval;
        t.power_screen_enabled = evt.mc_tel_power_screen_enabled;
        t.health_measurement_enabled = evt.mc_tel_health_measurement_enabled;
        t.health_update_interval = evt.mc_tel_health_update_interval == UINT32_MAX
                                     ? 0 : evt.mc_tel_health_update_interval;
        t.health_screen_enabled = evt.mc_tel_health_screen_enabled;
        t.device_telemetry_enabled = evt.mc_tel_device_telemetry_enabled;
        t.air_quality_screen_enabled = evt.mc_tel_air_quality_screen_enabled;
        n = meshc_enc_admin_set_telemetry(buf, sizeof(buf), &t);
        CHECK(n > 0, "round-trip: правленая секция закодирована");
        admin = extract_admin_payload(buf, n, &alen);
        CHECK(admin != NULL, "round-trip: admin payload извлечён");
        if (admin != NULL) {
            /* Обёртка AdminMessage{35: ModuleConfig{6: TelemetryConfig}}:
               извлекаем ModuleConfig и декодируем его как ответ — тот же
               путь, что и у рации (decode → encode → decode) */
            MeshcReader rr;
            meshc_reader_init(&rr, admin, alen);
            uint32_t f35 = 0, w35 = 0;
            bool got = meshc_reader_read_tag(&rr, &f35, &w35) && f35 == 35;
            size_t mc_len = 0;
            const uint8_t *mc_bytes = got ? meshc_reader_read_bytes(&rr, &mc_len) : NULL;
            CHECK(got && mc_bytes != NULL && mc_len > 0,
                  "round-trip: AdminMessage{35: ModuleConfig} есть");
            if (mc_bytes != NULL) {
                MeshcReader mr;
                meshc_reader_init(&mr, mc_bytes, mc_len);
                uint32_t f6 = 0, w6 = 0;
                bool got6 = meshc_reader_read_tag(&mr, &f6, &w6) && f6 == 6;
                CHECK(got6, "round-trip: ModuleConfig{telemetry = 6}");
                /* Перепакём ModuleConfig в ответ-обёртку AdminMessage{8} и
                   декодируем штатным путём */
                uint8_t adm2[96];
                MeshcWriter aw2;
                meshc_writer_init(&aw2, adm2, sizeof(adm2));
                meshc_writer_put_message(&aw2, 8, mc_bytes, mc_len);
                MeshcFromRadioEvent evt2;
                size_t frn2 = build_admin_response(fr, sizeof(fr), adm2, aw2.len);
                bool ok2 = meshc_dec_from_radio(fr, frn2, &evt2);
                CHECK(ok2 && evt2.mc_present
                      && evt2.mc_tel_device_update_interval == 900
                      && evt2.mc_tel_environment_update_interval == 7200
                      && evt2.mc_tel_device_telemetry_enabled,
                      "round-trip: значение изменено, остальное сохранено");
            }
        }
    }

    /* ---- 8. JSON события содержит mc_* / pos_cfg_* ключи ---- */
    {
        uint8_t tel[32];
        MeshcWriter tw;
        meshc_writer_init(&tw, tel, sizeof(tel));
        meshc_writer_put_tag(&tw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&tw, 3600);
        uint8_t mc[64], adm[96];
        MeshcWriter mw, aw;
        meshc_writer_init(&mw, mc, sizeof(mc));
        meshc_writer_put_message(&mw, 6, tel, tw.len);
        meshc_writer_init(&aw, adm, sizeof(adm));
        meshc_writer_put_message(&aw, 8, mc, mw.len);
        size_t frn = build_admin_response(fr, sizeof(fr), adm, aw.len);
        meshc_dec_from_radio(fr, frn, &evt);
        char json[2048];
        size_t jn = meshc_event_to_json(&evt, json, sizeof(json));
        CHECK(jn > 0, "mc json: сериализовано");
        CHECK(jn > 0 && strstr(json, "\"mc_module\":5") != NULL, "mc json: mc_module");
        CHECK(jn > 0 && strstr(json, "\"mc_tel_device_update_interval\":3600") != NULL,
              "mc json: mc_tel_device_update_interval");
    }
    {
        /* PositionConfig dump → pos_cfg_* ключи */
        uint8_t pos_body[16], cfg[32], frdump[64];
        MeshcWriter pw, cw, fw;
        meshc_writer_init(&pw, pos_body, sizeof(pos_body));
        meshc_writer_put_tag(&pw, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&pw, 7200);
        meshc_writer_init(&cw, cfg, sizeof(cfg));
        meshc_writer_put_message(&cw, 2, pos_body, pw.len);
        meshc_writer_init(&fw, frdump, sizeof(frdump));
        meshc_writer_put_message(&fw, 5, cfg, cw.len);
        meshc_dec_from_radio(frdump, fw.len, &evt);
        char json[2048];
        size_t jn = meshc_event_to_json(&evt, json, sizeof(json));
        CHECK(jn > 0 && strstr(json, "\"pos_cfg_present\":true") != NULL
              && strstr(json, "\"pos_cfg_broadcast_secs\":7200") != NULL,
              "pos json: pos_cfg_* ключи");
    }
}

/* ------------------------------------------------------------------ */
/* LoRa ignore_incoming: packed-декод (находка P-S2)                   */
/* ------------------------------------------------------------------ */
/* Прошивка (nanopb) упаковывает repeated-скаляры по дефолту — field 103
   приходит одним LEN-блоком с varint'ами внутри; MeshC раньше декодировал
   только unpacked и терял packed-список (→ copy-modify-send стирал
   ignore_incoming на рации). Хелпер: тело LoRaConfig → FromRadio{config:
   Config{lora: ...}} → декод. */
static bool decode_lora_body(const uint8_t *loraBody, size_t len,
                             MeshcFromRadioEvent *evt) {
    uint8_t cfg[96];
    MeshcWriter cw;
    meshc_writer_init(&cw, cfg, sizeof(cfg));
    meshc_writer_put_message(&cw, 6, loraBody, len); /* Config.lora = 6 */
    uint8_t fr[192];
    MeshcWriter fw;
    meshc_writer_init(&fw, fr, sizeof(fr));
    meshc_writer_put_message(&fw, 5, cfg, cw.len); /* FromRadio.config = 5 */
    return meshc_dec_from_radio(fr, fw.len, evt);
}

static void test_lora_ignore_incoming_packed(void) {
    MeshcFromRadioEvent evt;
    uint8_t packed[24], lora[48];
    MeshcWriter pw, lw;

    /* 1. packed [111, 222, 333] — один LEN-блок с varint'ами */
    meshc_writer_init(&pw, packed, sizeof(packed));
    meshc_writer_put_varint(&pw, 111);
    meshc_writer_put_varint(&pw, 222);
    meshc_writer_put_varint(&pw, 333);
    meshc_writer_init(&lw, lora, sizeof(lora));
    meshc_writer_put_message(&lw, 103, packed, pw.len);
    CHECK(decode_lora_body(lora, lw.len, &evt), "ignore_incoming packed: декодирован");
    CHECK(evt.lora_ignore_incoming_count == 3, "ignore_incoming packed: count=3");
    CHECK(evt.lora_ignore_incoming[0] == 111, "ignore_incoming packed: [0]=111");
    CHECK(evt.lora_ignore_incoming[1] == 222, "ignore_incoming packed: [1]=222");
    CHECK(evt.lora_ignore_incoming[2] == 333, "ignore_incoming packed: [2]=333");

    /* 2. смешанная форма: packed [444, 555] + unpacked 666 — декодер
       принимает обе формы (как nanopb) */
    meshc_writer_init(&pw, packed, sizeof(packed));
    meshc_writer_put_varint(&pw, 444);
    meshc_writer_put_varint(&pw, 555);
    meshc_writer_init(&lw, lora, sizeof(lora));
    meshc_writer_put_message(&lw, 103, packed, pw.len);
    meshc_writer_put_tag(&lw, 103, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&lw, 666);
    CHECK(decode_lora_body(lora, lw.len, &evt), "ignore_incoming mixed: декодирован");
    CHECK(evt.lora_ignore_incoming_count == 3, "ignore_incoming mixed: count=3");
    CHECK(evt.lora_ignore_incoming[0] == 444, "ignore_incoming mixed: [0]=444");
    CHECK(evt.lora_ignore_incoming[1] == 555, "ignore_incoming mixed: [1]=555");
    CHECK(evt.lora_ignore_incoming[2] == 666, "ignore_incoming mixed: [2]=666");

    /* 3. пустой packed (LEN=0) — валидный пустой список, без падений */
    meshc_writer_init(&lw, lora, sizeof(lora));
    meshc_writer_put_tag(&lw, 103, MESHC_WIRE_LEN);
    meshc_writer_put_varint(&lw, 0);
    CHECK(decode_lora_body(lora, lw.len, &evt), "ignore_incoming empty packed: декодирован");
    CHECK(evt.lora_ignore_incoming_count == 0, "ignore_incoming empty packed: count=0");

    /* 4. битый packed: обрыв варинта (бит продолжения, блок кончился) —
       строгий стиль кодека: отказ декода всего события */
    uint8_t badPacked[1] = {0x80};
    meshc_writer_init(&lw, lora, sizeof(lora));
    meshc_writer_put_message(&lw, 103, badPacked, 1);
    CHECK(!decode_lora_body(lora, lw.len, &evt), "ignore_incoming битый packed: отказ (строго)");

    /* 5. cap: packed с 6 значениями — сохраняются первые 4 (массив [4]) */
    meshc_writer_init(&pw, packed, sizeof(packed));
    for (uint32_t v = 1; v <= 6; v++) meshc_writer_put_varint(&pw, v * 100);
    meshc_writer_init(&lw, lora, sizeof(lora));
    meshc_writer_put_message(&lw, 103, packed, pw.len);
    CHECK(decode_lora_body(lora, lw.len, &evt), "ignore_incoming cap: декодирован");
    CHECK(evt.lora_ignore_incoming_count == 4, "ignore_incoming cap: count=4");
    CHECK(evt.lora_ignore_incoming[0] == 100, "ignore_incoming cap: [0]=100");
    CHECK(evt.lora_ignore_incoming[3] == 400, "ignore_incoming cap: [3]=400");
}

int main(void) {
    printf("MeshCCtests: pure-C прогон ядра MeshC (host/Android)\n");
    test_varint_golden();
    test_varint_fuzz();
    test_varint_errors();
    test_captured_packets();
    test_unknown_len_fields();
    test_encode_goldens();
    test_node_admin_encoders();
    test_reaction_decode();
    test_routing_and_nodeinfo();
    test_nodeinfo_packet();
    test_event_to_json();
    test_cap_zero_accessors();
    test_canned_messages();
    test_module_config();
    test_lora_ignore_incoming_packed();
    test_telemetry_decode();
    test_traceroute_decode();
    test_position_message();
    printf("\nПроверок выполнено: %d\n", g_checks);
    if (g_failures == 0) {
        printf("ВСЕ C-ТЕСТЫ ПРОЙДЕНЫ ✓\n");
        return 0;
    }
    printf("ПРОВАЛЕНО: %d\n", g_failures);
    return 1;
}
