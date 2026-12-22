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
#define MESHC_PORT_NODEINFO 4u
#define MESHC_PORT_POSITION_APP 3u
#define MESHC_PORT_ROUTING 5u
#define MESHC_PORT_ADMIN 6u
#define MESHC_PORT_TELEMETRY 67u
#define MESHC_PORT_TRACEROUTE 70u

/* Максимум нод в RouteDiscovery.route (hop limit mesh ≤ 7 + респондент) */
#define MESHC_MAX_ROUTE 8

/* Варианты Telemetry.variant (telemetry.proto) — для pkt_portnum == 67.
   Номера — поля oneof самого Telemetry (device_metrics=2,
   environment_metrics=3, power_metrics=5; air_quality/local_stats/health/…
   не декодируются). */
#define MESHC_TEL_DEVICE 1
#define MESHC_TEL_ENVIRONMENT 2
#define MESHC_TEL_POWER 3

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

/* ---- Admin-кодирование (этап 2 Android-порта: без protobuf в клиенте) ----
   Все функции возвращают готовые ToRadio-байты (полный пакет), либо 0 при
   ошибке. packet_id задаёт вызывающий (корреляция ACK/NAK), my_node_num —
   адресат (локальная нода, from==0 — доверенный локальный admin). */

/* AdminMessage{set_owner=32}: User { id=1, long_name=2, short_name=3 } */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    const char *user_id;    size_t user_id_len;
    const char *long_name;  size_t long_name_len;
    const char *short_name; size_t short_name_len;
} MeshcAdminOwner;
size_t meshc_enc_admin_set_owner(uint8_t *buf, size_t cap, const MeshcAdminOwner *o);

/* AdminMessage{set_config=34}: Config{bluetooth=7}:
   BluetoothConfig { enabled=1, mode=2, fixed_pin=3 } */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    bool enabled;
    uint32_t mode;      /* PairingMode: 0=random, 1=fixed, 2=no-pin */
    uint32_t fixed_pin;
} MeshcAdminBluetooth;
size_t meshc_enc_admin_set_bluetooth(uint8_t *buf, size_t cap, const MeshcAdminBluetooth *bt);

/* AdminMessage{set_config=34}: Config{lora=6}: полная LoRa-секция.
   Поля пишутся только при ненулевых значениях (proto3 default omission) —
   семантика «полной копии секции» как при copy-modify-send в SwiftProtobuf. */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    bool use_preset;
    uint32_t modem_preset;
    uint32_t bandwidth;
    uint32_t spread_factor;
    uint32_t coding_rate;
    float frequency_offset;
    uint32_t region;
    uint32_t hop_limit;
    bool tx_enabled;
    int32_t tx_power;
    uint32_t channel_num;
    bool override_duty_cycle;
    bool sx126x_rx_boosted_gain;
    float override_frequency;
    bool ignore_mqtt;
    bool serial_hal_only;
    bool transparent_mode;
    bool pa_fan_disabled;
    uint32_t fem_lna_mode;
    const uint32_t *ignore_incoming; /* ≤4 элементов, может быть NULL */
    uint8_t ignore_incoming_count;
    bool config_ok_to_mqtt;
} MeshcAdminLora;
size_t meshc_enc_admin_set_lora(uint8_t *buf, size_t cap, const MeshcAdminLora *lora);

/* AdminMessage{set_fixed_position=41}: Position { latitude_i=1 sfixed32,
   longitude_i=2 sfixed32, altitude=3 int32, time=4 fixed32 } */
size_t meshc_enc_admin_set_fixed_position(uint8_t *buf, size_t cap,
                                          uint32_t packet_id, uint32_t my_node_num,
                                          int32_t lat_i, int32_t lon_i,
                                          bool has_alt, int32_t alt,
                                          uint32_t time);

/* AdminMessage{remove_fixed_position=42}: true */
size_t meshc_enc_admin_remove_fixed_position(uint8_t *buf, size_t cap,
                                             uint32_t packet_id, uint32_t my_node_num);

/* ---- Управление нодами (admin-операции над нодами nodedb) ----
   Все — AdminMessage{field: uint32 node_num} своей ноде (локальный admin,
   from==0). Номера полей — admin.proto:
   remove_by_nodenum=38 (удалить ноду из nodedb рации),
   set/remove_favorite_node=39/40 (избранная нода),
   set/remove_ignored_node=47/48 (рация игнорирует пакеты ноды),
   toggle_muted_node=49 (переключить mute-уведомления ноды). */
