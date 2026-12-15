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

int main(void) {
    printf("MeshCCtests: pure-C прогон ядра MeshC (host/Android)\n");
    test_varint_golden();
    test_varint_fuzz();
    test_varint_errors();
    test_captured_packets();
    test_unknown_len_fields();
    test_encode_goldens();
    test_reaction_decode();
    test_routing_and_nodeinfo();
    test_event_to_json();
    printf("\nПроверок выполнено: %d\n", g_checks);
    if (g_failures == 0) {
        printf("ВСЕ C-ТЕСТЫ ПРОЙДЕНЫ ✓\n");
        return 0;
    }
    printf("ПРОВАЛЕНО: %d\n", g_failures);
    return 1;
}