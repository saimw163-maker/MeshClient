/*
 * mesh_codec.c — кодек подмножества Meshtastic поверх mesh_proto.
 *
 * Номера полей соответствуют meshtastic/protobufs (firmware 2.7):
 *   ToRadio:      packet=1, want_config_id=3
 *   MeshPacket:   from=1(f32), to=2(f32), channel=3, decoded=4, id=6(f32),
 *                 hop_limit=9, want_ack=10, priority=11,
 *                 rx_snr=8(f32), rx_rssi=12 (int32 varint)
 *   Data:         portnum=1, payload=2, want_response=3, request_id=6(f32)
 *   FromRadio:    packet=2, my_info=3, node_info=4, config=5,
 *                 config_complete_id=7, channel=10, metadata=13
 *   MyNodeInfo:   my_node_num=1, reboot_count=8, nodedb_count=15
 *   NodeInfo:     num=1, user=2, snr=4(f32), last_heard=5(f32),
 *                 channel=7, via_mqtt=8
 *   User:         id=1, long_name=2, short_name=3
 *   Channel:      index=1, settings=2, role=3
 *   ChannelSettings: psk=2, name=3
 *   Config:       bluetooth=7 ; BluetoothConfig: mode=2
 *   DeviceMetadata: firmware_version=1
 *   Routing:      error_reason=3
 *   AdminMessage: set_channel=33
 */
#include "mesh_codec.h"
#include <string.h>
#include <math.h>

/* ============================ Encode ============================ */

/* Data { portnum, payload, want_response, request_id } */
static size_t enc_data(uint8_t *buf, size_t cap, uint32_t portnum,
                       const uint8_t *payload, size_t payload_len,
                       bool want_response, uint32_t request_id,
                       bool has_request_id,
                       uint32_t reply_id, bool has_reply_id,
                       uint32_t emoji_flag) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    meshc_writer_put_tag(&w, 1, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&w, portnum);
    if (payload_len > 0) {
        /* tag + длина + payload — обязательно через put_message */
        meshc_writer_put_message(&w, 2, payload, payload_len);
    }
    if (want_response) {
        meshc_writer_put_tag(&w, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&w, 1);
    }
    if (has_request_id) {
        meshc_writer_put_tag(&w, 6, MESHC_WIRE_FIXED32);
        meshc_writer_put_fixed32(&w, request_id);
    }
    if (has_reply_id) {
        meshc_writer_put_tag(&w, 7, MESHC_WIRE_FIXED32); /* reply_id */
        meshc_writer_put_fixed32(&w, reply_id);
    }
    if (emoji_flag != 0) {
        meshc_writer_put_tag(&w, 8, MESHC_WIRE_FIXED32); /* Data.emoji (tapback) */
        meshc_writer_put_fixed32(&w, emoji_flag);
    }
    return w.overflow ? 0 : w.len;
}

size_t meshc_enc_want_config_id(uint8_t *buf, size_t cap, uint32_t config_id) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    meshc_writer_put_tag(&w, 3, MESHC_WIRE_VARINT); /* want_config_id */
    meshc_writer_put_varint(&w, config_id);
    return w.overflow ? 0 : w.len;
}

/* ToRadio { packet: MeshPacket } — общий обёртка для текстовых и admin-пакетов */
static size_t enc_to_radio_packet(uint8_t *buf, size_t cap,
                                  const uint8_t *pkt, size_t pkt_len) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    meshc_writer_put_message(&w, 1, pkt, pkt_len); /* ToRadio.packet */
    return w.overflow ? 0 : w.len;
}

/* MeshPacket { to, channel, decoded, id, hop_limit, want_ack } — поля по возрастанию */
static size_t enc_mesh_packet(uint8_t *buf, size_t cap, uint32_t to,
                              uint32_t channel, uint32_t packet_id,
                              const uint8_t *data, size_t data_len,
                              bool want_ack, uint32_t hop_limit) {
    MeshcWriter w;
    meshc_writer_init(&w, buf, cap);
    meshc_writer_put_tag(&w, 2, MESHC_WIRE_FIXED32); /* to */
    meshc_writer_put_fixed32(&w, to);
    if (channel != 0) {
        meshc_writer_put_tag(&w, 3, MESHC_WIRE_VARINT); /* channel */
        meshc_writer_put_varint(&w, channel);
    }
    meshc_writer_put_message(&w, 4, data, data_len); /* decoded */
    meshc_writer_put_tag(&w, 6, MESHC_WIRE_FIXED32); /* id */
    meshc_writer_put_fixed32(&w, packet_id);
    if (hop_limit != 0) {
        meshc_writer_put_tag(&w, 9, MESHC_WIRE_VARINT); /* hop_limit */
        meshc_writer_put_varint(&w, hop_limit);
    }
    if (want_ack) {
        meshc_writer_put_tag(&w, 10, MESHC_WIRE_VARINT); /* want_ack */
        meshc_writer_put_varint(&w, 1);
    }
    return w.overflow ? 0 : w.len;
}

size_t meshc_enc_text_message(uint8_t *buf, size_t cap, const MeshcTextMessage *msg) {
    uint8_t data_buf[MESHC_MAX_MSG_LEN];
    size_t data_len = enc_data(data_buf, sizeof(data_buf),
                               MESHC_PORT_TEXT_MESSAGE,
                               msg->text, msg->text_len,
                               false, 0, false,
                               msg->reply_id, msg->has_reply_id,
                               msg->emoji_flag);
    if (data_len == 0 && msg->text_len > 0) return 0;

    uint8_t pkt_buf[MESHC_MAX_MSG_LEN];
    size_t pkt_len = enc_mesh_packet(pkt_buf, sizeof(pkt_buf),
                                     msg->to, msg->channel, msg->packet_id,
                                     data_buf, data_len,
                                     msg->want_ack, msg->hop_limit);
    if (pkt_len == 0) return 0;

    return enc_to_radio_packet(buf, cap, pkt_buf, pkt_len);
}

size_t meshc_enc_traceroute_request(uint8_t *buf, size_t cap,
                                    uint32_t packet_id, uint32_t to,
                                    uint32_t channel, uint32_t hop_limit) {
    /* Data { portnum=TRACEROUTE_APP, want_response=true }, payload пуст.
       want_ack=true — ОБЯЗАТЕЛЬНО (семантика прошивки: TraceRouteModule
       ставит его в своих запросах — «use reliable delivery for traceroute
       requests»): MeshModule::setReplyTo копирует want_ack запроса в ответ
       RouteDiscovery, т.е. ответ становится надёжным (ретрансляции до
       доставки). Без want_ack ответ уходит однократно и теряется в
       загруженной сети — маршрут никогда не приходит (таймаут). */
    uint8_t data_buf[64];
    size_t data_len = enc_data(data_buf, sizeof(data_buf),
                               MESHC_PORT_TRACEROUTE,
                               NULL, 0,
                               true, 0, false,
                               0, false, 0);
    if (data_len == 0) return 0;

    uint8_t pkt_buf[MESHC_MAX_MSG_LEN];
    size_t pkt_len = enc_mesh_packet(pkt_buf, sizeof(pkt_buf),
                                     to, channel, packet_id,
                                     data_buf, data_len,
                                     true, hop_limit); /* want_ack — см. выше */
    if (pkt_len == 0) return 0;

    return enc_to_radio_packet(buf, cap, pkt_buf, pkt_len);
}

size_t meshc_enc_position_message(uint8_t *buf, size_t cap, const MeshcPositionMessage *msg) {
    /* Position { latitude_i=1 sfixed32, longitude_i=2 sfixed32,
       altitude=3 int32 (varint; отрицательные — 64-битное знаковое
       расширение, как int32 proto3), time=4 fixed32 (epoch-секунды;
       0 — поле опускается, proto3 default omission) } */
    uint8_t pos_buf[32];
    MeshcWriter p;
    meshc_writer_init(&p, pos_buf, sizeof(pos_buf));
    meshc_writer_put_tag(&p, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&p, (uint32_t)msg->latitude_i);
    meshc_writer_put_tag(&p, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&p, (uint32_t)msg->longitude_i);
    if (msg->has_altitude) {
        meshc_writer_put_tag(&p, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&p, (uint64_t)(int64_t)msg->altitude);
    }
    if (msg->time != 0) {
        meshc_writer_put_tag(&p, 4, MESHC_WIRE_FIXED32);
        meshc_writer_put_fixed32(&p, msg->time);
    }
    if (p.overflow) return 0;

    uint8_t data_buf[64];
    size_t data_len = enc_data(data_buf, sizeof(data_buf),
                               MESHC_PORT_POSITION_APP,
                               pos_buf, p.len,
                               msg->want_response, 0, false,
                               0, false, 0);
    if (data_len == 0) return 0;

    uint8_t pkt_buf[MESHC_MAX_MSG_LEN];
    size_t pkt_len = enc_mesh_packet(pkt_buf, sizeof(pkt_buf),
                                     msg->to, msg->channel, msg->packet_id,
                                     data_buf, data_len,
                                     msg->want_ack, msg->hop_limit);
    if (pkt_len == 0) return 0;

    return enc_to_radio_packet(buf, cap, pkt_buf, pkt_len);
}

