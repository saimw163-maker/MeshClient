# Анализ протокольного ядра MeshClient — CORRECTNESS

Дата: 2026-12-21
Объекты: `Sources/MeshC/**` (mesh_proto.h/.c, mesh_codec.h/.c, mesh_varint_asm.S),
`Tests/MeshCCtests/main.c`, `Tests/MeshCTests/main.swift`.
Эталон спецификации: `third_party/meshtastic-protobufs/meshtastic/*.proto`
(commit `c850826`, 2026-12-12; firmware 2.7).

Метод: только чтение кода (статический анализ); ни одной команды сборки/тестов
не запускалось. Каждое утверждение проверено чтением; спорные места помечены
«требует проверки». Код не изменялся.

---

## 1. Ядро и его место в проекте

**MeshC** (`Sources/MeshC`) — протокольное ядро Meshtastic на чистом C11,
единое для macOS и Android:

- `include/mesh_proto.h` / `src/mesh_proto.c` — примитивы wire-формата
  protobuf: varint (C-референс), writer (фиксированный буфер + overflow-флаг),
  zero-copy reader. C-референс варинтов (`meshc_varint_*_ref`) существует
  для кросс-проверки против asm-версии (mesh_proto.h:33-36).
- `src/mesh_varint_asm.S` — «ассемблерный остров» (mesh_varint_asm.S:4-5):
  ручные ARM64-реализации `meshc_varint_encode/decode`; на не-ARM64
  используется C-фолбэк (mesh_proto.c:37-49, CMakeLists.txt:14-19).
- `include/mesh_codec.h` / `src/mesh_codec.c` (1667 строк) — кодек
  подмножества Meshtastic: кодирование ToRadio (want_config_id, текст,
  admin set_channel/set_owner/set_bluetooth/set_lora/set_fixed_position,
  операции над нодами, traceroute-запрос, POSITION_APP) и декодирование
  FromRadio → плоская структура `MeshcFromRadioEvent` + аксессоры строк +
  JSON-сериализация для JNI-моста (mesh_codec.c:1377-1635).
- `JNI/mesh_jni.c` (346 строк) — мост для Android: Kotlin получает события
  как JSON-строки (`meshc_event_to_json`).

**Потребители:**
- macOS: `Sources/MeshClientCore/MeshSession.swift` — единственная точка
  вызова `meshc_dec_from_radio` (MeshSession.swift:1297-1324) и все
  `meshc_enc_*`; SwiftProtobuf/MeshtasticProto в проде **не используются** —
  только в тестах MeshCTests для кросс-валидации (Package.swift:11-13, 30-36).
- Android: `mesh_jni.c` → `MeshCBridge.kt` → org.json.

**Сборка:** SPM (macOS/iOS; таргет MeshC включает все файлы, кроме JNI —
Package.swift:30-36) и CMake (Android NDK / Linux; .S подключается только на
arm64 — CMakeLists.txt:14-19). CI: Linux x86_64 — CMake+ctest (C-фолбэк
варинтов), macOS arm64 — SPM+MeshCTests (asm-остров), Android — gradle
unit-тесты JNI-конвейера (.github/workflows/ci.yml).

**Транспорт:** BLE (MeshtasticBLE); сессия: `want_config_id` → дамп
node_info → `config_complete_id`; ACK/NAK коррелируются по
`Data.request_id` (README.md:281-282, mesh.proto:1320-1323).

---

## 2. Подтверждённые соответствия спецификации

Сверены **все** используемые codec'ом номера полей и wire-типы против
vendored .proto. Расхождений field number / field type / wire type **не
найдено**. Сводка (codec → proto):

### 2.1 Обёртки и пакеты

| Сообщение | Codec | Proto (mesh.proto и др.) | Статус |
|---|---|---|---|
| ToRadio.packet | field 1, LEN (mesh_codec.c:76) | mesh.proto:3475 | ✓ |
| ToRadio.want_config_id | field 3, varint (mesh_codec.c:66-67) | mesh.proto:3487 | ✓ (golden `{0x18,0xB9,0x60}` верен: main.c:202) |
| FromRadio.packet | field 2, LEN (mesh_codec.c:1299-1306) | mesh.proto:2576 | ✓ |
| FromRadio.my_info | field 3 (mesh_codec.c:1307-1314) | mesh.proto:2582 | ✓ |
| FromRadio.node_info | field 4 (mesh_codec.c:1315-1322) | mesh.proto:2588 | ✓ |
| FromRadio.config | field 5 (mesh_codec.c:1323-1330) | mesh.proto:2593 | ✓ |
| FromRadio.config_complete_id | field 7, varint (mesh_codec.c:1331-1335) | mesh.proto:2606 | ✓ |
| FromRadio.channel | field 10 (mesh_codec.c:1336-1343) | mesh.proto:2624 | ✓ |
| FromRadio.metadata | field 13 (mesh_codec.c:1344-1351) | mesh.proto:2639 | ✓ |
| MeshPacket.from/to | fixed32 1/2 (mesh_codec.c:877-884) | mesh.proto:1937, … | ✓ |
| MeshPacket.channel | varint 3 (mesh_codec.c:885-888) | mesh.proto (uint32 channel=3) | ✓ |
| MeshPacket.decoded | LEN 4 (mesh_codec.c:889-895) | mesh.proto (Data decoded=4) | ✓ |
| MeshPacket.id | fixed32 6 (mesh_codec.c:896-899) | mesh.proto:1990 | ✓ |
| MeshPacket.rx_snr | fixed32 8, float-биты (mesh_codec.c:900-910) | mesh.proto:2011 | ✓ |
| MeshPacket.hop_limit | varint 9 (mesh_codec.c:96-99) | mesh.proto (uint32=9) | ✓ |
| MeshPacket.want_ack | varint 10 (mesh_codec.c:100-103) | mesh.proto (bool=10) | ✓ |
| MeshPacket.rx_rssi | varint 12, int32 (mesh_codec.c:911-917) | mesh.proto:2046 `optional int32 rx_rssi = 12` | ✓ |
| Data.portnum/payload | varint 1 / LEN 2 (mesh_codec.c:38-43, 802-813) | mesh.proto (1, 2) | ✓ |
| Data.want_response | varint 3 (mesh_codec.c:44-47, 818-823) | mesh.proto (bool=3) | ✓ |
| Data.request_id | fixed32 6 (mesh_codec.c:48-51, 814-817) | mesh.proto:1323 | ✓ |
| Data.reply_id | fixed32 7 (mesh_codec.c:52-55, 824-827) | mesh.proto:1328 | ✓ |
| Data.emoji | fixed32 8 (mesh_codec.c:56-59, 828-831) | mesh.proto:1334 | ✓ |

