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

/* Максимум байт строки быстрых сообщений (CannedMessageModule): admin-поле
   рации — строка сообщений через '|' (лимит прошивки ~200 символов);
   буфер события с запасом на UTF-8 (4 байта на символ) */
#define MESHC_MAX_CANNED_LEN 512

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

/* ---- Быстрые сообщения (CannedMessageModule, admin.proto) ----
   Список заготовок хранится на рации ОДНОЙ строкой через '|' (admin-поле,
   лимит прошивки ~200 символов).
   Запрос: AdminMessage{get_canned_message_module_messages_request = 10
   (bool)}; ответ — ADMIN_APP-пакет с полем 11 (строка через '|') +
   ACK/NAK по request_id (want_response несут все admin-запросы).
   Установка: AdminMessage{set_canned_message_module_messages = 36 (string)}
   — полная новая строка через '|'; прошивка отвечает HANDLED (ACK/NAK по
   request_id), payload-ответа нет. */
size_t meshc_enc_admin_get_canned_messages(uint8_t *buf, size_t cap,
                                           uint32_t packet_id, uint32_t my_node_num);
size_t meshc_enc_admin_set_canned_messages(uint8_t *buf, size_t cap,
                                           uint32_t packet_id, uint32_t my_node_num,
                                           const uint8_t *messages, size_t messages_len);

/* ---- Конфигурации модулей (ModuleConfig, module_config.proto) ----
    Запрос: AdminMessage{get_module_config_request = 7: ModuleConfigType};
    ответ — ADMIN_APP-пакет с AdminMessage{get_module_config_response = 8:
    ModuleConfig{oneof payload_variant}}: прошивка возвращает ПОЛНУЮ секцию
    модуля (AdminModule::handleGetModuleConfig; требуется Data.want_response —
    его ставит enc_admin_packet). Установка:
    AdminMessage{set_module_config = 35: ModuleConfig{oneof}} — прошивка
    ЗАМЕНЯЕТ секцию целиком (handleSetModuleConfig), поэтому энкодеры пишут
    полную секцию (copy-modify-send на стороне сессии); при валидационной
    ошибке — NAK (BAD_REQUEST), при успехе рация перезагружается (~7 c,
    saveChanges(SEGMENT_MODULECONFIG, true)); ACK/NAK — по request_id.
    ModuleConfigType (admin.proto): EXTNOTIF=2, STOREFORWARD=3, TELEMETRY=5,
    NEIGHBORINFO=9; теги oneof ModuleConfig: external_notification=3,
    store_forward=4, telemetry=6, neighbor_info=10. */
#define MESHC_MC_EXTNOTIF_CONFIG 2u
#define MESHC_MC_STOREFORWARD_CONFIG 3u
#define MESHC_MC_TELEMETRY_CONFIG 5u
#define MESHC_MC_NEIGHBORINFO_CONFIG 9u

/* ConfigType (admin.proto) — секции Config; PositionConfig живёт в
   config.proto (Config{position = 2}), НЕ в ModuleConfig: запрашивается
   AdminMessage{get_config_request = 5: POSITION_CONFIG = 1}, ответ —
   AdminMessage{get_config_response = 6: Config{position}}; установка —
   AdminMessage{set_config = 34: Config{position = 2: PositionConfig}}
   (прошивка мерджит по секциям: handleSetConfig). */
#define MESHC_CFG_POSITION 1u

size_t meshc_enc_admin_get_module_config(uint8_t *buf, size_t cap,
                                         uint32_t packet_id, uint32_t my_node_num,
                                         uint32_t module_type);

/* AdminMessage{set_module_config = 35}: ModuleConfig{telemetry = 6}:
   полная TelemetryConfig-секция (поля в порядке возрастания, нули
   пропускаются — proto3 default omission; прошивка декодирует отсутствующие
   как 0 и заменяет секцию целиком). */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    uint32_t device_update_interval;      /* 1 */
    uint32_t environment_update_interval; /* 2 */
    bool environment_measurement_enabled; /* 3 */
    bool environment_screen_enabled;      /* 4 */
    bool environment_display_fahrenheit;  /* 5 */
    bool air_quality_enabled;             /* 6 */
    uint32_t air_quality_interval;        /* 7 */
    bool power_measurement_enabled;       /* 8 */
    uint32_t power_update_interval;       /* 9 */
    bool power_screen_enabled;            /* 10 */
    bool health_measurement_enabled;      /* 11 */
    uint32_t health_update_interval;      /* 12 */
    bool health_screen_enabled;           /* 13 */
    bool device_telemetry_enabled;        /* 14 */
    bool air_quality_screen_enabled;      /* 15 */
} MeshcAdminTelemetry;
size_t meshc_enc_admin_set_telemetry(uint8_t *buf, size_t cap,
                                     const MeshcAdminTelemetry *t);