size_t meshc_enc_admin_remove_by_nodenum(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t node_num);
size_t meshc_enc_admin_set_favorite_node(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t node_num);
size_t meshc_enc_admin_remove_favorite_node(uint8_t *buf, size_t cap,
                                            uint32_t packet_id, uint32_t my_node_num,
                                            uint32_t node_num);
size_t meshc_enc_admin_set_ignored_node(uint8_t *buf, size_t cap,
                                        uint32_t packet_id, uint32_t my_node_num,
                                        uint32_t node_num);
size_t meshc_enc_admin_remove_ignored_node(uint8_t *buf, size_t cap,
                                           uint32_t packet_id, uint32_t my_node_num,
                                           uint32_t node_num);
size_t meshc_enc_admin_toggle_muted_node(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t node_num);

/* ---- Traceroute (TRACEROUTE_APP, portnum 70) ----
   Запрос: Data{portnum=TRACEROUTE_APP, want_response=true}, payload пуст
   (пустой RouteDiscovery); MeshPacket.want_ack=true — прошивка копирует
   его в ответ RouteDiscovery (setReplyTo), поэтому ответ идёт с
   ретрансляциями и доходит в загруженной сети. Ответ — TRACEROUTE_APP-
   пакет с payload RouteDiscovery{route: repeated fixed32} от ноды-
   получателя. hop_limit=0 — пропустить поле (прошивка берёт дефолт,
   ≤7 хопов). */
size_t meshc_enc_traceroute_request(uint8_t *buf, size_t cap,
                                    uint32_t packet_id, uint32_t to,
                                    uint32_t channel, uint32_t hop_limit);

/* ---- Геопозиция (POSITION_APP, portnum 3) ----
   Сообщение «getLocation»: Data{portnum=POSITION_APP,
   payload=Position{latitude_i=1 sfixed32, longitude_i=2 sfixed32,
   altitude=3 int32, time=4 fixed32 (epoch-секунды)}} — протокольно-родной
   формат: остальные клиенты Meshtastic распознают пакет как позицию.
   to = номер ноды (личное сообщение; want_ack для статуса доставки)
   или MESHC_BROADCAST_ADDR (канал; want_ack=false — broadcast не
   подтверждают, паритет с текстовыми сообщениями канала). */
typedef struct {
    uint32_t packet_id;   /* id пакета (корреляция ACK/NAK) */
    uint32_t to;          /* номер ноды или MESHC_BROADCAST_ADDR */
    uint32_t channel;     /* индекс канала */
    int32_t latitude_i;   /* широта, единицы 1e-7 градуса */
    int32_t longitude_i;  /* долгота, единицы 1e-7 градуса */
    bool has_altitude;
    int32_t altitude;     /* высота, метры */
    uint32_t time;        /* время, epoch-секунды (0 = поле опускается) */
    bool want_ack;
    /* Data.want_response: «если получена позиция — верни свою позицию
       одноадресно» (семантика mesh.proto Data.want_response). Используется
       запросом уровня приёма («ping»): ответ ноды (позиция и/или ACK)
       возвращается с rx_snr/rx_rssi, которые наше радио измеряет при
       приёме (см. MeshPacket.rx_snr/rx_rssi ниже). */
    bool want_response;
    uint32_t hop_limit;
} MeshcPositionMessage;