Неизвестные/ненужные поля FromRadio (id=1, log_record=6, rebooted=8,
moduleConfig=9, queueStatus=11, xmodemPacket=12) и MeshPacket (encrypted=5,
rx_time=7, priority=11, via_mqtt=14, hop_start=15, public_key=16, …)
корректно пропускаются через `meshc_reader_skip_field` (mesh_proto.c:190-214);
регрессия «двойного пропуска LEN» из живого дампа 2.7.19 закрыта тестами
(main.c:133-163, main.swift:1145-1180).

### 2.2 Payload-сообщения

| Сообщение | Codec | Proto | Статус |
|---|---|---|---|
| MyNodeInfo: my_node_num=1, reboot_count=8, device_id=12, firmware_edition=14, nodedb_count=15 | mesh_codec.c:935-955 | mesh.proto:2454, 2464, 2470 и др. | ✓ |
| NodeInfo: num=1, user=2, position=3, snr=4(f32), last_heard=5(f32), device_metrics=6, channel=7, via_mqtt=8, hops_away=9 | mesh_codec.c:995-1064 | mesh.proto:2164+ | ✓ |
| User: id=1, long_name=2, short_name=3, hw_model=5, role=7 | mesh_codec.c:962-992 | mesh.proto:1078, 1090 | ✓ (hw_model/role действительно внутри User в 2.7) |
| Position: latitude_i=1 sfixed32, longitude_i=2 sfixed32, altitude=3 int32, time=4 fixed32 | mesh_codec.c:163-174, 421-430, 523-560 | mesh.proto:23-46 (`optional` для 1-3) | ✓ |
| Routing: error_reason=3 | mesh_codec.c:738-751 | mesh.proto:1248 | ✓ |
| RouteDiscovery: route=1 repeated fixed32 — unpacked и packed | mesh_codec.c:758-791 | mesh.proto:1111 | ✓ (обе wire-формы) |
| Channel: index=1 int32, settings=2, role=3 | mesh_codec.c:215-219, 1074-1110 | channel.proto:159, 164, 169 | ✓ |
| ChannelSettings: psk=2, name=3 | mesh_codec.c:203-208, 1088-1099 | channel.proto:49, 61 | ✓ |
| Config: position=2, lora=6, bluetooth=7 | mesh_codec.c:1127-1219 | config.proto (Config) | ✓ |
| BluetoothConfig: enabled=1, mode=2, fixed_pin=3; PairingMode 0/1/2 | mesh_codec.c:309-320, 1138-1156; mesh_codec.h:101 | config.proto:1621+ | ✓ |
| LoRaConfig: 1,2,3,4,5,6(f),7,8,9,10,11,12,13,14(f),15,103(r),104,105,106,107,108 | mesh_codec.c:358-389 (enc), 1157-1204 (dec) | config.proto:1424-1618 | ✓ все 21 поле |
| PositionConfig: fixed_position=3 | mesh_codec.c:1205-1218 | config.proto:480 | ✓ |
| DeviceMetadata: firmware_version=1 | mesh_codec.c:1234-1252 | mesh.proto:3586 | ✓ |
| DeviceMetrics 1-5 / EnvironmentMetrics 1-7 / PowerMetrics 1-6 / Telemetry time=1, device=2, env=3, power=5 | mesh_codec.c:565-735 | telemetry.proto:18-38, 761-782 | ✓ |
| AdminMessage: set_owner=32, set_channel=33, set_config=34, remove_by_nodenum=38, set_favorite_node=39, remove_favorite_node=40, set_fixed_position=41, remove_fixed_position=42, set_ignored_node=47, remove_ignored_node=48, toggle_muted_node=49 | mesh_codec.c:226, 298, 333, 405, 437, 449, 474-504 | admin.proto | ✓ все 11 |
| PortNum: TEXT=1, POSITION=3, NODEINFO=4, ROUTING=5, ADMIN=6, TELEMETRY=67, TRACEROUTE=70 | mesh_codec.h:21-27 | portnums.proto:42-234 | ✓ |