size_t meshc_enc_admin_set_channel(uint8_t *buf, size_t cap,
                                   uint32_t my_node_num,
                                   const MeshcAdminChannel *ch) {
    /* ChannelSettings { psk=2, name=3 } */
    uint8_t settings_buf[256];
    {
        MeshcWriter s;
        meshc_writer_init(&s, settings_buf, sizeof(settings_buf));
        if (ch->psk_len > 0 && ch->psk != NULL) {
            meshc_writer_put_message(&s, 2, ch->psk, ch->psk_len);
        }
        if (ch->name_len > 0 && ch->name != NULL) {
            meshc_writer_put_message(&s, 3, ch->name, ch->name_len);
        }
        if (s.overflow) return 0;

        /* Channel { index=1, settings=2, role=3 } */
        uint8_t ch_buf[512];
        MeshcWriter c;
        meshc_writer_init(&c, ch_buf, sizeof(ch_buf));
        meshc_writer_put_tag(&c, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&c, (uint64_t)(int64_t)ch->index); /* int32 -> varint */
        meshc_writer_put_message(&c, 2, settings_buf, s.len);
        meshc_writer_put_tag(&c, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&c, (uint64_t)(int64_t)ch->role);
        if (c.overflow) return 0;

        /* AdminMessage { set_channel=33 } */
        uint8_t admin_buf[768];
        MeshcWriter a;
        meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
        meshc_writer_put_message(&a, 33, ch_buf, c.len);
        if (a.overflow) return 0;

        /* Data { portnum=ADMIN_APP, payload=admin, want_response=true } */
        uint8_t data_buf[MESHC_MAX_MSG_LEN];
        size_t data_len = enc_data(data_buf, sizeof(data_buf),
                                   MESHC_PORT_ADMIN,
                                   admin_buf, a.len,
                                   true, 0, false,
                                   0, false, 0);
        if (data_len == 0) return 0;

        /* MeshPacket { to=my_node_num, decoded, id } — локальная нода, без ack */
        uint8_t pkt_buf[MESHC_MAX_MSG_LEN];
        size_t pkt_len = enc_mesh_packet(pkt_buf, sizeof(pkt_buf),
                                         my_node_num, 0, ch->packet_id,
                                         data_buf, data_len,
                                         false, 0);
        if (pkt_len == 0) return 0;

        return enc_to_radio_packet(buf, cap, pkt_buf, pkt_len);
    }
}

/* ---- Admin-обёртка (этап 2): Data{ADMIN_APP, want_response} +
   MeshPacket{to=my_node_num, channel=0, id, want_ack=false} + ToRadio.
   Локальный admin: from==0 (доверенный пакет своей же рации). ---- */
static size_t enc_admin_packet(uint8_t *buf, size_t cap,
                               uint32_t my_node_num, uint32_t packet_id,
                               const uint8_t *admin, size_t admin_len) {
    uint8_t data_buf[MESHC_MAX_MSG_LEN];
    size_t data_len = enc_data(data_buf, sizeof(data_buf),
                               MESHC_PORT_ADMIN,
                               admin, admin_len,
                               true, 0, false,
                               0, false, 0);
    if (data_len == 0) return 0;
    uint8_t pkt_buf[MESHC_MAX_MSG_LEN];
    size_t pkt_len = enc_mesh_packet(pkt_buf, sizeof(pkt_buf),
                                     my_node_num, 0, packet_id,
                                     data_buf, data_len,
                                     false, 0);
    if (pkt_len == 0) return 0;
    return enc_to_radio_packet(buf, cap, pkt_buf, pkt_len);
}

static uint32_t float_to_fixed32(float f) {
    uint32_t bits;
    memcpy(&bits, &f, sizeof(bits));
    return bits;
}

size_t meshc_enc_admin_set_owner(uint8_t *buf, size_t cap, const MeshcAdminOwner *o) {
    /* User { id=1, long_name=2, short_name=3 } */
    uint8_t user_buf[192];
    MeshcWriter u;
    meshc_writer_init(&u, user_buf, sizeof(user_buf));
    if (o->user_id_len > 0 && o->user_id != NULL) {
        meshc_writer_put_message(&u, 1, (const uint8_t *)o->user_id, o->user_id_len);
    }
    if (o->long_name_len > 0 && o->long_name != NULL) {
        meshc_writer_put_message(&u, 2, (const uint8_t *)o->long_name, o->long_name_len);
    }
    if (o->short_name_len > 0 && o->short_name != NULL) {
        meshc_writer_put_message(&u, 3, (const uint8_t *)o->short_name, o->short_name_len);
    }
    if (u.overflow) return 0;

    /* AdminMessage { set_owner=32 } */
    uint8_t admin_buf[384];
    MeshcWriter a;
    meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
    meshc_writer_put_message(&a, 32, user_buf, u.len);
    if (a.overflow) return 0;

    return enc_admin_packet(buf, cap, o->my_node_num, o->packet_id, admin_buf, a.len);
}

size_t meshc_enc_admin_set_bluetooth(uint8_t *buf, size_t cap, const MeshcAdminBluetooth *bt) {
    /* BluetoothConfig { enabled=1, mode=2, fixed_pin=3 }; нули пропускаем (proto3) */
    uint8_t bt_buf[32];
    MeshcWriter b;
    meshc_writer_init(&b, bt_buf, sizeof(bt_buf));
    if (bt->enabled) {
        meshc_writer_put_tag(&b, 1, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&b, 1);
    }
    if (bt->mode != 0) {
        meshc_writer_put_tag(&b, 2, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&b, bt->mode);
    }
    if (bt->fixed_pin != 0) {
        meshc_writer_put_tag(&b, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&b, bt->fixed_pin);
    }
    if (b.overflow) return 0;

    /* Config { bluetooth=7 } → AdminMessage { set_config=34 } */
    uint8_t cfg_buf[64];
    MeshcWriter c;
    meshc_writer_init(&c, cfg_buf, sizeof(cfg_buf));
    meshc_writer_put_message(&c, 7, bt_buf, b.len);
    if (c.overflow) return 0;

    uint8_t admin_buf[128];
    MeshcWriter a;
    meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
    meshc_writer_put_message(&a, 34, cfg_buf, c.len);
    if (a.overflow) return 0;

    return enc_admin_packet(buf, cap, bt->my_node_num, bt->packet_id, admin_buf, a.len);
}

size_t meshc_enc_admin_set_lora(uint8_t *buf, size_t cap, const MeshcAdminLora *l) {
    /* LoRaConfig — полная секция; поля в порядке возрастания номеров,
       нулевые значения пропускаются (proto3 default omission). */
#define MESHCL_PUT_VARINT(field, value) do { \
        if ((value) != 0) { \
            meshc_writer_put_tag(&w, (uint32_t)(field), MESHC_WIRE_VARINT); \
            meshc_writer_put_varint(&w, (uint64_t)(value)); \
        } \
    } while (0)