/* ToRadio { packet: MeshPacket { decoded: Data { POSITION_APP, Position } } } */
size_t meshc_enc_position_message(uint8_t *buf, size_t cap, const MeshcPositionMessage *msg);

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
    bool has_uptime_seconds;    /* DeviceMetrics.uptime_seconds */
    uint32_t uptime_seconds;    /* UINT32_MAX = не передано */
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
    /* config lora — полная секция (для copy-modify-send set_config) */
    bool lora_use_preset;
    uint32_t lora_bandwidth;
    uint32_t lora_spread_factor;
    uint32_t lora_coding_rate;
    float lora_frequency_offset;   /* NaN = не передано */
    bool lora_tx_enabled;
    int32_t lora_tx_power;
    uint32_t lora_channel_num;
    bool lora_override_duty_cycle;
    bool lora_sx126x_rx_boosted_gain;
    float lora_override_frequency; /* NaN = не передано */
    bool lora_ignore_mqtt;
    bool lora_serial_hal_only;
    bool lora_transparent_mode;
    bool lora_pa_fan_disabled;
    uint32_t lora_fem_lna_mode;
    uint32_t lora_ignore_incoming[4];
    uint8_t lora_ignore_incoming_count;
    bool lora_config_ok_to_mqtt;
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
    /* Data.want_response (только true, если поле передано и != 0): для
       POSITION_APP отличает входящий ping-запрос уровня приёма (запрос
       «верни свою позицию одноадресно») от обычного сообщения геопозиции
       (у него want_response=false — см. meshc_enc_position_message). */
    bool pkt_want_response;

    /* Метрики приёма MeshPacket (rx_snr=8 fixed32 float, rx_rssi=12 varint
       int32): прошивка заполняет их при приёме пакета и передаёт клиенту
       «для отображения» (семантика mesh.proto) — уровень приёма пакета на
       НАШЕМ радио. has_* — поле действительно передано (rx_rssi 0 —
       валидное показание, explicit presence). */
    bool has_pkt_rx_snr;
    float pkt_rx_snr;            /* dB, SNR пакета на нашем радио */
    bool has_pkt_rx_rssi;
    int32_t pkt_rx_rssi;         /* dBm, RSSI пакета на нашем радио */

    /* POSITION_APP payload (когда pkt_portnum == 3) */
    bool has_pos_payload;
    int32_t pos_latitude_i;
    int32_t pos_longitude_i;
    int32_t pos_altitude;
    bool has_pos_altitude;

    /* TRACEROUTE_APP payload (когда pkt_portnum == 70):
       RouteDiscovery{route} — маршрут пакета через mesh */
    bool has_route_discovery;
    uint32_t route[MESHC_MAX_ROUTE];
    uint8_t route_count;

    /* TELEMETRY_APP payload (когда pkt_portnum == 67).
       Вариант DeviceMetrics заполняет общие поля has_device_metrics/
       battery_level/voltage/channel_utilization/air_util_tx и
       has_uptime_seconds/uptime_seconds — как node_info. */
    bool has_tel_payload;       /* декодирован известный вариант (device/env/power) */
    int32_t tel_kind;           /* MESHC_TEL_*; 0 = неизвестный/отсутствует */
    uint32_t tel_time;          /* Telemetry.time (0 = не задан) */
    /* EnvironmentMetrics */
    bool has_tel_temperature;
    float tel_temperature;      /* °C, NaN = не передано */
    bool has_tel_humidity;
    float tel_humidity;         /* %, NaN = не передано */
    bool has_tel_pressure;
    float tel_pressure;         /* гПа, NaN = не передано */
    bool has_tel_gas_resistance;
    float tel_gas_resistance;   /* МОм, NaN = не передано */
    bool has_tel_env_voltage;
    float tel_env_voltage;      /* В, NaN = не передано (EnvironmentMetrics.voltage) */
    bool has_tel_current;
    float tel_current;          /* А, NaN = не передано (EnvironmentMetrics.current) */
    bool has_tel_iaq;
    uint32_t tel_iaq;           /* UINT32_MAX = не передано */
    /* PowerMetrics (каналы 1–3; 4–8 устарели в proto) */
    bool has_tel_power;
    float tel_ch1_voltage;      /* NaN = не передано */
    float tel_ch1_current;
    float tel_ch2_voltage;
    float tel_ch2_current;
    float tel_ch3_voltage;
    float tel_ch3_current;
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
/// repeated ignore_incoming: записывает до cap значений, возвращает число
uint8_t meshc_evt_lora_ignore_incoming(const MeshcFromRadioEvent *evt,
                                       uint32_t *out, uint8_t cap);

/* ---- JNI-мост (этап 3 Android-порта) ----
   Сериализация события FromRadio в плоский JSON (для Kotlin-слоя:
   org.json / любой парсер). Бинарные поля — hex-строки.
   Возвращает длину записи (без NUL) или 0 при переполнении буфера. */
size_t meshc_event_to_json(const MeshcFromRadioEvent *evt, char *out, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* MESHC_CODEC_H */