### 2.3 Wire-формат и семантика

- **Varint (asm vs C-референс)** — расхождений не найдено. Ручная трассировка
  граничных случаев (mesh_varint_asm.S:29-90 против mesh_proto.c:10-35):
  - encode: 0 → 1 байт `0x00`; 127/128; 2^28-1/2^28; UINT64_MAX → 10 байт
    (`FF×9, 01`) — буфер ≥10 байт документирован (mesh_proto.h:26), writer
    использует `tmp[10]` (mesh_proto.c:76);
  - decode: пустой ввод → 0; обрезанный (10×`0x80`) → 0; 11 байт → 0;
    10-байтовый канонический → OK. Проверка `cmp x4, #63; b.gt` (asm:79-80)
    эквивалентна `i < 10` в C-референсе (mesh_proto.c:25): 10-й байт с
    continuation отвергается обеими, 11-й не читается. Не-канонические
    короткими байтами варинты (напр. `80 00`) принимаются обеими одинаково
    (спецификация protobuf скорее рекомендует отвергать — согласованная
    лояльность, см. п.4 G12);
  - 10-байтовый варинт с 10-м байтом > 0x01: обе реализации молча обрезают
    биты выше 63 (asm `lsl x8, x8, x4` при x4=63; C `(uint64_t)<<63`) —
    поведение идентично, но неканонично (см. G12);
  - **AAPCS64**: используются только caller-saved регистры (encode: x0-x6;
    decode: x0-x9), float-регистры и кадр стека не трогаются, функции
    листовые; `.p2align 2` (asm:28, 58); префикс `_` для Mach-O условный
    (asm:14-18) — корректно и для Apple, и для ELF/NDK. Теоретический кейс
    `add x9, x0, x1` при in_len ≈ SIZE_MAX (переполнение указателя) даёт
    безобидный отказ (x3 ≥ x9 → немедленный fail, asm:61, 70-71).
  - Факт equivalence подтверждён и тестами: 200k итераций encode/decode
    asm-vs-ref в обеих набор (main.c:92-111, main.swift:93-129).
- **C-фолбэк** для не-ARM64 определён под `#if !defined(__aarch64__) &&
  !defined(__arm64__)` (mesh_proto.c:41-49) и согласован с условием CMake
  (CMakeLists.txt:15-19); Linux-CI гоняет именно его (ci.yml:12-27).
- **Знаковое расширение int32**: отрицательные значения кодируются 64-битным
  sign-extension (`(uint64_t)(int64_t)x` — mesh_codec.c:169, 216, 219, 369,
  427) и декодируются обратным сужением (mesh_codec.c:550, 915, 1077, 1109,
  1175) — верно для proto3 int32; протестировано на altitude −40
  (main.swift:900-926) и rx_rssi −85 (main.swift:1020-1044).
- **sfixed32/fixed32 — little-endian** (mesh_proto.c:83-89, 152-163) — верно.
- **proto3 default omission** при кодировании (channel/hop_limit/want_ack/
  zero-поля LoRa/bluetooth — mesh_codec.c:89-103, 342-354): для не-optional
  полей 2.7 эквивалентно «полной секции» (пропускается и нуль, и отсутствие)
  — включая float-поля (`!= 0.0f`, mesh_codec.c:349-354) и repeated
  ignore_incoming (нулевые элементы пропускаются, mesh_codec.c:376-384).
- **Local admin**: MeshPacket без `from` (→0) + decoded Data +
  want_response=true, want_ack=false (mesh_codec.c:250-270) — конвенция
  доверенного локального admin-канала соблюдена; протестировано
  (main.swift:1235 «from=0 (local admin)»).
- **Traceroute**: Data{portnum=70, want_response=true} + MeshPacket.want_ack
  =true (mesh_codec.c:127-153) — семантика надёжного ответа прошивки
  задокументирована в коде и проверена тестом (main.swift:807-810).
- **ACK/NAK**: `Data.request_id` + `Routing.error_reason` (mesh_codec.c:738-751,
  814-817) — соответствует mesh.proto:1320-1323 и README.md:281-282;
  корреляция в сессии по `pkt_request_id` (MeshSession.swift:1609-1704).
- **Zero-copy контракт** `pkt_payload` (mesh_codec.h:315, 384): MeshSession
  копирует payload немедленно (MeshSession.swift:1557-1558); JNI-мост
  сериализует JSON **до** ReleaseByteArrayElements с явным комментарием о
 use-after-free (mesh_jni.c:339-341) — контракт соблюдён обоими
  потребителями (инцидент UAF в истории уже был — см. комментарий
  mesh_jni.c:339-341).
- **Reader/writer bounds-безопасность** на корректном входе: все чтения
  ограничены `len` (mesh_proto.c:118-214), writer не выходит за `cap`
  (mesh_proto.c:60-107), reader отбрасывает wire-типы 3/4/6/7 и field 0
  (mesh_proto.c:145, 210-213). `meshc_dec_from_radio(NULL, 0, …)` безопасна
  (возвращает true с type=NONE — см. M12).

---

## 3. Найденные проблемы