#define MESHCL_PUT_BOOL(field, value) MESHCL_PUT_VARINT((field), (value) ? 1u : 0u)
#define MESHCL_PUT_FLOAT(field, value) do { \
        if ((value) != 0.0f) { \
            meshc_writer_put_tag(&w, (uint32_t)(field), MESHC_WIRE_FIXED32); \
            meshc_writer_put_fixed32(&w, float_to_fixed32((value))); \
        } \
    } while (0)
    uint8_t lora_buf[128];
    MeshcWriter w;
    meshc_writer_init(&w, lora_buf, sizeof(lora_buf));
    MESHCL_PUT_BOOL(1, l->use_preset);
    MESHCL_PUT_VARINT(2, l->modem_preset);
    MESHCL_PUT_VARINT(3, l->bandwidth);
    MESHCL_PUT_VARINT(4, l->spread_factor);
    MESHCL_PUT_VARINT(5, l->coding_rate);
    MESHCL_PUT_FLOAT(6, l->frequency_offset);
    MESHCL_PUT_VARINT(7, l->region);
    MESHCL_PUT_VARINT(8, l->hop_limit);
    MESHCL_PUT_BOOL(9, l->tx_enabled);
    if (l->tx_power != 0) {
        meshc_writer_put_tag(&w, 10, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&w, (uint64_t)(int64_t)l->tx_power); /* знаковое расширение */
    }
    MESHCL_PUT_VARINT(11, l->channel_num);
    MESHCL_PUT_BOOL(12, l->override_duty_cycle);
    MESHCL_PUT_BOOL(13, l->sx126x_rx_boosted_gain);
    MESHCL_PUT_FLOAT(14, l->override_frequency);
    MESHCL_PUT_BOOL(15, l->pa_fan_disabled);
    if (l->ignore_incoming != NULL) {
        uint8_t ii_max = l->ignore_incoming_count < 4 ? l->ignore_incoming_count : 4;
        for (uint8_t ii = 0; ii < ii_max; ii++) {
            if (l->ignore_incoming[ii] != 0) {
                meshc_writer_put_tag(&w, 103, MESHC_WIRE_VARINT);
                meshc_writer_put_varint(&w, l->ignore_incoming[ii]);
            }
        }
    }
    MESHCL_PUT_BOOL(104, l->ignore_mqtt);
    MESHCL_PUT_BOOL(105, l->config_ok_to_mqtt);
    MESHCL_PUT_VARINT(106, l->fem_lna_mode);
    MESHCL_PUT_BOOL(107, l->serial_hal_only);
    MESHCL_PUT_BOOL(108, l->transparent_mode);
#undef MESHCL_PUT_VARINT
#undef MESHCL_PUT_BOOL
#undef MESHCL_PUT_FLOAT
    if (w.overflow) return 0;

    /* Config { lora=6 } → AdminMessage { set_config=34 } */
    uint8_t cfg_buf[192];
    MeshcWriter c;
    meshc_writer_init(&c, cfg_buf, sizeof(cfg_buf));
    meshc_writer_put_message(&c, 6, lora_buf, w.len);
    if (c.overflow) return 0;

    uint8_t admin_buf[256];
    MeshcWriter a;
    meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
    meshc_writer_put_message(&a, 34, cfg_buf, c.len);
    if (a.overflow) return 0;

    return enc_admin_packet(buf, cap, l->my_node_num, l->packet_id, admin_buf, a.len);
}

size_t meshc_enc_admin_set_fixed_position(uint8_t *buf, size_t cap,
                                          uint32_t packet_id, uint32_t my_node_num,
                                          int32_t lat_i, int32_t lon_i,
                                          bool has_alt, int32_t alt,
                                          uint32_t time) {
    /* Position { latitude_i=1 sfixed32, longitude_i=2 sfixed32,
       altitude=3 int32, time=4 fixed32 } */
    uint8_t pos_buf[32];
    MeshcWriter p;
    meshc_writer_init(&p, pos_buf, sizeof(pos_buf));
    meshc_writer_put_tag(&p, 1, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&p, (uint32_t)lat_i);
    meshc_writer_put_tag(&p, 2, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&p, (uint32_t)lon_i);
    if (has_alt) {
        meshc_writer_put_tag(&p, 3, MESHC_WIRE_VARINT);
        meshc_writer_put_varint(&p, (uint64_t)(int64_t)alt);
    }
    meshc_writer_put_tag(&p, 4, MESHC_WIRE_FIXED32);
    meshc_writer_put_fixed32(&p, time);
    if (p.overflow) return 0;

    /* AdminMessage { set_fixed_position=41 } */
    uint8_t admin_buf[64];
    MeshcWriter a;
    meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
    meshc_writer_put_message(&a, 41, pos_buf, p.len);
    if (a.overflow) return 0;

    return enc_admin_packet(buf, cap, my_node_num, packet_id, admin_buf, a.len);
}

size_t meshc_enc_admin_remove_fixed_position(uint8_t *buf, size_t cap,
                                             uint32_t packet_id, uint32_t my_node_num) {
    /* AdminMessage { remove_fixed_position=42: true } */
    uint8_t admin_buf[16];
    MeshcWriter a;
    meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
    meshc_writer_put_tag(&a, 42, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&a, 1);
    if (a.overflow) return 0;

    return enc_admin_packet(buf, cap, my_node_num, packet_id, admin_buf, a.len);
}

/* ---- Управление нодами ----
   Все шесть операций одинаковой формы: AdminMessage{field: varint node_num}
   внутри Data{ADMIN_APP, want_response} + MeshPacket{to=my_node_num}. */
static size_t enc_admin_node_op(uint8_t *buf, size_t cap, uint32_t admin_field,
                                uint32_t packet_id, uint32_t my_node_num,
                                uint32_t node_num) {
    uint8_t admin_buf[32];
    MeshcWriter a;
    meshc_writer_init(&a, admin_buf, sizeof(admin_buf));
    meshc_writer_put_tag(&a, admin_field, MESHC_WIRE_VARINT);
    meshc_writer_put_varint(&a, node_num);
    if (a.overflow) return 0;
    return enc_admin_packet(buf, cap, my_node_num, packet_id, admin_buf, a.len);
}

size_t meshc_enc_admin_remove_by_nodenum(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t node_num) {
    return enc_admin_node_op(buf, cap, 38, packet_id, my_node_num, node_num);
}

size_t meshc_enc_admin_set_favorite_node(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t node_num) {
    return enc_admin_node_op(buf, cap, 39, packet_id, my_node_num, node_num);
}

size_t meshc_enc_admin_remove_favorite_node(uint8_t *buf, size_t cap,
                                            uint32_t packet_id, uint32_t my_node_num,
                                            uint32_t node_num) {
    return enc_admin_node_op(buf, cap, 40, packet_id, my_node_num, node_num);
}

size_t meshc_enc_admin_set_ignored_node(uint8_t *buf, size_t cap,
                                        uint32_t packet_id, uint32_t my_node_num,
                                        uint32_t node_num) {
    return enc_admin_node_op(buf, cap, 47, packet_id, my_node_num, node_num);
}

size_t meshc_enc_admin_remove_ignored_node(uint8_t *buf, size_t cap,
                                           uint32_t packet_id, uint32_t my_node_num,
                                           uint32_t node_num) {
    return enc_admin_node_op(buf, cap, 48, packet_id, my_node_num, node_num);
}

size_t meshc_enc_admin_toggle_muted_node(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t node_num) {
    return enc_admin_node_op(buf, cap, 49, packet_id, my_node_num, node_num);
}

/* ============================ Decode ============================ */

static void copy_str(char *dst, size_t dst_cap, const uint8_t *src, size_t src_len) {
    size_t n = src_len < dst_cap - 1 ? src_len : dst_cap - 1;
    if (n > 0 && src != NULL) memcpy(dst, src, n);
    dst[n] = '\0';
}

static float fixed32_to_float(uint32_t bits) {
    float f;
    memcpy(&f, &bits, sizeof(f));
    return f;
}

/* Position { latitude_i=1 sfixed32, longitude_i=2 sfixed32, altitude=3 int32 }
   Выходные указатели могут быть NULL (поле пропускается). */
static void parse_position_body(const uint8_t *msg, size_t len,
                                bool *has_lat, int32_t *lat,
                                bool *has_lon, int32_t *lon,
                                bool *has_alt, int32_t *alt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        switch (field) {
        case 1: /* latitude_i (sfixed32) */
            if (wire != MESHC_WIRE_FIXED32) return;
            {
                int32_t v = (int32_t)meshc_reader_read_fixed32(&r);
                if (has_lat) { *has_lat = true; *lat = v; }
            }
            break;
        case 2: /* longitude_i (sfixed32) */
            if (wire != MESHC_WIRE_FIXED32) return;
            {
                int32_t v = (int32_t)meshc_reader_read_fixed32(&r);
                if (has_lon) { *has_lon = true; *lon = v; }
            }
            break;
        case 3: /* altitude (int32 varint) */
            if (wire != MESHC_WIRE_VARINT) return;
            {
                int32_t v = (int32_t)(int64_t)meshc_reader_read_varint(&r);
                if (has_alt) { *has_alt = true; *alt = v; }
            }
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return;
            break;
        }
        if (r.error) return;
    }
}

/* DeviceMetrics { battery_level=1, voltage=2, channel_utilization=3,
   air_util_tx=4, uptime_seconds=5 } — из NodeInfo.device_metrics и
   TELEMETRY_APP{device_metrics}. */