/* AdminMessage{set_module_config = 35}: ModuleConfig{neighbor_info = 10}:
   полная NeighborInfoConfig-секция. Прошивка клампит update_interval:
   < 14400 c (4 ч) → default 21600 c (6 ч) (Default.h). */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    bool enabled;             /* 1 */
    uint32_t update_interval; /* 2, минимум 14400 */
    bool transmit_over_lora;  /* 3 */
} MeshcAdminNeighborInfo;
size_t meshc_enc_admin_set_neighbor_info(uint8_t *buf, size_t cap,
                                         const MeshcAdminNeighborInfo *n);

/* AdminMessage{set_module_config = 35}: ModuleConfig{store_forward = 4}:
   полная StoreForwardConfig-секция. */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    bool enabled;              /* 1 */
    bool heartbeat;            /* 2 */
    uint32_t records;          /* 3, 0 = 3/4 свободной PSRAM */
    uint32_t history_return_max;    /* 4, 0 = 25 */
    uint32_t history_return_window; /* 5, 0 = 240 минут */
    bool is_server;            /* 6 */
} MeshcAdminStoreForward;
size_t meshc_enc_admin_set_store_forward(uint8_t *buf, size_t cap,
                                         const MeshcAdminStoreForward *s);

/* AdminMessage{set_module_config = 35}: ModuleConfig{external_notification = 3}:
   полная ExternalNotificationConfig-секция. */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    bool enabled;               /* 1 */
    uint32_t output_ms;         /* 2, default 1000 мс */
    uint32_t output;            /* 3 */
    bool active;                /* 4 */
    bool alert_message;         /* 5 */
    bool alert_bell;            /* 6 */
    bool use_pwm;               /* 7 */
    uint32_t output_vibra;      /* 8 */
    uint32_t output_buzzer;     /* 9 */
    bool alert_message_vibra;   /* 10 */
    bool alert_message_buzzer;  /* 11 */
    bool alert_bell_vibra;      /* 12 */
    bool alert_bell_buzzer;     /* 13 */
    uint32_t nag_timeout;       /* 14, 0 = без повтора */
    bool use_i2s_as_buzzer;     /* 15 */
} MeshcAdminExternalNotification;
size_t meshc_enc_admin_set_external_notification(uint8_t *buf, size_t cap,
                                                 const MeshcAdminExternalNotification *e);

/* AdminMessage{set_config = 34}: Config{position = 2}: полная
   PositionConfig-секция (config.proto). Прошивка заменяет секцию целиком
   (config.position = ...) и перезагружает рацию; поля пишутся только при
   ненулевых значениях (proto3 default omission). */
typedef struct {
    uint32_t packet_id;
    uint32_t my_node_num;
    uint32_t position_broadcast_secs;          /* 1 */
    bool position_broadcast_smart_enabled;     /* 2 */
    bool fixed_position;                       /* 3 */
    bool gps_enabled;                          /* 4 */
    uint32_t gps_update_interval;              /* 5 */
    uint32_t gps_attempt_time;                 /* 6 */
    uint32_t position_flags;                   /* 7 */
    uint32_t rx_gpio;                          /* 8 */
    uint32_t tx_gpio;                          /* 9 */
    uint32_t broadcast_smart_minimum_distance;       /* 10 */
    uint32_t broadcast_smart_minimum_interval_secs; /* 11 */
    uint32_t gps_en_gpio;                      /* 12 */
    uint32_t gps_mode;                         /* 13 */
} MeshcAdminPositionConfig;
size_t meshc_enc_admin_set_position_config(uint8_t *buf, size_t cap,
                                           const MeshcAdminPositionConfig *p);

/* AdminMessage{get_config_request = 5: ConfigType POSITION_CONFIG = 1} —
    точечный перезапрос секции position (ответ — get_config_response = 6). */