Легенда severity: **критичные** — нарушение памяти/данных на валидном входе
или искажение протокола; **значительные** — нарушение памяти на недопустимом
входе API, потеря данных при реальных сценариях, слом сборки заявленной
конфигурации; **незначительные** — лояльность/косметика/теоретические кейсы.

### Критичные

**Не найдено.** Ни одного расхождения номеров полей/wire-типов с vendored
.proto; ни одной достижимой с валидного или просто случайного входного буфера
порчи памяти в decoder'е (все чтения ограничены, sub-parse ошибки глотаются,
но не выходят за границы — см. M2).

### Значительные

#### S1. `copy_field` и NUL-хвосты аксессоров: переполнение при `cap == 0`

- **Файлы**: `mesh_codec.c:1363-1369` (copy_field), `1657-1667`
  (meshc_evt_device_id_hex), `1629-1632` (meshc_event_to_json); публичное
  API: `mesh_codec.h:389-397, 406`.
- **Описание**:
  ```c
  static size_t copy_field(const char *src, char *out, size_t cap) {
      size_t n = strlen(src);
      if (n > cap - 1) n = cap - 1;   // cap=0 → cap-1 = SIZE_MAX (underflow)
      memcpy(out, src, n);            // перезапись strlen(src)+1 байт
      out[n] = '\0';
  ```
  При `cap == 0` (`size_t`) `cap - 1` переполняется до `SIZE_MAX`, условие
  отсечки никогда не срабатывает → `memcpy` пишет всю строку в буфер нулевой
  ёмкости. Все пять строковых аксессоров (`meshc_evt_long_name/short_name/
  user_id/channel_name/firmware_version`) наследуют дефект. Аналогично:
  `meshc_evt_device_id_hex` при cap=0 выходит из цикла и всё равно выполняет
  `out[0] = '\0'` (1-байтовая запись вне буфера), и `meshc_event_to_json`
  при cap=0 при overflow-ветке пишет `out[0] = '\0'` (mesh_codec.c:1630).
  В отличие от них `meshc_evt_psk` (mesh_codec.c:1652-1656) cap=0
  переживает безопасно.
- **Сценарий**: любой вызывающий на Swift/Kotlin/C, передающий capacity,
  вычисленную как 0 (например, буфер под строку переменной длины, пустой
  `Array`/`String` с нулевой ёмкостью). Текущие потребители передают
  константы > 0 (MeshSession.swift:1337-1341 `cString(64/16/40/48/32)`,
  mesh_jni.c:338 `char json[8192]`, тесты), поэтому дефект **латентный**,
  но это публичное C-ядро, живущее три 언어ных слоя — хрупко.
- **Proposed fix**: в `copy_field` — `if (cap == 0) return 0;` (или
  `if (n + 1 > cap) …` без арифметики с `cap-1`); в `device_id_hex` и
  `event_to_json` — ранний возврат до записи `out[0]` при `cap == 0`.
  Добавить тесты cap=0/1 для всех аксессоров (см. G5).

#### S2. LoRa `ignore_incoming` в packed-форме молча теряется → риск потери конфигурации при copy-modify-send

- **Файлы**: `mesh_codec.c:1164-1201` (lora-ветка parse_config),
  `376-384` (кодирование unpacked); асимметрия с `765-786` (route
  принимает обе формы); цепочка в сессии: `MeshSession.swift:1328-1335`
  (decode) → `886-889` (re-encode).
- **Описание**: `repeated uint32 ignore_incoming = 103`
  (config.proto:1588) декодируется **только** в unpacked-виде
  (tag+varint на элемент, mesh_codec.c:1183-1188). Packed-вид
  (LEN + конкатенация varint) попадает в `skip_field(LEN)` (mesh_codec.c:1200)
  и молча отбрасывается. При этом proto3-дефолт для repeated-скаляров —
  **packed**: любой стандартный protobuf-рантайм (SwiftProtobuf, python,
  C++ с included/without packing defaults) шлёт именно packed. Для
  `RouteDiscovery.route` (repeated fixed32) кодек обе формы принимает
  (mesh_codec.c:766-783) — обработка ignore_incoming непоследовательна.
- **Сценарий**: если рация (или любой промежуточный узел/клиент) присылает
  Config.lora с packed ignore_incoming, `lora_ignore_incoming_count`
  остаётся 0; subsequent «копируй-измени-отправь» set_lora
  (MeshSession.swift:886-889 использует именно декодированное значение)
  отправит секцию **без** ignore_incoming → рация затрёт список
  игнорируемых нод пустым. Тихая потеря конфигурации.
  **Требует проверки**: какой protobuf-рантайм использует firmware 2.7 для
  FromRadio.config (если nanopb/unpacked-дефолт — риск не реализующийся;
  в NanoPB packed-кодирование repeated-скаляров по умолчанию не
  используется — но это надо подтвердить против живого дампа). Тестов на
  packed ignore_incoming нет (см. G3).
- **Proposed fix**: в lora-ветке добавить обработку `lw == MESHC_WIRE_LEN &&
  lf == 103` — распаковка varint-потока по образцу route (mesh_codec.c:772-783),
  с ограничением по `lora_ignore_incoming_count < 4`. Либо хотя бы лог
  в Diagnostics при пропуске LEN-поля 103. Добавить тест
  (SwiftProtobuf-сериализация LoRaConfig с ignoreIncoming → MeshC).

