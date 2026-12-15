/*
 * mesh_codec.h — кодек подмножества протокола Meshtastic поверх mesh_proto.h.
 *
 * Кодирование: ToRadio (want_config_id, text message, admin set_channel).
 * декодирование: FromRadio → структура события MeshcFromRadioEvent.
 *
 * Все строки — UTF-8 в виде (const uint8_t*, len).
 */
#ifndef MESHC_CODEC_H
#define MESHC_CODEC_H

#include "mesh_proto.h"

#ifdef __cplusplus
extern "C" {
#endif

#define MESHC_MAX_MSG_LEN 1024

/* PortNum */
#define MESHC_PORT_TEXT_MESSAGE 1u
#define MESHC_PORT_ROUTING 5u
#define MESHC_PORT_ADMIN 6u

/* Broadcast-адрес MeshPacket.to */
#define MESHC_BROADCAST_ADDR 0xFFFFFFFFu

/* ---- Кодирование ---- */

/* ToRadio { want_config_id = id }. Возвращает длину или 0 (ошибка/переполнение). */
size_t meshc_enc_want_config_id(uint8_t *buf, size_t cap, uint32_t config_id);

typedef struct {
    uint32_t packet_id;   /* id пакета (для корреляции ACK/NAK) */
    uint32_t to;          /* номер ноды или MESHC_BROADCAST_ADDR */
    uint32_t channel;     /* индекс канала */
    const uint8_t *text;  /* UTF-8 payload */
    size_t text_len;
    bool want_ack;
    uint32_t hop_limit;
    uint32_t reply_id;    /* id сообщения, на которое отвечает (0 = нет) */
    bool has_reply_id;
} MeshcTextMessage;

/* ToRadio { packet: MeshPacket { decoded: Data { TEXT_MESSAGE_APP, text } } } */
size_t meshc_enc_text_message(uint8_t *buf, size_t cap, const MeshcTextMessage *msg);

typedef struct {
    uint32_t packet_id;   /* id MeshPacket для корреляции NAK */
    int32_t index;        /* индекс канала (0..7) */
    const uint8_t *name;  /* UTF-8 имя канала */
    size_t name_len;
    const uint8_t *psk;   /* ключ (0, 1, 16 или 32 байта; NULL при len=0) */
    size_t psk_len;
    int32_t role;         /* 0=disabled, 1=primary, 2=secondary */
} MeshcAdminChannel;

/* ToRadio { packet: MeshPacket { to=my_node_num,
 *    decoded: Data { ADMIN_APP, AdminMessage { set_channel = ch } } } } */
size_t meshc_enc_admin_set_channel(uint8_t *buf, size_t cap,
                                   uint32_t my_node_num,
                                   const MeshcAdminChannel *ch);

/* ---- Декодирование FromRadio ---- */

typedef enum {
    MESHC_EVT_NONE = 0,
    MESHC_EVT_MY_INFO,
    MESHC_EVT_NODE_INFO,
    MESHC_EVT_CHANNEL,
    MESHC_EVT_CONFIG_COMPLETE,
    MESHC_EVT_CONFIG,       /* bluetooth_mode */
    MESHC_EVT_METADATA,     /* firmware_version */
    MESHC_EVT_MESH_PACKET
} MeshcEventType;

typedef struct {
    MeshcEventType type;

    /* my_info */
    uint32_t my_node_num;
    uint32_t reboot_count;
    uint32_t nodedb_count;

    /* node_info */
    uint32_t node_num;
    char long_name[64];
    char short_name[16];
    char user_id[40];
    uint32_t node_channel;
    uint32_t last_heard;
    float snr;
    bool via_mqtt;

    /* channel */
    int32_t ch_index;
    int32_t ch_role;
    char ch_name[48];
    uint8_t ch_psk[32];
    size_t ch_psk_len;

    /* config_complete */
    uint32_t config_complete_id;

    /* config */
    int32_t bluetooth_mode; /* -1 если не задан */

    /* metadata */
    char firmware_version[32];

    /* mesh packet */
    uint32_t pkt_id;
    uint32_t pkt_from;
    uint32_t pkt_to;
    uint32_t pkt_channel;
    uint32_t pkt_portnum;
    const uint8_t *pkt_payload; /* zero-copy: указывает во входной буфер */
    size_t pkt_payload_len;
    uint32_t pkt_request_id;
    int32_t routing_error;      /* -1 если не routing-пакет */
    bool is_admin_response;     /* portnum == ADMIN_APP */
} MeshcFromRadioEvent;

/* Разбирает FromRadio. false — ошибка разбора.
   pkt_payload/строковые поля события могут указывать во входной буфер. */
bool meshc_dec_from_radio(const uint8_t *data, size_t len, MeshcFromRadioEvent *evt);

/* ---- Аксессоры строковых полей события (для языков без работы с C-массивами) ----
   Копируют в out не более cap-1 байт + NUL; возвращают длину строки. */
size_t meshc_evt_long_name(const MeshcFromRadioEvent *evt, char *out, size_t cap);
size_t meshc_evt_short_name(const MeshcFromRadioEvent *evt, char *out, size_t cap);
size_t meshc_evt_user_id(const MeshcFromRadioEvent *evt, char *out, size_t cap);
size_t meshc_evt_channel_name(const MeshcFromRadioEvent *evt, char *out, size_t cap);
size_t meshc_evt_firmware_version(const MeshcFromRadioEvent *evt, char *out, size_t cap);
/* Копирует PSK без NUL; возвращает число скопированных байт. */
size_t meshc_evt_psk(const MeshcFromRadioEvent *evt, uint8_t *out, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* MESHC_CODEC_H */
