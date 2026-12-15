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
#define MESHC_PORT_POSITION_APP 3u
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
    uint32_t emoji_flag;  /* Data.emoji: 1 = tapback-реакция (payload — эмодзи) */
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

/* Типы событий FromRadio. Именно #define, а не C-enum: Swift-импортёр
   импортирует этот C-enum как __C-структуру без именованных кейсов. */
#define MESHC_EVT_NONE 0
#define MESHC_EVT_MY_INFO 1
#define MESHC_EVT_NODE_INFO 2
#define MESHC_EVT_CHANNEL 3
#define MESHC_EVT_CONFIG_COMPLETE 4
#define MESHC_EVT_CONFIG 5           /* bluetooth/lora/position секции */
#define MESHC_EVT_METADATA 6         /* firmware_version */
#define MESHC_EVT_MESH_PACKET 7

typedef struct {
    int32_t type;            /* MESHC_EVT_* */

    /* my_info */
    uint32_t my_node_num;
    uint32_t reboot_count;
    uint32_t nodedb_count;
    uint8_t device_id[16];      /* MyNodeInfo.device_id */
    size_t device_id_len;
    int32_t firmware_edition;   /* -1 = не передано */

    /* node_info */
    uint32_t node_num;
    char long_name[64];
    char short_name[16];
    char user_id[40];
    uint32_t node_channel;
    uint32_t last_heard;
    float snr;
    bool via_mqtt;
    int32_t node_hops_away;     /* -1 = не передано */
    bool has_position;
    bool has_latitude;
    bool has_longitude;
    bool has_altitude;
    int32_t latitude_i;         /* широта, единицы 1e-7 градуса */
    int32_t longitude_i;        /* долгота, единицы 1e-7 градуса */
    int32_t altitude;
    bool has_device_metrics;
    uint32_t battery_level;     /* UINT32_MAX = не передано */
    float voltage;              /* NaN = не передано */
    float channel_utilization;  /* NaN = не передано */
    float air_util_tx;          /* NaN = не передано */
    int32_t hw_model;           /* -1 = не передано */
    int32_t role;               /* -1 = не передано */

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
    uint32_t bluetooth_fixed_pin; /* UINT32_MAX = не передан */
    int32_t lora_region;         /* -1 = не передано */
    int32_t lora_modem_preset;   /* -1 = не передано */
    uint32_t lora_hop_limit;     /* UINT32_MAX = не передано */
    int32_t position_fixed;      /* -1 = не передано */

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
    uint32_t pkt_reply_id;       /* Data.reply_id (0 = обычный пакет) */
    uint32_t pkt_emoji_flag;     /* Data.emoji (0 = обычный текст, !=0 — реакция) */
    int32_t routing_error;      /* -1 если не routing-пакет */
    bool is_admin_response;     /* portnum == ADMIN_APP */

    /* POSITION_APP payload (когда pkt_portnum == 3) */
    bool has_pos_payload;
    int32_t pos_latitude_i;
    int32_t pos_longitude_i;
    int32_t pos_altitude;
    bool has_pos_altitude;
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
/* device_id своей ноды в hex (строчными, без префикса); возвращает длину. */
size_t meshc_evt_device_id_hex(const MeshcFromRadioEvent *evt, char *out, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* MESHC_CODEC_H */
