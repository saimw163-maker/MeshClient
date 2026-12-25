/*
 * meshc_emul_ctests — контракт-тесты виртуального radio-эмулятора:
 * «эмулятор → FromRadio-байты → meshc_dec_from_radio» (round-trip типов
 * шагов), петля want_config (эхо id), admin get-ответы и тишина,
 * fail-fast валидация сценариев.
 *
 * Сборка: CMake-таргет meshc_emul_ctests (Sources/MeshC/CMakeLists.txt)
 * + ctest; Scripts/run_ctests.sh. Сессионный паритет-харнесс — Tests/
 * MeshCEmulatorTests (Swift) ↔ android ParityScenarioTest (Kotlin);
 * общий каталог сценариев Tests/Scenarios.
 */
#include <stdio.h>
#include <string.h>
#include <math.h>

#include "mesh_emul.h"
#include "mesh_codec.h"

static int g_failures = 0;
static int g_checks = 0;

static void check(bool ok, const char *what) {
    g_checks++;
    if (!ok) {
        g_failures++;
        printf("  FAIL: %s\n", what);
    }
}

static void check_eq_u32(uint32_t got, uint32_t want, const char *what) {
    g_checks++;
    if (got != want) {
        g_failures++;
        printf("  FAIL: %s (got %u, want %u)\n", what, got, want);
    }
}

static void check_eq_i(int got, int want, const char *what) {
    g_checks++;
    if (got != want) {
        g_failures++;
        printf("  FAIL: %s (got %d, want %d)\n", what, got, want);
    }
}

static void check_f(float got, float want, const char *what) {
    g_checks++;
    if (fabsf(got - want) > 1e-4f) {
        g_failures++;
        printf("  FAIL: %s (got %f, want %f)\n", what, got, want);
    }
}

/* Извлекает следующее BYTES-событие и декодирует его через MeshC.
   Возвращает true при успехе (evt заполнен). */
static bool next_decoded(MeshcEmul *e, MeshcFromRadioEvent *evt, const char *what) {
    uint8_t buf[4096];
    char err[256] = {0};
    int kind = meshc_emul_next_event(e, buf, sizeof(buf), err, sizeof(err));
    check(kind == MESHC_EMUL_BYTES, what);
    if (kind != MESHC_EMUL_BYTES) return false;
    check(err[0] == '\0', what);
    size_t len = meshc_emul_last_event_len(e);
    bool ok = meshc_dec_from_radio(buf, len, evt);
    check(ok, what);
    return ok;
}

