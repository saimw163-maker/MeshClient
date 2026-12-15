/*
 * mesh_codec.c — кодек подмножества Meshtastic поверх mesh_proto.
 *
 * Номера полей соответствуют meshtastic/protobufs (firmware 2.7):
 *   ToRadio:      packet=1, want_config_id=3
 *   MeshPacket:   from=1(f32), to=2(f32), channel=3, decoded=4, id=6(f32),
 *                 hop_limit=9, want_ack=10, priority=11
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

/* ============================ Encode ============================ */

/* Data { portnum, payload, want_response, request_id } */
static size_t enc_data(uint8_t *buf, size_t cap, uint32_t portnum,
                       const uint8_t *payload, size_t payload_len,
                       bool want_response, uint32_t request_id,
                       bool has_request_id,
                       uint32_t reply_id, bool has_reply_id) {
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
                               msg->reply_id, msg->has_reply_id);
    if (data_len == 0 && msg->text_len > 0) return 0;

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
                                   0, false);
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

/* ============================ Decode ============================ */

static void copy_str(char *dst, size_t dst_cap, const uint8_t *src, size_t src_len) {
    size_t n = src_len < dst_cap - 1 ? src_len : dst_cap - 1;
    if (n > 0 && src != NULL) memcpy(dst, src, n);
    dst[n] = '\0';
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
        default:
            if (!meshc_reader_skip_field(&r, wire)) return false;
            break;
        }
        if (r.error) return false;
    }
    if (evt->pkt_portnum == MESHC_PORT_ROUTING) {
        parse_routing_payload(evt->pkt_payload, evt->pkt_payload_len, evt);
    }
    if (evt->pkt_portnum == MESHC_PORT_ADMIN) {
        evt->is_admin_response = true;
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
        if (wire != MESHC_WIRE_VARINT) {
            if (!meshc_reader_skip_field(&r, wire)) return false;
            continue;
        }
        uint64_t v = meshc_reader_read_varint(&r);
        switch (field) {
        case 1: evt->my_node_num = (uint32_t)v; break;
        case 8: evt->reboot_count = (uint32_t)v; break;
        case 15: evt->nodedb_count = (uint32_t)v; break;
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

/* FromRadio.config (Config) — только bluetooth.mode */
static bool parse_config(const uint8_t *msg, size_t len,
                         MeshcFromRadioEvent *evt) {
    MeshcReader r;
    meshc_reader_init(&r, msg, len);
    bool sawBluetooth = false;
    while (meshc_reader_has_more(&r)) {
        uint32_t field, wire;
        if (!meshc_reader_read_tag(&r, &field, &wire)) return false;
        if (field == 7 && wire == MESHC_WIRE_LEN) { /* bluetooth */
            sawBluetooth = true;
            size_t n = 0;
            const uint8_t *p = meshc_reader_read_bytes(&r, &n);
            if (p == NULL) return false;
            MeshcReader b;
            meshc_reader_init(&b, p, n);
            while (meshc_reader_has_more(&b)) {
                uint32_t bf, bw;
                if (!meshc_reader_read_tag(&b, &bf, &bw)) return false;
                if (bf == 2 && bw == MESHC_WIRE_VARINT) { /* mode */
                    evt->bluetooth_mode = (int32_t)meshc_reader_read_varint(&b);
                } else {
                    if (!meshc_reader_skip_field(&b, bw)) return false;
                }
                if (b.error) return false;
            }
        } else {
            if (!meshc_reader_skip_field(&r, wire)) return false;
        }
        if (r.error) return false;
    }
    /* proto3: mode=0 (randomPin) на проводе не передаётся —
       если подсообщество bluetooth есть, считаем mode=default(0) */
    if (sawBluetooth && evt->bluetooth_mode == -1) {
        evt->bluetooth_mode = 0;
    }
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
    size_t n = strlen(src);
    if (n > cap - 1) n = cap - 1;
    memcpy(out, src, n);
    out[n] = '\0';
    return n;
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