static void parse_device_metrics_body(const uint8_t *msg, size_t len,
                                      MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    evt->has_device_metrics = true;
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        switch (field) {
        case 1: /* battery_level */
            if (wire != MESHC_WIRE_VARINT) return;
            evt->battery_level = (uint32_t)meshc_reader_read_varint(&r);
            break;
        case 2: /* voltage (float fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->voltage = fixed32_to_float(meshc_reader_read_fixed32(&r));
            break;
        case 3: /* channel_utilization */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->channel_utilization = fixed32_to_float(meshc_reader_read_fixed32(&r));
            break;
        case 4: /* air_util_tx */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->air_util_tx = fixed32_to_float(meshc_reader_read_fixed32(&r));
            break;
        case 5: /* uptime_seconds */
            if (wire != MESHC_WIRE_VARINT) return;
            evt->has_uptime_seconds = true;
            evt->uptime_seconds = (uint32_t)meshc_reader_read_varint(&r);
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return;
            break;
        }
        if (r.error) return;
    }
}

/* EnvironmentMetrics { temperature=1, relative_humidity=2,
   barometric_pressure=3, gas_resistance=4, voltage=5, current=6, iaq=7 } */
static void parse_environment_metrics_body(const uint8_t *msg, size_t len,
                                           MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        switch (field) {
        case 1: /* temperature */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_temperature = fixed32_to_float(meshc_reader_read_fixed32(&r));
            evt->has_tel_temperature = true;
            break;
        case 2: /* relative_humidity */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_humidity = fixed32_to_float(meshc_reader_read_fixed32(&r));
            evt->has_tel_humidity = true;
            break;
        case 3: /* barometric_pressure */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_pressure = fixed32_to_float(meshc_reader_read_fixed32(&r));
            evt->has_tel_pressure = true;
            break;
        case 4: /* gas_resistance */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_gas_resistance = fixed32_to_float(meshc_reader_read_fixed32(&r));
            evt->has_tel_gas_resistance = true;
            break;
        case 5: /* voltage */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_env_voltage = fixed32_to_float(meshc_reader_read_fixed32(&r));
            evt->has_tel_env_voltage = true;
            break;
        case 6: /* current */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_current = fixed32_to_float(meshc_reader_read_fixed32(&r));
            evt->has_tel_current = true;
            break;
        case 7: /* iaq (varint) */
            if (wire != MESHC_WIRE_VARINT) return;
            evt->tel_iaq = (uint32_t)meshc_reader_read_varint(&r);
            evt->has_tel_iaq = true;
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return;
            break;
        }
        if (r.error) return;
    }
}

/* PowerMetrics { ch1_voltage=1, ch1_current=2, ch2_voltage=3, ch2_current=4,
   ch3_voltage=5, ch3_current=6 } (ch4-8 устарели в proto — пропускаются) */
static void parse_power_metrics_body(const uint8_t *msg, size_t len,
                                     MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        float *out = NULL;
        switch (field) {
        case 1: out = &evt->tel_ch1_voltage; break;
        case 2: out = &evt->tel_ch1_current; break;
        case 3: out = &evt->tel_ch2_voltage; break;
        case 4: out = &evt->tel_ch2_current; break;
        case 5: out = &evt->tel_ch3_voltage; break;
        case 6: out = &evt->tel_ch3_current; break;
        default: out = NULL; break;
        }
        if (out != NULL) {
            if (wire != MESHC_WIRE_FIXED32) return;
            *out = fixed32_to_float(meshc_reader_read_fixed32(&r));
        } else if (!meshc_reader_skip_field(&r, wire)) {
            return;
        }
        if (r.error) return;
    }
}

/* Telemetry { time=1(fixed32), device_metrics=2, environment_metrics=3,
   air_quality_metrics=4, power_metrics=5, local_stats=6, health_metrics=7,
   host_metrics=8, traffic_management_stats=9, soil_water_metrics=11 } —
   payload TELEMETRY_APP-пакета. Неизвестные варианты пропускаются. */
static void parse_telemetry_payload(const uint8_t *payload, size_t len,
                                    MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, payload, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        switch (field) {
        case 1: /* time (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return;
            evt->tel_time = meshc_reader_read_fixed32(&r);
            break;
        case 2: { /* device_metrics */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return;
            evt->has_tel_payload = true;
            evt->tel_kind = MESHC_TEL_DEVICE;
            parse_device_metrics_body(p, n, evt);
            break;
        }
        case 3: { /* environment_metrics */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return;
            evt->has_tel_payload = true;
            evt->tel_kind = MESHC_TEL_ENVIRONMENT;
            parse_environment_metrics_body(p, n, evt);
            break;
        }
        case 5: { /* power_metrics */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return;
            evt->has_tel_payload = true;
            evt->tel_kind = MESHC_TEL_POWER;
            evt->has_tel_power = true;
            parse_power_metrics_body(p, n, evt);
            break;
        }
        default:
            if (!meshc_reader_skip_field(&r, wire)) return;
            break;
        }
        if (r.error) return;
    }
}

/* Routing { error_reason=3 } из payload routing-пакета */
static void parse_routing_payload(const uint8_t *payload, size_t len,
                                  MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, payload, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        if (field == 3 && wire == MESHC_WIRE_VARINT) {
            evt->routing_error = (int32_t)meshc_reader_read_varint(&r);
            return;
        }
        if (!meshc_reader_skip_field(&r, wire)) return;
    }
}

/* RouteDiscovery { route=1 (repeated fixed32) } из payload TRACEROUTE_APP.
   Принимает обе wire-формы repeated fixed32: unpacked (по значению на tag —
   nanopb/прошивка) и packed (длина + конкатенация — дефолт proto3,
   SwiftProtobuf). snr_towards/snr_back пропускаем: соглашение о кодировании
   SNR (int32 vs sint32 zigzag) в протоколах описано неоднозначно. */
static void parse_route_discovery(const uint8_t *payload, size_t len,
                                  MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, payload, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return;
        if (field == 1) { /* route */
            if (wire == MESHC_WIRE_FIXED32) {
                uint32_t node = meshc_reader_read_fixed32(&r);
                if (evt->route_count < MESHC_MAX_ROUTE) {
                    evt->route[evt->route_count] = node;
                    evt->route_count++;
                }
            } else if (wire == MESHC_WIRE_LEN) {
                size_t n = 0;
                const uint8_t *p = meshc_reader_read_bytes(&r, &n);
                if (p == NULL) return;
                for (size_t i = 0; i + 4 <= n; i += 4) {
                    uint32_t node;
                    memcpy(&node, p + i, sizeof(node)); /* fixed32 — LE */
                    if (evt->route_count < MESHC_MAX_ROUTE) {
                        evt->route[evt->route_count] = node;
                        evt->route_count++;
                    }
                }
            } else {
                return;
            }
            continue;
        }
        if (!meshc_reader_skip_field(&r, wire)) return;
    }
}

/* MeshPacket.decoded (Data) */
static bool parse_data_msg(const uint8_t *msg, size_t len,
                           MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        switch (field) {
        case 1: /* portnum */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->pkt_portnum = (uint32_t)meshc_reader_read_varint(&r);
            break;
        case 2: { /* payload */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            evt->pkt_payload = p;
            evt->pkt_payload_len = n;
            break;
        }
        case 6: /* request_id (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->pkt_request_id = meshc_reader_read_fixed32(&r);
            break;
        case 3: /* want_response (varint) — для POSITION_APP: true у
                   входящего ping-запроса уровня приёма, false у обычного
                   сообщения геопозиции */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->pkt_want_response = meshc_reader_read_varint(&r) != 0;
            break;
        case 7: /* reply_id (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->pkt_reply_id = meshc_reader_read_fixed32(&r);
            break;
        case 8: /* Data.emoji (tapback-флаг) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->pkt_emoji_flag = meshc_reader_read_fixed32(&r);
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return false;
            break;
        }
        if (r.error) return false;
    }
    if (evt->pkt_portnum == MESHC_PORT_ROUTING) {
        parse_routing_payload(evt->pkt_payload, evt->pkt_payload_len, evt);
    }
    if (evt->pkt_portnum == MESHC_PORT_POSITION_APP) {
        bool hasLat = false, hasLon = false, hasAlt = false;
        int32_t lat = 0, lon = 0, alt = 0;
        parse_position_body(evt->pkt_payload, evt->pkt_payload_len,
                            &hasLat, &lat, &hasLon, &lon, &hasAlt, &alt);
        evt->has_pos_payload = hasLat || hasLon;
        evt->pos_latitude_i = lat;
        evt->pos_longitude_i = lon;
        evt->has_pos_altitude = hasAlt;
        evt->pos_altitude = alt;
    }
    if (evt->pkt_portnum == MESHC_PORT_ADMIN) {
        evt->is_admin_response = true;
    }
    if (evt->pkt_portnum == MESHC_PORT_TELEMETRY) {
        parse_telemetry_payload(evt->pkt_payload, evt->pkt_payload_len, evt);
    }
    if (evt->pkt_portnum == MESHC_PORT_TRACEROUTE) {
        parse_route_discovery(evt->pkt_payload, evt->pkt_payload_len, evt);
        /* Любой TRACEROUTE_APP-пакет — ответ RouteDiscovery; пустой route
           валиден и значит «прямое соединение» (семантика
           meshtastic-python), поэтому не отбрасываем его */
        evt->has_route_discovery = true;
    }
    return true;
}