#### S3. SPM включает ARM64-ассемблер на всех архитектурах → сборка x86_64 macOS ломается

- **Файлы**: `Package.swift:30-36` (таргет MeshC, `exclude: ["JNI"]`,
  .S включается безусловно), `mesh_varint_asm.S` (внутреннего
  архитектурного guard'а нет — только symbol-prefix, строки 14-18),
  `CMakeLists.txt:14-19` (guard есть), `mesh_proto.c:37-49` (C-фолбэк есть,
  но через SPM недостижим: сборка падает раньше линковки).
- **Описание**: на x86_64 Mac (Intel) `swift build` передаст
  `mesh_varint_asm.S` в clang's integrated assembler с целью x86_64 —
  инструкции `mov x2, x1`, `ldrb w6, …` и т.п. вызовут ошибку ассемблера.
  CMake-путь (Android/Linux) защищён корректно; C-фолбэк в mesh_proto.c
  существует именно для не-ARM64, но SPM-путь его не использует.
  CI это не ловит: `macos-latest` — arm64-раннер (ci.yml:30), Linux-джоб
  идёт через CMake (ci.yml:12-27).
- **Сценарий**: клонирование репозитория и `swift build` на Intel Mac →
  провал на этапе компиляции MeshC. Противоречит заявленной переносимости
  («macOS/iOS через SPM», CMakeLists.txt:3-4) и наличию C-фолбэка.
- **Proposed fix**: обернуть тело .S в `#if defined(__aarch64__) ||
  defined(__arm64__)` (файл и так проходит через clang-препроцессор —
  asm:10-12), а в mesh_proto.c заменить guard на
  `#if !(defined(__aarch64__) || defined(__arm64__))` … либо завести
  отдельный SPM-таргет/исключение по платформам. Альтернатива — документ
  «min macOS 14 на Apple Silicon» и явный отказ от Intel.

### Незначительные

#### M1. `meshc_writer_ensure`: теоретический integer-wrap при гигантском `extra`

`mesh_proto.c:60-68`: `if (w->len + extra > w->cap)` — при `extra ≈ SIZE_MAX`
сумма переполняется, проверка проходит, `put_bytes/put_varint` делают OOB
запись. Достижимо только если вызывающий передаст заведомо ложную гигантскую
длину вместе с диким указателем (например, некорректный `text_len` из
верхнего слоя — JNI берёт длину из того же Java-массива, что и данные,
mesh_jni.c:331-337, так что оттуда недостижимо). **Fix**: `if (extra >
w->cap - w->len)`.

#### M2. Ошибки вложенных sub-сообщений молча глотаются (асимметрия строгой/лояльной семантики)

`parse_position_body` (mesh_codec.c:523-560), `parse_device_metrics_body`
(565-601), `parse_environment_metrics_body` (605-654),
`parse_power_metrics_body` (658-683), `parse_routing_payload` (738-751),
`parse_telemetry_payload` (689-735) — void-функции: при ошибке разбора
внутреннего буфера (несовпадение wire-типа, обрезка) они просто возвращаются;
флаг `error` внутреннего reader'а наружу не передаётся, внешний цикл
продолжается, `meshc_dec_from_radio` возвращает true. Дополнительно
`parse_node_info` ставит `has_position = true` **до** разбора тела
(mesh_codec.c:1018) — даже для мусорного Position. Итог: повреждённое
вложенное сообщение → «успешный» деcode с частичными данными (например,
NodeInfo с has_position=true и has_latitude=false). Память не страдает, но
повреждения прошивки/канала маскируются. Верхний уровень при этом строгий
(field-0, wire 3/4/6/7 → false). **Fix (опционально)**: делать sub-parse
bool-возвращающими и по крайней мере логировать; либо документировать
лояльность в mesh_codec.h.

#### M3. Повторные singular/oneof-поля накапливают состояние (нет сброса на сообщение)

`parse_data_msg` не обнуляет `pkt_payload/pkt_portnum/…` в начале
(mesh_codec.c:794-866): два поля `decoded` в одном FromRadio → второе
перетирает portnum, но **сохраняет payload первого**, если у второго его
нет (рассогласованное состояние). Аналогично два `node_info` мержат поля
(mesh_codec.c:1315-1322). Well-formed FromRadio содержит ровно одно
payload-поле (oneof), прошивка его не батчит — на практике недостижимо.
**Fix**: задокументировать предпосылку «один FromRadio = одно payload-поле»
в mesh_codec.h:383-385 либо сбрасывать поля события перед каждым case.

#### M4. RouteDiscovery: молчаливая обрезка > 8 и отбрасывание хвоста packed-массива

`MESHC_MAX_ROUTE = 8` (mesh_codec.h:30); излишек route молча отбрасывается
(mesh_codec.c:768-771, 779-782) без флага переполнения; packed-LEN с длиной,
не кратной 4, теряет 1-3 хвостовых байта (`i + 4 <= n`, mesh_codec.c:776).
Для mesh с hop_limit ≤ 7 обычно хватает, но MQTT/нетипичные hop-конфигурации
могут дать больше. **Fix**: флаг `route_truncated`; валидация кратности 4
(или хотя бы лог).

#### M5. Эффективная ёмкость текстового сообщения < MESHC_MAX_MSG_LEN

`meshc_enc_text_message` (mesh_codec.c:107-125): цепочка буферов
data_buf/pkt_buf — по 1024 байта (mesh_codec.c:108, 117), при этом
промежуточный MeshPacket добавляет ~14-19 байт обвязки (to/channel/decoded/
id/hop/want_ack) плюс 5-10 байт на payload/reply/emoji внутри Data. Итог:
текст длиннее ≈995-1005 байт → `enc_mesh_packet` overflow → возврат 0
(чистый отказ, без UB). Буфер ToRadio у вызывающего тоже 1024
(MeshSession.swift:321). `MESHC_MAX_MSG_LEN = 1024` (mesh_codec.h:18)
завышает реальную ёмкость; граничный кейс не протестирован (G4). Отказ
корректно обрабатывается сессией (`guard n > 0`, MeshSession.swift:336-339).
Отдельный вопрос — принимает ли прошивка ~1КБ text payload вообще (radio
MTU; см. Q3).

#### M6. Sentinel-значения «поле не передано» коллидируют с валидными

`meshc_dec_from_radio` инициализирует sentinel'ы: `battery_level/
uptime_seconds/bluetooth_fixed_pin/lora_hop_limit/tel_iaq = UINT32_MAX`,
целые = −1, float = NaN (mesh_codec.c:1256-1289). Значения, равные
sentinel'у, неотличимы от «отсутствует» (например, battery_level =
0xFFFFFFFF, fixed_pin = 0xFFFFFFFF). Практически недостижимо (реальные
значения в разы меньше), но это согласованная конвенция, которую стоит
знать потребителям. `mesh_codec.h:259-264, 279-283` — задокументировано.

#### M7. `hops_away`: proto — `optional uint32`, кодек читает как int32 с sentinel −1

mesh.proto:2236 `optional uint32 hops_away = 9`; codec:
`evt->node_hops_away = (int32_t)meshc_reader_read_varint(&r)`
(mesh_codec.c:1053-1056). Значения > INT32_MAX сузятся в отрицательные →
«не передано». Нереалистично (хопы ≤ ~10), отметить в типе.

#### M8. JSON-мост: невалидный UTF-8 проходит неэкранированным; snr = 0.0 теряется

`json_escape_str` (mesh_codec.c:1399-1411) экранирует `"`/`\`/control-символы,
но байты ≥ 0x80 печатает как есть. `long_name`/`user_id` — **пользовательские
строки удалённой ноды**: при битом UTF-8 Kotlin-страница получит невалидный
JSON (org.json может бросить или заменить). Кроме того `snr != 0.0f`
(mesh_codec.c:1449) молча опускает легитимный нулевой SNR (косметика
отображения). **Fix**: опционально — эскейпить не-ASCII как `\uXXXX` или
валидировать UTF-8; для snr — флаг наличия (как has_pkt_rx_snr).

#### M9. Тихое усечение строк фиксированной ёмкости

`copy_str` (mesh_codec.c:509-513) обрезает без флага: `long_name[64]`,
`short_name[16]`, `user_id[40]`, `ch_name[48]`, `firmware_version[32]`;
`device_id` обрезается до 16 байт (mesh_codec.c:939-941); `ch_psk[32]`
(mesh_codec.c:1092-1094 — 32 байта хватает на AES-256 ✓). Длины, которые
реально присылает firmware 2.7, требуют проверки (Q6): если легитимный
long_name длиннее 63 байт, UI молча обрежет.

#### M10. `set_channel`/`set_owner`: NULL-указатель при len > 0 молча пропускается

`mesh_codec.c:203-208` (`psk_len > 0 && psk != NULL`) и `283-291`: при
рассогласованной структуре (len>0, ptr=NULL) поле просто опускается —
ошибка вызывающего маскируется валидным пакетом без поля. Безопасно, но
лучше считать это ошибкой (возврат 0) или логировать.

#### M11. Косметические несогласованности кодирования

- `set_fixed_position` пишет `time` безусловно (mesh_codec.c:429-430), а
  `position_message` опускает time == 0 (mesh_codec.c:171-174). Эквивалентно
  на проводе (Position.time — не-optional fixed32, mesh.proto:46), но
  стилистика расходится.
- `Channel.role` пишется всегда, включая 0 (mesh_codec.c:218-219) —
  допустимо (явный дефолт), в отличие от proto3-омиссии соседних полей.
- `MeshPacket.priority` (field 11) никогда не выставляется — пакет уходит с
  UNSET. Поведение прошивки (UNSET → DEFAULT?) требует проверки (Q4);
  другие клиенты для текста priority обычно не ставят.

#### M12. `meshc_dec_from_radio` на пустом входе возвращает true

`mesh_codec.c:1291-1358`: `len == 0` → цикл не исполняется → `return
!r.error` = true, type = MESHC_EVT_NONE. Вызывающий может принять пустой
frame за «успех» (MeshSession защищён guard'ом на nil base,
MeshSession.swift:1299-1302; JNI — GetByteArrayElements). Не баг, но
контракт «true = разобрано payload-событие» лучше уточнить в заголовке.

#### M13. Сессия: комментарий обещает SwiftProtobuf-fallback, код пакет отбрасывает

`MeshSession.swift:1295-1296`: «При ошибке разбора — fallback на
SwiftProtobuf (с логом)», но в `handleFromRadioBytes` (1319-1323) при
`ok == false` только логируется и пакет отбрасывается. Либо реализовать
fallback, либо поправить комментарий. (Не ядро,но смежно с п.4: сломанный
кадр молча исчезает.)

#### M14. Сессия: `adminRequests` без таймаута

`MeshSession.swift:171, 738, 777, 1636-1647`: запись удаляется только
приходом ROUTING-кадра с совпадающим request_id. Если рация не пришлёт
ACK/NAK (потеря, прошивка без ответа на admin), статусная строка и словарь
зависают. Требует проверки, всегда ли firmware 2.7 отвечает на admin-пакеты
с want_response=true routing-кадром (Q7).

---

## 4. Покрытие тестами: что ловят и чего не видят

### Что покрыто (сводно)

- **Varint**: golden-векторы (0, 127/128, 2^28-границы, UINT64_MAX) в обоих
  наборах (main.c:61-90, main.swift:61-89); 200k-итерационный fuzz
  asm-vs-C-ref (xorshift / SplitMix64) + round-trip (main.c:92-111,
  main.swift:93-129); ошибки: пустой ввод, обрезанный, 10 continuation,
  11 байт, канонические 10 байт → UINT64_MAX (main.c:113-127,
  main.swift:133-161).
- **Кодирование ↔ SwiftProtobuf** (оба направления): want_config_id; текст
  (личное/broadcast, unicode, reply_id, tapback-реакция); admin
  set_channel/set_owner/set_bluetooth/set_lora (все 21 поле LoRa —
  main.swift:1301-1360)/set_fixed_position/remove_fixed_position;
  traceroute-запрос (+want_ack-инвариант); POSITION_APP (отрицательные
  координаты, высота, время; ping с want_response и регрессия «обычная
  позиция без want_response»).
- **Декодирование SwiftProtobuf → MeshC**: my_info (вкл. device_id,
  firmware_edition, pio_env), node_info (позиция/метрики/hops/role/hw_model/
  channel), channel (index/role/name/psk), config (bt mode/fixed_pin, lora
  region/preset/hop, position.fixed), metadata, config_complete_id,
  routing NAK + request_id, telemetry device/env/power/неизвестный-вариант,
  traceroute **packed** route + пустой RouteDiscovery, POSITION_APP,
  want_response true/false/отсутствует, rx_snr/rx_rssi (вкл. отрицательный
  −85 и валидный 0 с explicit-presence), 11 реально перехваченных сбойных
  пакетов firmware 2.7.19 (регрессия двойного пропуска LEN), неизвестные
  LEN/varint-поля, user.public_key.
- **C-набор дополнительно**: структурный TLV-разбор ToRadio для шести node-
  операций + их overflow → 0 (main.c:633-715), JSON для my_info/NONE/
  routing/overflow (main.c:341-401), структурный разбор position
  (main.c:814-976).
- **CI**: Linux x86_64 — CMake/ctest (C-фолбэк варинтов), macOS arm64 —
  SPM + MeshCTests (asm-остров), Android — gradle JNI-тесты (ci.yml).

### Слепые зоны

- **G1. Нет fuzz'а повреждённого входа для `meshc_dec_from_radio`.**
  Нет тестов: обрезанные LEN-длина/payload, несовпадение wire-типов,
  field-0 теги, гигантские length-varint'ы, произвольный мусор,
  вложенные повреждённые sub-сообщения (M2). «Fuzz» в проекте —
  детерминированный PRNG только по валидным значениям; ASAN/UBSAN/libFuzzer
  в CI отсутствуют (проверено по ci.yml и grep). Класс ошибок, который
  тесты ловят: регрессии формата «реальные пакеты 2.7.19» и asm-vs-ref.
  Класс, который не ловят: memory-safety на злом входе.
- **G2. LoRa-декодирование проверено частично.** main.swift:554-603
  аттестует только region/modem_preset/hop_limit (+ bluetooth, position.
  fixed). ~16 полей LoRa (bandwidth, spread_factor, coding_rate,
  frequency_offset, tx_enabled, tx_power, channel_num, override_duty_cycle,
  sx126x_rx_boosted_gain, override_frequency, pa_fan_disabled,
  ignore_incoming, ignore_mqtt, config_ok_to_mqtt, fem_lna_mode,
  serial_hal_only, transparent_mode) в направлении decode **не
  аттестованы**; сквозного round-trip «decode → re-encode → сравнение»
  (путь copy-modify-send set_lora) нет. Ошибка в любом из декодируемых
  field number молча испортила бы запись конфигурации (см. S2).
- **G3. Packed repeated uint32 (ignore_incoming) не тестирован** — и коде
  его не поддерживает (S2). Packed route покрыт (SwiftProtobuf шлёт
  repeated fixed32 packed по умолчанию — main.swift:812-836 фактически
  гоняет LEN-ветку mesh_codec.c:772-783).
- **G4. Нет тестов overflow/граничных ёмкостей** для text (~995-1005
  байт, M5), position, traceroute, admin set_channel/set_owner/set_bluetooth/
  set_lora/set_fixed_position; overflow → 0 проверен только для node-операций
  (main.c:710-713), JSON (main.c:397-400) и want_config_id-golden.
- **G5. Усечения аксессоров не протестированы**: long_name > 63, psk > 32,
  ch_name > 47, firmware_version > 31, device_id > 16, а также краевые
  cap = 0/1 для всех аксессоров (S1) и `meshc_evt_device_id_hex` при
  малом cap.
- **G6. JSON-покрытие узкое**: аттестованы только MY_INFO, NONE и
  MESH_PACKET(routing) (main.c:341-401). **NODE_INFO/CHANNEL/CONFIG/
  METADATA JSON не протестированы вообще** — а Android- JNI-мост целиком
  стоит на них (mesh_jni.c:327-345, MeshEvents.kt). Нет тестов
  экранирования (`"`, `\`, control-символы, невалидный UTF-8 — M8) и
  overflow для крупных событий (node_info с длинными строками).
- **G7. NodeInfo.snr выставляется в тесте, но не аттестован**
  (main.swift:502 `ni.snr = 7.5`; проверки 511-524 его пропускают) —
  декодирование snr (mesh_codec.c:1025-1033) не покрыто утверждением.
  `via_mqtt` (mesh_codec.c:1042-1045) тоже не аттестован.
- **G8. Батчинг нескольких payload-полей в одном FromRadio** (M3) не
  протестирован и не документирован.
- **G9. Android-CI гоняет только gradle unit-тесты JNI-конвейера**
  (ci.yml:55-77); pure-C MeshCCtests на устройстве в CI не запускается
  (собираются через MESHCT_BUILD_TESTS, но gradle-пайплайн их не гоняет —
  требует проверки, как android-сборка подключает CMake).
- **G10. Пустой/NULL-вход** `meshc_dec_from_radio` не протестирован (M12).
- **G11. Сборка x86_64 macOS не проверяется** (S3): macos-latest = arm64.
- **G12. Неканонические варинты** (`80 00` = 0 в 2 байтах; 10-байтовый с
  10-м байтом > 0x01) не протестированы; обе реализации их принимают
  одинаково (трассировано в п.2.3) — согласованная лояльность, но без
  тестового якоря поведение может «уехать» при рефакторинге asm.
- **G13. Route > 8 элементов** (обрезка, M4) не протестирован.
- **G14. Zero-copy-контракт `pkt_payload`** держится только на дисциплине
  потребителей: JNI-комментарий (mesh_jni.c:339-341) фиксирует, что UAF уже
  случался; тестов на «декодируй → освободи буфер → не читай payload» нет
  (и, строго говоря, их нельзя написать без санитайзера — см. G1).

---

## 5. Вопросы, требующие живой проверки

1. **Q1 (ключевой для S2).** Какой protobuf-рантайм firmware 2.7 использует
   для сериализации FromRadio.config и в каком виде шлёт repeated-поля
   (packed/unpacked)? Снять дамп реального `Config.lora` с ignore_incoming
   и посмотреть wire-форму поля 103. Если unpacked — S2 не реализующийся
   (но тест на packed всё равно нужен).
2. **Q2.** Реальная длина `MyNodeInfo.device_id` в 2.7 (кодек обрезает до
   16 байт, mesh_codec.c:939-941): hex из `meshc_evt_device_id_hex` в
   MeshSession.swift:1352-1358 может показать обрезанное значение.
3. **Q3.** Принимает ли firmware 2.7 text payload ~1 КБ (M5): radio MTU /
   политика отбрасывания; каков фактический лимит, который должна
   гарантировать UI-защита, если кодек пропускает ~995-1005 байт.
4. **Q4.** Поведение прошивки при `MeshPacket.priority = UNSET` (кодек поле
   не выставляет, M11): маппится ли в DEFAULT-доставку так же, как у
   официальных клиентов.
5. **Q5.** Батчит ли firmware несколько payload-полей в одном FromRadio
   (влияет на значимость M3).
6. **Q6.** Максимальные легитимные длины long_name/short_name/name
   канала/firmware_version в 2.7 — относительно порогов усечения M9
   (64/16/48/32 байта).
7. **Q7 (для M14).** Всегда ли firmware 2.7 отвечает routing-кадром
   (ACK error_reason=NONE или NAK) на admin-пакет с `want_response=true`,
   и с каким `request_id`; иначе `adminRequests`/статус зависят от
   потусторонней таймер-логики сессии.
8. **Q8.** Запускаются ли MeshCCtests на устройстве Android в
   gradle/CMake-пайплайне (G9) — от этого зависит, покрыт ли Android
   pure-C-набором или только JNI-мостом.
9. **Q9.** Нужна ли поддержка Intel Mac (S3): если да — fix с
   архитектурным guard'ом .S обязателен; если нет — зафиксировать в README.

---

## Приложение: сводка по категориям

| Категория | Критичные | Значительные | Незначительные |
|---|---|---|---|
| Буферная безопасность API | 0 | 1 (S1) | 1 (M1) |
| Полнота декодирования / данные | 0 | 1 (S2, условная) | 4 (M2, M3, M4, M7) |
| Сборка / переносимость | 0 | 1 (S3) | 0 |
| Семантика/конвенции | 0 | 0 | 6 (M5, M6, M8, M9, M10, M11) |
| Сессия (смежное) | 0 | 0 | 2 (M13, M14) |
| Прочее (контракты) | 0 | 0 | 1 (M12) |
| **Итого** | **0** | **3** | **14** |

Пробелов тестирования: 14 (G1-G14). Вопросов живой проверки: 9 (Q1-Q9).