size_t meshc_enc_admin_get_position_config(uint8_t *buf, size_t cap,
                                           uint32_t packet_id, uint32_t my_node_num);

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
    /* NODEINFO_APP (portnum 4): payload — User владельца ноды-отправителя
       (прошивка NodeInfoModule рассылает его периодически —
       node_info_broadcast_secs, в ответ на запрос и при push изменения
       профиля; вне дампа конфигурации FromRadio.node_info не отправляется —
       PhoneAPI, поэтому этот пакет единственный источник рантайм-данных
       нод, находка S3). User декодируется в те же поля события, что и
       дамп node_info (user_id/long_name/short_name/hw_model/role);
       has_nodeinfo_user — User декодирован (пустой payload валиден:
       пустой User). При ошибке разбора флаг не выставляется, пакет не
       отбрасывается — остальные поля события валидны. */
    bool has_nodeinfo_user;
    /* AdminMessage{get_canned_message_module_messages_response = 11}:
       строка быстрых сообщений через '|' (ADMIN_APP-ответ на get-запрос).
       has_* — поле действительно передано (пустая строка валидна: список
       рации пуст). Обрезается до MESHC_MAX_CANNED_LEN-1 байт + NUL. */
    bool has_canned_messages;
    char canned_messages[MESHC_MAX_CANNED_LEN];

    /* AdminMessage{get_module_config_response = 8}: декодированная секция
       модуля (telemetry/neighbor_info/store_forward/external_notification).
       mc_present — известная секция получена; mc_module — ModuleConfigType
       секции (MESHC_MC_*, -1 = нет). Поля-сентинелы «поле не передано»
       (proto3 default omission): UINT32_MAX для uint32; bool-поля по
       умолчанию false (= proto3 default, presence не нужен). */
    bool mc_present;
    int32_t mc_module;
    /* TelemetryConfig (mc_module == MESHC_MC_TELEMETRY_CONFIG) */
    uint32_t mc_tel_device_update_interval;    /* UINT32_MAX = не передано */
    uint32_t mc_tel_environment_update_interval;
    bool mc_tel_environment_measurement_enabled;
    bool mc_tel_environment_screen_enabled;
    bool mc_tel_environment_display_fahrenheit;
    bool mc_tel_air_quality_enabled;
    uint32_t mc_tel_air_quality_interval;
    bool mc_tel_power_measurement_enabled;
    uint32_t mc_tel_power_update_interval;
    bool mc_tel_power_screen_enabled;
    bool mc_tel_health_measurement_enabled;
    uint32_t mc_tel_health_update_interval;
    bool mc_tel_health_screen_enabled;
    bool mc_tel_device_telemetry_enabled;
    bool mc_tel_air_quality_screen_enabled;
    /* NeighborInfoConfig (mc_module == MESHC_MC_NEIGHBORINFO_CONFIG) */
    bool mc_ni_enabled;
    uint32_t mc_ni_update_interval;
    bool mc_ni_transmit_over_lora;
    /* StoreForwardConfig (mc_module == MESHC_MC_STOREFORWARD_CONFIG) */
    bool mc_sf_enabled;
    bool mc_sf_heartbeat;
    uint32_t mc_sf_records;
    uint32_t mc_sf_history_return_max;
    uint32_t mc_sf_history_return_window;
    bool mc_sf_is_server;
    /* ExternalNotificationConfig (mc_module == MESHC_MC_EXTNOTIF_CONFIG) */
    bool mc_en_enabled;
    uint32_t mc_en_output_ms;
    uint32_t mc_en_output;
    bool mc_en_active;
    bool mc_en_alert_message;
    bool mc_en_alert_bell;
    bool mc_en_use_pwm;
    uint32_t mc_en_output_vibra;
    uint32_t mc_en_output_buzzer;
    bool mc_en_alert_message_vibra;
    bool mc_en_alert_message_buzzer;
    bool mc_en_alert_bell_vibra;
    bool mc_en_alert_bell_buzzer;
    uint32_t mc_en_nag_timeout;
    bool mc_en_use_i2s_as_buzzer;

    /* PositionConfig (config.proto): из config-дампа (FromRadio.config →
       Config{position = 2}) или ответа AdminMessage{get_config_response = 6:
       Config{position}}. has_pos_config — секция получена; UINT32_MAX-
       сентинелы «поле не передано» (эквивалент 0 при copy-modify-send).

       Дизайн-трейдoff сентинела (P3-хвост ревью 06, задокументировано):
       легитимное значение 0xFFFFFFFF (напр. position_flags) на проводе
       неотличимо от «поле не передано» → JSON опустит ключ → сессия прочтёт
       0 → copy-modify-send может затереть такой флаг. Принято осознанно:
       явное presence для всех полей PositionConfig дороже выгоды; реальный
       0xFFFFFFFF в конфигурации рации не встречается. */
    bool has_pos_config;
    uint32_t pos_cfg_broadcast_secs;           /* 1, UINT32_MAX = не передано */
    bool pos_cfg_smart_enabled;                /* 2 */
    bool pos_cfg_fixed_position;               /* 3 */
    bool pos_cfg_gps_enabled;                  /* 4 */
    uint32_t pos_cfg_gps_update_interval;      /* 5 */
    uint32_t pos_cfg_gps_attempt_time;         /* 6 */
    uint32_t pos_cfg_position_flags;           /* 7 */
    uint32_t pos_cfg_rx_gpio;                  /* 8 */
    uint32_t pos_cfg_tx_gpio;                  /* 9 */
    uint32_t pos_cfg_smart_min_distance;       /* 10 */
    uint32_t pos_cfg_smart_min_interval_secs;  /* 11 */
    uint32_t pos_cfg_gps_en_gpio;              /* 12 */
    uint32_t pos_cfg_gps_mode;                 /* 13 */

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
/* Строка быстрых сообщений (ADMIN_APP-ответ); cap-гаард как у copy_field. */
size_t meshc_evt_canned_messages(const MeshcFromRadioEvent *evt, char *out, size_t cap);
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