/* FromRadio.packet (MeshPacket) */
static bool parse_mesh_packet(const uint8_t *msg, size_t len,
                              MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        switch (field) {
        case 1: /* from (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->pkt_from = meshc_reader_read_fixed32(&r);
            break;
        case 2: /* to (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->pkt_to = meshc_reader_read_fixed32(&r);
            break;
        case 3: /* channel */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->pkt_channel = (uint32_t)meshc_reader_read_varint(&r);
            break;
        case 4: { /* decoded (Data) */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            if (!parse_data_msg(p, n, evt)) return false;
            break;
        }
        case 6: /* id (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->pkt_id = meshc_reader_read_fixed32(&r);
            break;
        case 8: /* rx_snr (fixed32 float) — SNR пакета на нашем радио
                   (прошивка заполняет при приёме «для отображения») */
            if (wire != MESHC_WIRE_FIXED32) return false;
            {
                uint32_t bits = meshc_reader_read_fixed32(&r);
                float f;
                memcpy(&f, &bits, sizeof(f));
                evt->pkt_rx_snr = f;
                evt->has_pkt_rx_snr = true;
            }
            break;
        case 12: /* rx_rssi (int32 varint) — RSSI пакета на нашем радио;
                    отрицательные — 64-битное знаковое расширение (proto3
                    int32), 0 — валидное показание (explicit presence) */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->pkt_rx_rssi = (int32_t)meshc_reader_read_varint(&r);
            evt->has_pkt_rx_rssi = true;
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return false;
            break;
        }
        if (r.error) return false;
    }
    return true;
}

/* FromRadio.my_info (MyNodeInfo) */
static bool parse_my_info(const uint8_t *msg, size_t len,
                          MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        if (field == 12 && wire == MESHC_WIRE_LEN) { /* device_id */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            size_t cp = n < sizeof(evt->device_id) ? n : sizeof(evt->device_id);
            if (cp > 0) memcpy(evt->device_id, p, cp);
            evt->device_id_len = cp;
            continue;
        }
        if (wire != MESHC_WIRE_VARINT) {
            if (!meshc_reader_skip_field(&r, wire)) return false;
            continue;
        }
        uint64_t v = meshc_reader_read_varint(&r);
        switch (field) {
        case 1: evt->my_node_num = (uint32_t)v; break;
        case 8: evt->reboot_count = (uint32_t)v; break;
        case 15: evt->nodedb_count = (uint32_t)v; break;
        case 14: evt->firmware_edition = (int32_t)(int64_t)v; break;
        default: break;
        }
        if (r.error) return false;
    }
    return true;
}

/* User { id=1, long_name=2, short_name=3 } */
static bool parse_user(const uint8_t *msg, size_t len,
                       MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        if (wire == MESHC_WIRE_LEN) {
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            switch (field) {
            case 1: copy_str(evt->user_id, sizeof(evt->user_id), p, n); break;
            case 2: copy_str(evt->long_name, sizeof(evt->long_name), p, n); break;
            case 3: copy_str(evt->short_name, sizeof(evt->short_name), p, n); break;
            default: break;
            }
        } else if (wire == MESHC_WIRE_VARINT && (field == 5 || field == 7)) {
            int64_t v = (int64_t)meshc_reader_read_varint(&r);
            if (field == 5) {
                evt->hw_model = (int32_t)v;
            } else {
                evt->role = (int32_t)v;
            }
        } else {
            if (!meshc_reader_skip_field(&r, wire)) return false;
        }
        if (r.error) return false;
    }
    return true;
}

/* FromRadio.node_info (NodeInfo) */
static bool parse_node_info(const uint8_t *msg, size_t len,
                            MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        switch (field) {
        case 1: /* num */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->node_num = (uint32_t)meshc_reader_read_varint(&r);
            break;
        case 2: { /* user */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            if (!parse_user(p, n, evt)) return false;
            break;
        }
        case 3: { /* position */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            evt->has_position = true;
            parse_position_body(p, n,
                                &evt->has_latitude, &evt->latitude_i,
                                &evt->has_longitude, &evt->longitude_i,
                                &evt->has_altitude, &evt->altitude);
            break;
        }
        case 4: /* snr (fixed32 float) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            {
                uint32_t bits = meshc_reader_read_fixed32(&r);
                float f;
                memcpy(&f, &bits, sizeof(f));
                evt->snr = f;
            }
            break;
        case 5: /* last_heard (fixed32) */
            if (wire != MESHC_WIRE_FIXED32) return false;
            evt->last_heard = meshc_reader_read_fixed32(&r);
            break;
        case 7: /* channel */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->node_channel = (uint32_t)meshc_reader_read_varint(&r);
            break;
        case 8: /* via_mqtt */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->via_mqtt = meshc_reader_read_varint(&r) != 0;
            break;
        case 6: { /* device_metrics */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            parse_device_metrics_body(p, n, evt);
            break;
        }
        case 9: /* hops_away */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->node_hops_away = (int32_t)meshc_reader_read_varint(&r);
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return false;
            break;
        }
        if (r.error) return false;
    }
    return true;
}

/* FromRadio.channel (Channel) */
static bool parse_channel(const uint8_t *msg, size_t len,
                          MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        switch (field) {
        case 1: /* index (int32 varint) */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->ch_index = (int32_t)(int64_t)meshc_reader_read_varint(&r);
            break;
        case 2: { /* settings (ChannelSettings) */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            MeshcReader s;
            meshc_reader_init(&s, p, n);
            while (meshc_reader_has_more(&s)) {
                uint32_t sf, sw;
                if (!meshc_reader_read_tag(&s, &sf, &sw)) return false;
                if (sf == 2 && sw == MESHC_WIRE_LEN) { /* psk */
                    size_t pn = 0;
                    const uint8_t *pp = meshc_reader_read_bytes(&s, &pn);
                    if (pp == NULL) return false;
                    size_t cp = pn < sizeof(evt->ch_psk) ? pn : sizeof(evt->ch_psk);
                    if (cp > 0) memcpy(evt->ch_psk, pp, cp);
                    evt->ch_psk_len = cp;
                } else if (sf == 3 && sw == MESHC_WIRE_LEN) { /* name */
                    size_t nn = 0;
                    const uint8_t *np = meshc_reader_read_bytes(&s, &nn);
                    if (np == NULL) return false;
                    copy_str(evt->ch_name, sizeof(evt->ch_name), np, nn);
                } else {
                    if (!meshc_reader_skip_field(&s, sw)) return false;
                }
                if (s.error) return false;
            }
            break;
        }
        case 3: /* role */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->ch_role = (int32_t)meshc_reader_read_varint(&r);
            break;
        default:
            if (!meshc_reader_skip_field(&r, wire)) return false;
            break;
        }
        if (r.error) return false;
    }
    return true;
}

/* FromRadio.config (Config) — секции bluetooth(7), lora(6), position(2).
   Остальные секции пропускаются. */