int main(void) {
    printf("MeshCEmulator C-тесты\n");
    char err[256];
    MeshcFromRadioEvent evt;

    /* ---- Тест 1: round-trip всех типов шагов ---- */
    {
        const char *scenario =
            "{"
            "\"my_node_num\": 3148439428,"
            "\"emits\": ["
              "{\"type\":\"my_info\",\"node_num\":3148439428,\"reboot_count\":12,"
               "\"device_id_hex\":\"aabbccdd\",\"firmware_edition\":0,\"nodedb_count\":3},"
              "{\"type\":\"node_info\",\"node_num\":999,\"long_name\":\"Тест-нода\","
               "\"short_name\":\"TN\",\"user_id\":\"!deadbeef\",\"lat\":53.24431,\"lon\":50.18583,"
               "\"alt\":150,\"snr\":8.5,\"last_heard\":123456,\"battery\":87,\"voltage\":4.05,"
               "\"uptime_seconds\":9370,\"hops_away\":2,\"channel\":1,\"via_mqtt\":false,"
               "\"hw_model\":1,\"role\":2},"
              "{\"type\":\"channel\",\"index\":0,\"role\":1,\"name\":\"Default\",\"psk_hex\":\"01\"},"
              "{\"type\":\"config\","
               "\"lora\":{\"use_preset\":true,\"modem_preset\":11,\"bandwidth\":3,\"spread_factor\":9,"
                "\"coding_rate\":5,\"frequency_offset\":0.0,\"region\":21,\"hop_limit\":5,"
                "\"tx_enabled\":true,\"tx_power\":30,\"ignore_mqtt\":false,"
                "\"ignore_incoming\":[7,8]},"
               "\"bluetooth\":{\"mode\":1,\"fixed_pin\":1234}},"
              "{\"type\":\"metadata\",\"firmware_version\":\"2.7.19\"},"
              "{\"type\":\"config_complete\",\"id\":777},"
              "{\"type\":\"packet\",\"from\":999,\"to\":\"my\",\"channel\":0,\"id\":7,"
               "\"portnum\":\"text\",\"text\":\"привет\",\"want_ack\":true,"
               "\"rx_snr\":6.25,\"rx_rssi\":-75},"
              "{\"type\":\"packet\",\"from\":\"my\",\"to\":\"broadcast\",\"channel\":0,\"id\":8,"
               "\"portnum\":\"position\",\"lat\":55.75234,\"lon\":37.61567,\"alt\":120,\"time\":1000},"
              "{\"type\":\"packet\",\"from\":999,\"to\":\"my\",\"id\":9,\"portnum\":\"telemetry\","
               "\"tel_time\":2000,\"tel_device\":{\"battery\":55,\"voltage\":3.9,\"uptime_seconds\":100},"
               "\"tel_env\":{\"temperature\":21.5,\"humidity\":48.25,\"iaq\":75}},"
              "{\"type\":\"packet\",\"from\":999,\"to\":\"my\",\"id\":13,\"portnum\":\"telemetry\","
               "\"tel_power\":{\"ch1_voltage\":4.1,\"ch1_current\":0.2}},"
              "{\"type\":\"packet\",\"from\":3148439428,\"to\":\"my\",\"id\":10,"
               "\"portnum\":\"routing\",\"routing_error\":0,\"request_id\":7},"
              "{\"type\":\"packet\",\"from\":999,\"to\":\"my\",\"id\":11,"
               "\"portnum\":\"traceroute\",\"route\":[3148439428,555,999]},"
              "{\"type\":\"packet\",\"from\":999,\"to\":\"my\",\"id\":12,"
               "\"portnum\":\"nodeinfo\",\"user_id\":\"!deadbeef\",\"long_name\":\"Тест-нода\","
               "\"short_name\":\"TN\",\"hw_model\":1,\"role\":2},"
              "{\"type\":\"disconnect\"}"
            "]}";
        MeshcEmul *e = NULL;
        err[0] = '\0';
        check(meshc_emul_load(&e, scenario, err, sizeof(err)), err);
        if (e == NULL) goto summarize;

        check(next_decoded(e, &evt, "1: my_info") && evt.type == MESHC_EVT_MY_INFO,
              "1: my_info");
        check_eq_u32(evt.my_node_num, 3148439428, "1: my_node_num");
        check_eq_u32(evt.reboot_count, 12, "1: reboot_count");
        check_eq_u32(evt.nodedb_count, 3, "1: nodedb_count");
        check(evt.device_id_len == 4 && evt.device_id[0] == 0xaa, "1: device_id");

        check(next_decoded(e, &evt, "1: node_info") && evt.type == MESHC_EVT_NODE_INFO,
              "1: node_info");
        check_eq_u32(evt.node_num, 999, "1: node_num");
        check(strcmp(evt.long_name, "Тест-нода") == 0, "1: long_name UTF-8");
        check(strcmp(evt.short_name, "TN") == 0, "1: short_name");
        check(strcmp(evt.user_id, "!deadbeef") == 0, "1: user_id");
        check(evt.has_latitude && evt.latitude_i == 532443100, "1: latitude_i");
        check(evt.has_longitude && evt.longitude_i == 501858300, "1: longitude_i");
        check(evt.has_altitude && evt.altitude == 150, "1: altitude");
        check_f(evt.snr, 8.5f, "1: snr");
        check_eq_u32(evt.last_heard, 123456, "1: last_heard");
        check(evt.has_device_metrics && evt.battery_level == 87, "1: battery");
        check_f(evt.voltage, 4.05f, "1: voltage");
        check(evt.has_uptime_seconds && evt.uptime_seconds == 9370, "1: uptime");
        check_eq_i(evt.node_hops_away, 2, "1: hops_away");
        check_eq_u32(evt.node_channel, 1, "1: node channel");
        check_eq_i(evt.hw_model, 1, "1: hw_model");
        check_eq_i(evt.role, 2, "1: role");

        check(next_decoded(e, &evt, "1: channel") && evt.type == MESHC_EVT_CHANNEL,
              "1: channel");
        check_eq_i(evt.ch_index, 0, "1: channel index");
        check_eq_i(evt.ch_role, 1, "1: channel role");
        check(strcmp(evt.ch_name, "Default") == 0, "1: channel name");
        check_eq_i(evt.ch_psk_len, 1, "1: channel psk len");

        check(next_decoded(e, &evt, "1: config") && evt.type == MESHC_EVT_CONFIG, "1: config");
        check(evt.lora_use_preset, "1: lora use_preset");
        check_eq_i(evt.lora_modem_preset, 11, "1: lora modem_preset");
        check_eq_u32(evt.lora_bandwidth, 3, "1: lora bandwidth");
        check_eq_u32(evt.lora_spread_factor, 9, "1: lora spread_factor");
        check_eq_u32(evt.lora_coding_rate, 5, "1: lora coding_rate");
        check_eq_i(evt.lora_region, 21, "1: lora region");
        check_eq_u32(evt.lora_hop_limit, 5, "1: lora hop_limit");
        check(evt.lora_tx_enabled, "1: lora tx_enabled");
        check_eq_i(evt.lora_tx_power, 30, "1: lora tx_power");
        check(evt.lora_ignore_incoming_count == 2 &&
                  evt.lora_ignore_incoming[0] == 7 && evt.lora_ignore_incoming[1] == 8,
              "1: lora ignore_incoming");
        check_eq_i(evt.bluetooth_mode, 1, "1: bluetooth mode");
        check_eq_u32(evt.bluetooth_fixed_pin, 1234, "1: bluetooth fixed_pin");

        check(next_decoded(e, &evt, "1: metadata") && evt.type == MESHC_EVT_METADATA,
              "1: metadata");
        check(strcmp(evt.firmware_version, "2.7.19") == 0, "1: firmware_version");

        check(next_decoded(e, &evt, "1: config_complete") &&
                  evt.type == MESHC_EVT_CONFIG_COMPLETE,
              "1: config_complete");
        check_eq_u32(evt.config_complete_id, 777, "1: config_complete_id");

        check(next_decoded(e, &evt, "1: packet text") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet text");
        check_eq_u32(evt.pkt_from, 999, "1: text from");
        check_eq_u32(evt.pkt_to, 3148439428, "1: text to=my");
        check_eq_u32(evt.pkt_channel, 0, "1: text channel");
        check_eq_u32(evt.pkt_id, 7, "1: text id");
        check_eq_u32(evt.pkt_portnum, MESHC_PORT_TEXT_MESSAGE, "1: text portnum");
        check(evt.pkt_payload_len == 12 && memcmp(evt.pkt_payload, "привет", 12) == 0,
              "1: text payload UTF-8");
        check_f(evt.pkt_rx_snr, 6.25f, "1: rx_snr");
        check(evt.has_pkt_rx_rssi && evt.pkt_rx_rssi == -75, "1: rx_rssi отрицательный");

        check(next_decoded(e, &evt, "1: packet position") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet position");
        check_eq_u32(evt.pkt_from, 3148439428, "1: position from=my");
        check_eq_u32(evt.pkt_to, MESHC_BROADCAST_ADDR, "1: position to=broadcast");
        check_eq_u32(evt.pkt_portnum, MESHC_PORT_POSITION_APP, "1: position portnum");
        check(evt.has_pos_payload && evt.pos_latitude_i == 557523400, "1: pos lat_i");
        check(evt.has_pos_payload && evt.pos_longitude_i == 376156700, "1: pos lon_i");
        check(evt.has_pos_altitude && evt.pos_altitude == 120, "1: pos alt");

        check(next_decoded(e, &evt, "1: packet telemetry") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet telemetry");
        check_eq_u32(evt.pkt_portnum, MESHC_PORT_TELEMETRY, "1: tel portnum");
        check(evt.has_tel_payload, "1: tel payload");
        check_eq_u32(evt.tel_time, 2000, "1: tel time");
        /* Декодер выставляет tel_kind по последнему разобранному варианту
           oneof: device+env в одном пакете → kind = ENVIRONMENT (реальная
           прошивка шлёт один вариант на пакет — power вынесен отдельным
           пакетом ниже) */
        check_eq_i(evt.tel_kind, MESHC_TEL_ENVIRONMENT, "1: tel kind env (последний вариант)");
        check(evt.battery_level == 55, "1: tel battery");
        check(evt.has_tel_temperature && fabsf(evt.tel_temperature - 21.5f) < 1e-4f,
              "1: tel temperature");
        check(evt.has_tel_humidity && fabsf(evt.tel_humidity - 48.25f) < 1e-4f,
              "1: tel humidity");
        check(evt.has_tel_iaq && evt.tel_iaq == 75, "1: tel iaq");

        check(next_decoded(e, &evt, "1: packet telemetry power") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet telemetry power");
        check_eq_u32(evt.pkt_id, 13, "1: tel power id");
        check_eq_i(evt.tel_kind, MESHC_TEL_POWER, "1: tel kind power");
        check(evt.has_tel_power && fabsf(evt.tel_ch1_voltage - 4.1f) < 1e-4f,
              "1: tel power ch1");

        check(next_decoded(e, &evt, "1: packet routing (ACK)") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet routing");
        check_eq_u32(evt.pkt_portnum, MESHC_PORT_ROUTING, "1: routing portnum");
        check_eq_i(evt.routing_error, 0, "1: ACK error_reason NONE");
        check_eq_u32(evt.pkt_request_id, 7, "1: ACK request_id");

        check(next_decoded(e, &evt, "1: packet traceroute") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet traceroute");
        check_eq_u32(evt.pkt_portnum, MESHC_PORT_TRACEROUTE, "1: traceroute portnum");
        check(evt.has_route_discovery && evt.route_count == 3, "1: route count");
        check(evt.route[0] == 3148439428 && evt.route[1] == 555 && evt.route[2] == 999,
              "1: route hops");

        check(next_decoded(e, &evt, "1: packet nodeinfo") &&
                  evt.type == MESHC_EVT_MESH_PACKET,
              "1: packet nodeinfo");
        check_eq_u32(evt.pkt_portnum, MESHC_PORT_NODEINFO, "1: nodeinfo portnum");
        check(evt.has_nodeinfo_user, "1: nodeinfo user");
        check(strcmp(evt.long_name, "Тест-нода") == 0, "1: nodeinfo long_name");
        check_eq_i(evt.hw_model, 1, "1: nodeinfo hw_model");

        uint8_t buf[4096];
        char err2[256] = {0};
        check(meshc_emul_next_event(e, buf, sizeof(buf), err2, sizeof(err2)) ==
                  MESHC_EMUL_DISCONNECT,
              "1: disconnect-действие");
        check(meshc_emul_next_event(e, buf, sizeof(buf), err2, sizeof(err2)) ==
                  MESHC_EMUL_NONE,
              "1: очередь пуста");
        meshc_emul_free(e);
    }

    /* ---- Тест 2: петля want_config (эхо id, реконнект) ---- */
    {
        const char *scenario =
            "{\"my_node_num\":42,"
            "\"on_want_config\":["
              "{\"type\":\"my_info\",\"node_num\":42,\"reboot_count\":2},"
              "{\"type\":\"node_info\",\"node_num\":7,\"long_name\":\"N7\"},"
              "{\"type\":\"config_complete\",\"id\":\"want_config\"}"
            "]}";
        MeshcEmul *e = NULL;
        err[0] = '\0';
        check(meshc_emul_load(&e, scenario, err, sizeof(err)), err);
        if (e == NULL) goto summarize;

        check(meshc_emul_pending_count(e) == 0, "2: до want_config очередь пуста");
        uint8_t toradio[64];
        size_t tn = meshc_enc_want_config_id(toradio, sizeof(toradio), 987654);
        check(tn > 0, "2: want_config закодирован");
        char err2[256] = {0};
        check(meshc_emul_feed_to_radio(e, toradio, tn, err2, sizeof(err2)), err2);
        check_eq_u32(meshc_emul_to_radio_count(e), 1, "2: счётчик ToRadio");
        check(meshc_emul_pending_count(e) == 3, "2: 3 события в очереди");

        check(next_decoded(e, &evt, "2: my_info") && evt.type == MESHC_EVT_MY_INFO,
              "2: my_info");
        check_eq_u32(evt.reboot_count, 2, "2: reboot_count");
        check(next_decoded(e, &evt, "2: node_info") && evt.type == MESHC_EVT_NODE_INFO,
              "2: node_info");
        check(next_decoded(e, &evt, "2: config_complete") &&
                  evt.type == MESHC_EVT_CONFIG_COMPLETE,
              "2: config_complete");
        check_eq_u32(evt.config_complete_id, 987654, "2: эхо want_config_id");
        check(meshc_emul_pending_count(e) == 0, "2: очередь пуста");

        /* Второй want_config (сценарий реконнекта) — новый id, снова дамп */
        size_t tn2 = meshc_enc_want_config_id(toradio, sizeof(toradio), 111222);
        check(meshc_emul_feed_to_radio(e, toradio, tn2, err2, sizeof(err2)), err2);
        check_eq_u32(meshc_emul_to_radio_count(e), 2, "2: второй ToRadio");
        next_decoded(e, &evt, "2: my_info (2)");
        next_decoded(e, &evt, "2: node_info (2)");
        check(next_decoded(e, &evt, "2: config_complete (2)"), "2: config_complete (2)");
        check_eq_u32(evt.config_complete_id, 111222, "2: эхо нового id");
        meshc_emul_free(e);
    }

    /* ---- Тест 3: admin get_canned → ответ; без настройки — тишина ---- */
    {
        const char *scenario =
            "{\"my_node_num\":42,"
            "\"on_admin_get\":{\"canned_messages\":\"Помощь|Статус\"}}";
        MeshcEmul *e = NULL;
        err[0] = '\0';
        check(meshc_emul_load(&e, scenario, err, sizeof(err)), err);
        if (e != NULL) {
            uint8_t toradio[256];
            size_t tn = meshc_enc_admin_get_canned_messages(toradio, sizeof(toradio), 5, 42);
            check(tn > 0, "3: get_canned закодирован");
            char err2[256] = {0};
            check(meshc_emul_feed_to_radio(e, toradio, tn, err2, sizeof(err2)), err2);
            check(meshc_emul_pending_count(e) == 1, "3: один ответ в очереди");
            check(next_decoded(e, &evt, "3: ответ декодирован"), "3: ответ");
            check_eq_i(evt.type, MESHC_EVT_MESH_PACKET, "3: mesh packet");
            check_eq_u32(evt.pkt_portnum, MESHC_PORT_ADMIN, "3: ADMIN_APP");
            check(evt.is_admin_response, "3: admin-ответ");
            check(evt.has_canned_messages, "3: canned-поле передано");
            check(strcmp(evt.canned_messages, "Помощь|Статус") == 0, "3: текст canned");
            /* Сессия коррелирует admin-ответ по наличию payload-поля
               (has_canned_messages) и pending-флагу, НЕ по Data.request_id —
               запрос его не несёт (enc_admin_packet ставит MeshPacket.id) */
            meshc_emul_free(e);
        }
        /* Без on_admin_get — тишина («рация не ответила») */
        MeshcEmul *e2 = NULL;
        err[0] = '\0';
        check(meshc_emul_load(&e2, "{\"my_node_num\":42}", err, sizeof(err)), err);
        if (e2 != NULL) {
            uint8_t toradio[256];
            size_t tn = meshc_enc_admin_get_canned_messages(toradio, sizeof(toradio), 5, 42);
            char err2[256] = {0};
            check(meshc_emul_feed_to_radio(e2, toradio, tn, err2, sizeof(err2)), err2);
            check(meshc_emul_pending_count(e2) == 0, "3: тишина без настройки");
            meshc_emul_free(e2);
        }
    }

    /* ---- Тест 4: fail-fast валидация сценария ---- */
    {
        MeshcEmul *e = NULL;
        err[0] = '\0';
        check(!meshc_emul_load(&e, "{сломанный", err, sizeof(err)), "4: битый JSON отклонён");
        e = NULL;
        check(!meshc_emul_load(&e, "{\"emits\":[{\"type\":\"неизвестный\"}]}", err, sizeof(err)),
              "4: неизвестный type отклонён");
        e = NULL;
        check(!meshc_emul_load(&e, "{\"emits\":[{\"type\":\"node_info\"}]}", err, sizeof(err)),
              "4: node_info без node_num отклонён");
        e = NULL;
        check(!meshc_emul_load(&e,
                      "{\"emits\":[{\"type\":\"config_complete\",\"id\":\"want_config\"}]}",
                      err, sizeof(err)),
              "4: config_complete вне on_want_config отклонён");
        e = NULL;
        check(!meshc_emul_load(&e, "{\"on_want_config\":5}", err, sizeof(err)),
              "4: on_want_config не массив — отклонён");
        check(e == NULL, "4: ручка не выдана при ошибке");
    }

summarize:;
    printf("ИТОГ: %d проверок, %d провалов\n", g_checks, g_failures);
    return g_failures ? 1 : 0;
}