static bool parse_config(const uint8_t *msg, size_t len,
                         MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    bool sawBluetooth = false, sawLora = false, sawPosition = false;
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        if (wire != MESHC_WIRE_LEN ||
            (field != 7 && field != 6 && field != 2)) {
            if (!meshc_reader_skip_field(&r, wire)) return false;
            continue;
        }
        size_t n = 0;
        const uint8_t *p = meshc_reader_read_bytes(&r, &n);
        if (p == NULL) return false;
        if (field == 7) { /* bluetooth: mode=2, fixed_pin=3 */
            sawBluetooth = true;
            MeshcReader b;
            meshc_reader_init(&b, p, n);
            while (meshc_reader_has_more(&b)) {
                uint32_t bf, bw;
                if (!meshc_reader_read_tag(&b, &bf, &bw)) return false;
                if (bw == MESHC_WIRE_VARINT && (bf == 2 || bf == 3)) {
                    uint64_t v = meshc_reader_read_varint(&b);
                    if (bf == 2) {
                        evt->bluetooth_mode = (int32_t)v;
                    } else {
                        evt->bluetooth_fixed_pin = (uint32_t)v;
                    }
                } else if (!meshc_reader_skip_field(&b, bw)) {
                    return false;
                }
                if (b.error) return false;
            }
        } else if (field == 6) { /* lora: полная секция (copy-modify-send) */
            sawLora = true;
            MeshcReader l;
            meshc_reader_init(&l, p, n);
            while (meshc_reader_has_more(&l)) {
                uint32_t lf, lw;
                if (!meshc_reader_read_tag(&l, &lf, &lw)) return false;
                if (lw == MESHC_WIRE_VARINT) {
                    uint64_t v = meshc_reader_read_varint(&l);
                    switch (lf) {
                    case 1:   evt->lora_use_preset = v != 0; break;             /* use_preset */
                    case 2:   evt->lora_modem_preset = (int32_t)v; break;       /* modem_preset */
                    case 3:   evt->lora_bandwidth = (uint32_t)v; break;         /* bandwidth */
                    case 4:   evt->lora_spread_factor = (uint32_t)v; break;     /* spread_factor */
                    case 5:   evt->lora_coding_rate = (uint32_t)v; break;       /* coding_rate */
                    case 7:   evt->lora_region = (int32_t)v; break;             /* region */
                    case 8:   evt->lora_hop_limit = (uint32_t)v; break;         /* hop_limit */
                    case 9:   evt->lora_tx_enabled = v != 0; break;             /* tx_enabled */
                    case 10:  evt->lora_tx_power = (int32_t)(int64_t)v; break;  /* tx_power */
                    case 11:  evt->lora_channel_num = (uint32_t)v; break;       /* channel_num */
                    case 12:  evt->lora_override_duty_cycle = v != 0; break;
                    case 13:  evt->lora_sx126x_rx_boosted_gain = v != 0; break;
                    case 104: evt->lora_ignore_mqtt = v != 0; break;
                    case 107: evt->lora_serial_hal_only = v != 0; break;
                    case 108: evt->lora_transparent_mode = v != 0; break;
                    case 15:  evt->lora_pa_fan_disabled = v != 0; break;
                    case 103: /* ignore_incoming (repeated) */
                        if (evt->lora_ignore_incoming_count < 4) {
                            evt->lora_ignore_incoming[evt->lora_ignore_incoming_count] = (uint32_t)v;
                            evt->lora_ignore_incoming_count += 1;
                        }
                        break;
                    case 105: evt->lora_config_ok_to_mqtt = v != 0; break;
                    case 106: evt->lora_fem_lna_mode = (uint32_t)v; break;
                    default: break;
                    }
                } else if (lw == MESHC_WIRE_FIXED32 && (lf == 6 || lf == 14)) {
                    uint32_t bits = meshc_reader_read_fixed32(&l);
                    if (lf == 6) {
                        evt->lora_frequency_offset = fixed32_to_float(bits);
                    } else {
                        evt->lora_override_frequency = fixed32_to_float(bits);
                    }
                } else if (!meshc_reader_skip_field(&l, lw)) {
                    return false;
                }
                if (l.error) return false;
            }
        } else { /* position: fixed_position=3 */
            sawPosition = true;
            MeshcReader pos;
            meshc_reader_init(&pos, p, n);
            while (meshc_reader_has_more(&pos)) {
                uint32_t pf, pw;
                if (!meshc_reader_read_tag(&pos, &pf, &pw)) return false;
                if (pw == MESHC_WIRE_VARINT && pf == 3) {
                    evt->position_fixed = (int32_t)meshc_reader_read_varint(&pos);
                } else if (!meshc_reader_skip_field(&pos, pw)) {
                    return false;
                }
                if (pos.error) return false;
            }
        }
        if (r.error) return false;
    }
    /* proto3: поля со значением по умолчанию на проводе не передаются —
       если секция есть, недостающие поля считаем default */
    if (sawBluetooth && evt->bluetooth_mode == -1) evt->bluetooth_mode = 0;
    if (sawBluetooth && evt->bluetooth_fixed_pin == UINT32_MAX) evt->bluetooth_fixed_pin = 0;
    if (sawLora && evt->lora_region == -1) evt->lora_region = 0;
    if (sawLora && evt->lora_modem_preset == -1) evt->lora_modem_preset = 0;
    if (sawLora && evt->lora_hop_limit == UINT32_MAX) evt->lora_hop_limit = 0;
    if (sawPosition && evt->position_fixed == -1) evt->position_fixed = 0;
    return true;
}

/* FromRadio.metadata (DeviceMetadata) — только firmware_version */
static bool parse_metadata(const uint8_t *msg, size_t len,
                           MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        if (field == 1 && wire == MESHC_WIRE_LEN) {
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            copy_str(evt->firmware_version, sizeof(evt->firmware_version), p, n);
        } else {
            if (!meshc_reader_skip_field(&r, wire)) return false;
        }
        if (r.error) return false;
    }
    return true;
}

bool meshc_dec_from_radio(const uint8_t *data, size_t len, MeshcFromRadioEvent *evt) {
    memset(evt, 0, sizeof(*evt));
    evt->type = MESHC_EVT_NONE;
    evt->bluetooth_mode = -1;
    evt->routing_error = -1;
    /* sentinel-значения «поле не передано» (proto3 optional / proto2) */
    evt->firmware_edition = -1;
    evt->node_hops_away = -1;
    evt->battery_level = UINT32_MAX;
    evt->voltage = NAN;
    evt->channel_utilization = NAN;
    evt->air_util_tx = NAN;
    evt->uptime_seconds = UINT32_MAX;
    evt->hw_model = -1;
    evt->role = -1;
    evt->bluetooth_fixed_pin = UINT32_MAX;
    evt->lora_region = -1;
    evt->lora_modem_preset = -1;
    evt->lora_hop_limit = UINT32_MAX;
    evt->position_fixed = -1;
    evt->lora_frequency_offset = NAN;
    evt->lora_override_frequency = NAN;
    /* TELEMETRY_APP — sentinel-значения метрик */
    evt->tel_temperature = NAN;
    evt->tel_humidity = NAN;
    evt->tel_pressure = NAN;
    evt->tel_gas_resistance = NAN;
    evt->tel_env_voltage = NAN;
    evt->tel_current = NAN;
    evt->tel_iaq = UINT32_MAX;
    evt->tel_ch1_voltage = NAN;
    evt->tel_ch1_current = NAN;
    evt->tel_ch2_voltage = NAN;
    evt->tel_ch2_current = NAN;
    evt->tel_ch3_voltage = NAN;
    evt->tel_ch3_current = NAN;

    MeshcReader r;
    meshc_reader_init(&r, data, len);
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;

        bool ok = true;
        switch (field) {
        case 2: { /* packet */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            ok = parse_mesh_packet(p, n, evt);
            evt->type = MESHC_EVT_MESH_PACKET;
            break;
        }
        case 3: { /* my_info */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            ok = parse_my_info(p, n, evt);
            evt->type = MESHC_EVT_MY_INFO;
            break;
        }
        case 4: { /* node_info */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            ok = parse_node_info(p, n, evt);
            evt->type = MESHC_EVT_NODE_INFO;
            break;
        }
        case 5: { /* config */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            ok = parse_config(p, n, evt);
            evt->type = MESHC_EVT_CONFIG;
            break;
        }
        case 7: /* config_complete_id */
            if (wire != MESHC_WIRE_VARINT) return false;
            evt->config_complete_id = (uint32_t)meshc_reader_read_varint(&r);
            evt->type = MESHC_EVT_CONFIG_COMPLETE;
            break;
        case 10: { /* channel */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            ok = parse_channel(p, n, evt);
            evt->type = MESHC_EVT_CHANNEL;
            break;
        }
        case 13: { /* metadata */
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            ok = parse_metadata(p, n, evt);
            evt->type = MESHC_EVT_METADATA;
            break;
        }
        default:
            ok = meshc_reader_skip_field(&r, wire);
            break;
        }
        if (!ok || r.error) return false;
    }
    return !r.error;
}

/* ---- Аксессоры ---- */

static size_t copy_field(const char *src, char *out, size_t cap) {
    /* cap=0: guard обязателен — иначе cap-1 переполняется до SIZE_MAX,
       memcpy уводит всю строку в буфер нулевой ёмкости */
    if (cap == 0 || out == NULL || src == NULL) return 0;
    size_t n = strlen(src);
    if (n > cap - 1) n = cap - 1;
    memcpy(out, src, n);
    out[n] = '\0';
    return n;
}
uint8_t meshc_evt_lora_ignore_incoming(const MeshcFromRadioEvent *evt,
                                       uint32_t *out, uint8_t cap) {
    uint8_t n = evt->lora_ignore_incoming_count < cap ? evt->lora_ignore_incoming_count : cap;
    for (uint8_t i = 0; i < n; i++) out[i] = evt->lora_ignore_incoming[i];
    return n;
}

/* ---- Сериализация события в JSON ( JNI-мост) ---- */
#include <stdarg.h>
#include <stdio.h>

typedef struct {
    char *buf;
    size_t cap;
    size_t pos;
    bool overflow;
} MeshcJson;

static void json_append(MeshcJson *j, const char *fmt, ...) {
    if (j->overflow || j->pos >= j->cap) { j->overflow = true; return; }
    va_list args;
    va_start(args, fmt);
    int n = vsnprintf(j->buf + j->pos, j->cap - j->pos, fmt, args);
    va_end(args);
    if (n < 0 || (size_t)n >= j->cap - j->pos) { j->overflow = true; return; }
    j->pos += (size_t)n;
}

/* JSON-строка с экранированием " \ и управляющих символов; UTF-8 как есть */
static void json_escape_str(MeshcJson *j, const char *s) {
    json_append(j, "\"");
    for (const uint8_t *p = (const uint8_t *)s; *p != 0 && !j->overflow; p++) {
        if (*p == '"' || *p == '\\') {
            json_append(j, "\\%c", (char)*p);
        } else if (*p < 0x20) {
            json_append(j, "\\u%04x", (unsigned)*p);
        } else {
            json_append(j, "%c", (char)*p);
        }
    }
    json_append(j, "\"");
}

static void json_key_str(MeshcJson *j, const char *key, const char *val) {
    json_append(j, ",\"%s\":", key);
    json_escape_str(j, val);
}

static void json_hex(MeshcJson *j, const char *key, const uint8_t *data, size_t len) {
    static const char digits[] = "0123456789abcdef";
    json_append(j, ",\"%s\":\"", key);
    for (size_t i = 0; i < len && !j->overflow; i++) {
        json_append(j, "%c%c", digits[data[i] >> 4], digits[data[i] & 0xFu]);
    }
    json_append(j, "\"");
}

size_t meshc_event_to_json(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    /* cap=0: путь overflow пишет out[0]='\0' — запрещаем буфер нулевой ёмкости */
    if (cap == 0 || out == NULL) return 0;
    MeshcJson j = { .buf = out, .cap = cap, .pos = 0, .overflow = false };
    json_append(&j, "{");
    json_append(&j, "\"type\":%d", (int)evt->type);
    switch (evt->type) {
    case MESHC_EVT_MY_INFO:
        json_append(&j, ",\"my_node_num\":%u", evt->my_node_num);
        json_append(&j, ",\"reboot_count\":%u", evt->reboot_count);
        json_append(&j, ",\"nodedb_count\":%u", evt->nodedb_count);
        if (evt->device_id_len > 0) {
            json_hex(&j, "device_id", evt->device_id, evt->device_id_len);
        }
        if (evt->firmware_edition >= 0) {
            json_append(&j, ",\"firmware_edition\":%d", evt->firmware_edition);
        }
        break;
    case MESHC_EVT_NODE_INFO:
        json_append(&j, ",\"node_num\":%u", evt->node_num);
        json_key_str(&j, "long_name", evt->long_name);
        json_key_str(&j, "short_name", evt->short_name);
        json_key_str(&j, "user_id", evt->user_id);
        if (evt->node_channel > 0) json_append(&j, ",\"channel\":%u", evt->node_channel);
        if (evt->snr != 0.0f) json_append(&j, ",\"snr\":%.2f", evt->snr);
        if (evt->last_heard > 0) json_append(&j, ",\"last_heard\":%u", evt->last_heard);
        if (evt->node_hops_away >= 0) {
            json_append(&j, ",\"hops_away\":%d", evt->node_hops_away);
        }
        json_append(&j, ",\"via_mqtt\":%s", evt->via_mqtt ? "true" : "false");
        if (evt->has_position) {
            if (evt->has_latitude) json_append(&j, ",\"latitude_i\":%d", evt->latitude_i);
            if (evt->has_longitude) json_append(&j, ",\"longitude_i\":%d", evt->longitude_i);
            if (evt->has_altitude) json_append(&j, ",\"altitude\":%d", evt->altitude);
        }
        if (evt->has_device_metrics) {
            if (evt->battery_level != UINT32_MAX) {
                json_append(&j, ",\"battery_level\":%u", evt->battery_level);
            }
            if (!isnan(evt->voltage)) json_append(&j, ",\"voltage\":%.3f", evt->voltage);
            if (!isnan(evt->channel_utilization)) {
                json_append(&j, ",\"channel_utilization\":%.3f", evt->channel_utilization);
            }
            if (!isnan(evt->air_util_tx)) json_append(&j, ",\"air_util_tx\":%.3f", evt->air_util_tx);
            if (evt->has_uptime_seconds) {
                json_append(&j, ",\"uptime_seconds\":%u", evt->uptime_seconds);
            }
        }
        if (evt->hw_model >= 0) json_append(&j, ",\"hw_model\":%d", evt->hw_model);
        if (evt->role >= 0) json_append(&j, ",\"role\":%d", evt->role);
        break;
    case MESHC_EVT_CHANNEL:
        json_append(&j, ",\"ch_index\":%u", evt->ch_index);
        json_append(&j, ",\"ch_role\":%u", evt->ch_role);
        json_key_str(&j, "ch_name", evt->ch_name);
        if (evt->ch_psk_len > 0) json_hex(&j, "ch_psk", evt->ch_psk, evt->ch_psk_len);
        break;
    case MESHC_EVT_CONFIG_COMPLETE:
        json_append(&j, ",\"config_complete_id\":%u", evt->config_complete_id);
        break;
    case MESHC_EVT_CONFIG:
        if (evt->bluetooth_mode >= 0) {
            json_append(&j, ",\"bluetooth_mode\":%d", evt->bluetooth_mode);
            if (evt->bluetooth_fixed_pin != UINT32_MAX) {
                json_append(&j, ",\"bluetooth_fixed_pin\":%u", evt->bluetooth_fixed_pin);
            }
        }
        if (evt->lora_region >= 0) json_append(&j, ",\"lora_region\":%d", evt->lora_region);
        if (evt->lora_modem_preset >= 0) {
            json_append(&j, ",\"lora_modem_preset\":%d", evt->lora_modem_preset);
        }
        if (evt->lora_hop_limit != UINT32_MAX) {
            json_append(&j, ",\"lora_hop_limit\":%u", evt->lora_hop_limit);
        }
        if (evt->lora_use_preset) json_append(&j, ",\"lora_use_preset\":true");
        if (evt->lora_bandwidth != 0) json_append(&j, ",\"lora_bandwidth\":%u", evt->lora_bandwidth);
        if (evt->lora_spread_factor != 0) json_append(&j, ",\"lora_spread_factor\":%u", evt->lora_spread_factor);
        if (evt->lora_coding_rate != 0) json_append(&j, ",\"lora_coding_rate\":%u", evt->lora_coding_rate);
        if (!isnan(evt->lora_frequency_offset) && evt->lora_frequency_offset != 0.0f) {
            json_append(&j, ",\"lora_frequency_offset\":%.3f", evt->lora_frequency_offset);
        }
        if (evt->lora_tx_enabled) json_append(&j, ",\"lora_tx_enabled\":true");
        if (evt->lora_tx_power != 0) json_append(&j, ",\"lora_tx_power\":%d", evt->lora_tx_power);
        if (evt->lora_channel_num != 0) json_append(&j, ",\"lora_channel_num\":%u", evt->lora_channel_num);
        if (evt->lora_override_duty_cycle) json_append(&j, ",\"lora_override_duty_cycle\":true");
        if (evt->lora_sx126x_rx_boosted_gain) {
            json_append(&j, ",\"lora_sx126x_rx_boosted_gain\":true");
        }
        if (evt->lora_pa_fan_disabled) json_append(&j, ",\"lora_pa_fan_disabled\":true");
        if (evt->lora_ignore_incoming_count > 0) {
            json_append(&j, ",\"lora_ignore_incoming\":[");
            for (uint8_t i = 0; i < evt->lora_ignore_incoming_count && !j.overflow; i++) {
                if (i > 0) json_append(&j, ",");
                json_append(&j, "%u", evt->lora_ignore_incoming[i]);
            }
            json_append(&j, "]");
        }
        if (evt->lora_ignore_mqtt) json_append(&j, ",\"lora_ignore_mqtt\":true");
        if (evt->lora_config_ok_to_mqtt) json_append(&j, ",\"lora_config_ok_to_mqtt\":true");
        if (evt->lora_fem_lna_mode != 0) json_append(&j, ",\"lora_fem_lna_mode\":%u", evt->lora_fem_lna_mode);
        if (evt->lora_serial_hal_only) json_append(&j, ",\"lora_serial_hal_only\":true");
        if (evt->lora_transparent_mode) json_append(&j, ",\"lora_transparent_mode\":true");
        if (evt->position_fixed >= 0) json_append(&j, ",\"position_fixed\":%d", evt->position_fixed);
        break;
    case MESHC_EVT_METADATA:
        json_key_str(&j, "firmware_version", evt->firmware_version);
        break;
    case MESHC_EVT_MESH_PACKET:
        json_append(&j, ",\"pkt_from\":%u", evt->pkt_from);
        json_append(&j, ",\"pkt_to\":%u", evt->pkt_to);
        json_append(&j, ",\"pkt_channel\":%u", evt->pkt_channel);
        json_append(&j, ",\"pkt_id\":%u", evt->pkt_id);
        json_append(&j, ",\"pkt_portnum\":%u", evt->pkt_portnum);
        if (evt->pkt_payload != NULL && evt->pkt_payload_len > 0) {
            json_hex(&j, "pkt_payload", evt->pkt_payload, evt->pkt_payload_len);
        }
        if (evt->pkt_request_id != 0) json_append(&j, ",\"pkt_request_id\":%u", evt->pkt_request_id);
        if (evt->pkt_reply_id != 0) json_append(&j, ",\"pkt_reply_id\":%u", evt->pkt_reply_id);
        if (evt->pkt_emoji_flag != 0) json_append(&j, ",\"pkt_emoji_flag\":%u", evt->pkt_emoji_flag);
        if (evt->pkt_want_response) json_append(&j, ",\"pkt_want_response\":true");
        if (evt->routing_error >= 0) json_append(&j, ",\"routing_error\":%d", evt->routing_error);
        if (evt->has_pkt_rx_snr) json_append(&j, ",\"pkt_rx_snr\":%.2f", evt->pkt_rx_snr);
        if (evt->has_pkt_rx_rssi) json_append(&j, ",\"pkt_rx_rssi\":%d", evt->pkt_rx_rssi);
        if (evt->is_admin_response) json_append(&j, ",\"is_admin_response\":true");
        if (evt->has_pos_payload) {
            json_append(&j, ",\"pos_latitude_i\":%d", evt->pos_latitude_i);
            json_append(&j, ",\"pos_longitude_i\":%d", evt->pos_longitude_i);
            if (evt->has_pos_altitude) json_append(&j, ",\"pos_altitude\":%d", evt->pos_altitude);
        }
        if (evt->has_tel_payload) {
            json_append(&j, ",\"tel_kind\":%d", evt->tel_kind);
            if (evt->tel_time > 0) json_append(&j, ",\"tel_time\":%u", evt->tel_time);
            if (evt->tel_kind == MESHC_TEL_DEVICE && evt->has_device_metrics) {
                if (evt->battery_level != UINT32_MAX) {
                    json_append(&j, ",\"battery_level\":%u", evt->battery_level);
                }
                if (!isnan(evt->voltage)) json_append(&j, ",\"voltage\":%.3f", evt->voltage);
                if (!isnan(evt->channel_utilization)) {
                    json_append(&j, ",\"channel_utilization\":%.3f", evt->channel_utilization);
                }
                if (!isnan(evt->air_util_tx)) {
                    json_append(&j, ",\"air_util_tx\":%.3f", evt->air_util_tx);
                }
            }
            if (evt->has_uptime_seconds) {
                json_append(&j, ",\"uptime_seconds\":%u", evt->uptime_seconds);
            }
            if (evt->tel_kind == MESHC_TEL_ENVIRONMENT) {
                if (evt->has_tel_temperature) {
                    json_append(&j, ",\"tel_temperature\":%.3f", evt->tel_temperature);
                }
                if (evt->has_tel_humidity) {
                    json_append(&j, ",\"tel_humidity\":%.3f", evt->tel_humidity);
                }
                if (evt->has_tel_pressure) {
                    json_append(&j, ",\"tel_pressure\":%.3f", evt->tel_pressure);
                }
                if (evt->has_tel_gas_resistance) {
                    json_append(&j, ",\"tel_gas_resistance\":%.3f", evt->tel_gas_resistance);
                }
                if (evt->has_tel_env_voltage) {
                    json_append(&j, ",\"tel_env_voltage\":%.3f", evt->tel_env_voltage);
                }
                if (evt->has_tel_current) {
                    json_append(&j, ",\"tel_current\":%.3f", evt->tel_current);
                }
                if (evt->has_tel_iaq) {
                    json_append(&j, ",\"tel_iaq\":%u", evt->tel_iaq);
                }
            }
            if (evt->has_tel_power) {
                if (!isnan(evt->tel_ch1_voltage)) {
                    json_append(&j, ",\"tel_ch1_voltage\":%.3f", evt->tel_ch1_voltage);
                }
                if (!isnan(evt->tel_ch1_current)) {
                    json_append(&j, ",\"tel_ch1_current\":%.3f", evt->tel_ch1_current);
                }
                if (!isnan(evt->tel_ch2_voltage)) {
                    json_append(&j, ",\"tel_ch2_voltage\":%.3f", evt->tel_ch2_voltage);
                }
                if (!isnan(evt->tel_ch2_current)) {
                    json_append(&j, ",\"tel_ch2_current\":%.3f", evt->tel_ch2_current);
                }
                if (!isnan(evt->tel_ch3_voltage)) {
                    json_append(&j, ",\"tel_ch3_voltage\":%.3f", evt->tel_ch3_voltage);
                }
                if (!isnan(evt->tel_ch3_current)) {
                    json_append(&j, ",\"tel_ch3_current\":%.3f", evt->tel_ch3_current);
                }
            }
        }
        if (evt->has_route_discovery) {
            json_append(&j, ",\"route_discovery\":[");
            for (uint8_t i = 0; i < evt->route_count && !j.overflow; i++) {
                if (i > 0) json_append(&j, ",");
                json_append(&j, "%u", evt->route[i]);
            }
            json_append(&j, "]");
        }
        break;
    default:
        break; /* NONE и прочие — только type */
    }
    json_append(&j, "}");
    if (j.overflow) {
        out[0] = '\0';
        return 0;
    }
    out[j.pos] = '\0';
    return j.pos;
}

size_t meshc_evt_long_name(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    return copy_field(evt->long_name, out, cap);
}
size_t meshc_evt_short_name(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    return copy_field(evt->short_name, out, cap);
}
size_t meshc_evt_user_id(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    return copy_field(evt->user_id, out, cap);
}
size_t meshc_evt_channel_name(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    return copy_field(evt->ch_name, out, cap);
}
size_t meshc_evt_firmware_version(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    return copy_field(evt->firmware_version, out, cap);
}
size_t meshc_evt_psk(const MeshcFromRadioEvent *evt, uint8_t *out, size_t cap) {
    size_t n = evt->ch_psk_len < cap ? evt->ch_psk_len : cap;
    if (n > 0) memcpy(out, evt->ch_psk, n);
    return n;
}
size_t meshc_evt_device_id_hex(const MeshcFromRadioEvent *evt, char *out, size_t cap) {
    /* cap=0: иначе out[0]='\0' — запись в буфер нулевой ёмкости */
    if (cap == 0 || out == NULL) return 0;
    static const char digits[] = "0123456789abcdef";
    size_t n = 0;
    for (size_t i = 0; i < evt->device_id_len; i++) {
        if (n + 3 > cap) break; /* 2 hex-символа + NUL */
        out[n++] = digits[evt->device_id[i] >> 4];
        out[n++] = digits[evt->device_id[i] & 0xFu];
    }
    out[n] = '\0';
    return n;
}
