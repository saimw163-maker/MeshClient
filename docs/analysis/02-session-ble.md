# 02 — BLE-транспорт и сессионная машина: анализ корректности

**Дата:** 2026-12-21
**Область:** macOS-ядро `Sources/MeshClientCore/` (рабочее дерево, v0.8.0 + незакоммиченные правки), C-кодек `Sources/MeshC/`, proto-эталон `third_party/meshtastic-protobufs/`.
**Метод:** статический анализ. Поведение прошивки Meshtastic верифицировано по исходникам **v2.7.26.54e0d8d** (tarball, скачан в ходе анализа) и `develop`; официальный Python-клиент — по `meshtastic/python`. Код не запускался и не менялся.
**Важно:** в рабочем дереве ~666 незакоммиченных строк (алерты нод, «уровень приёма»/ping, muted-каналы, quick-reply, knownNodes, nodesSyncInProgress). Анализ отражает **текущее состояние кода**, а не релиз v0.8.0.

Условные обозначения: `BLE.swift` = `Sources/MeshClientCore/MeshtasticBLE.swift`, `Session.swift` = `Sources/MeshClientCore/MeshSession.swift`, `Store.swift` = `Sources/MeshClientCore/ChatStore.swift`, `codec` = `Sources/MeshC/src/mesh_codec.c`, `codec.h` = `Sources/MeshC/include/mesh_codec.h`. Ссылки на прошивку — `firmware/...:строка` (v2.7.26.54e0d8d).

---

## 1. Архитектура транспорта и сессии (кратко)

### Слои

```
SwiftUI (MeshClientApp → ContentView, @StateObject MeshSession)
   │  @Published / @EnvironmentObject
MeshSession  (@MainActor, ObservableObject)          Session.swift:15-16
   │  колбэки (Task @MainActor, [weak self])        Session.swift:240-262
MeshtasticBLE (CoreBluetooth; вся мутация на serial bleQueue)   BLE.swift:32,57
   │  Data (ToRadio↑ / FromRadio↓)
MeshC (C-кодек: enc_* → ToRadio-байты; meshc_dec_from_radio → MeshcFromRadioEvent)
   │
ChatStore (JSON, serial queue) · Notifier (UNUserNotificationCenter, singleton)
```

### BLE-состояния (`BLEState`, BLE.swift:5-12)

```
off ──poweredOn──► poweredOn ──startScanning──► scanning ──connect──► connecting
  ▲                   ▲  ▲                        │ 20с автостоп        │
  │                   │  └────────────────────────┘ (BLE.swift:119-123) ▼
  │                   └──────────────────────────────────────────── connected
  │                                                     │ disconnect/lost
  └─────────────────────── off ◄── poweredOff ── disconnected ◄──┘
                                   (авто-reconnect: Session.swift:1281-1293,
                                    3 с, без лимита и backoff — см. S1)
```

### GATT (BLE.swift:36-40; сверено с firmware/…/NimbleBluetooth.cpp:997-1023)

| Характеристика | UUID | Свойства в прошивке 2.7 | Использование клиентом |
|---|---|---|---|
| Сервис Meshtastic API | `6ba1b218-…` | — | скан по сервису (BLE.swift:116) |
| ToRadio | `f75c76d2-…` | WRITE (+WRITE_AUTHEN/ENC не в NO_PIN-режиме) | write `.withResponse`, чанки (BLE.swift:174-205) — **см. C1** |
| FromRadio (новая) | `2c55e69e-…` | **READ** (без notify!) | read-based дренаж (BLE.swift:215-236) |
| FromRadio (legacy) | `8ba2bcc2-…` | notify (старые прошивки) | notify-путь (BLE.swift:380-384) |
| FromNum | `ed9da18c-…` | NOTIFY\|READ | «дверной звонок» → kickReadLoop (BLE.swift:375-378, 408-411) |

Прошивка ставит `setMTU(517)` (firmware/…/NimbleBluetooth.cpp:832, `kPreferredBleMtu=517`:35); фактический MTU согласует центральный (macOS — автоматически, публичного API чтения MTU нет; наблюдать через `maximumWriteValueLength`).

### Сессионная машина (конфиг-цикл)

```
connected (GATT ready)                     Session.swift:1184-1206
  → requestConfig(): want_config_id=N (случайный)   Session.swift:1219-1231
  → firmware: перезапуск дампа (handleStartConfig,  firmware/…/PhoneAPI.cpp:185-188)
      дамп: my_info → deviceui → own node_info → metadata → channels →
            config → module_config → все node_info → config_complete_id=N
      (порядок зафиксирован в прошивке: PhoneAPI.cpp:252-262)
  → applyEvent(): nodes/channel/channels копятся идемпотентно (ключи — num/index)
  → config_complete: configReady=true, отмена ретраев   Session.swift:1473-1490
  → ретраи: если нет complete за 8 с — новый want_config_id, до 3 раз;
    затем «частичная конфигурация» (configReady=true)    Session.swift:1257-1279
```

Пакеты: `FromRadio read → MeshC dec → applyEvent/handlePacketEvent` (Session.swift:1297-1324, 1343-1551, 1553-1805). Корреляция по `packetID/request_id`: `pendingAcks` (статусы сообщений), `adminRequests` (ACK/NAK admin), `nodeOps` (операции над нодами + откат), `reactionPackets` (доставляция реакций), `pendingTraceroutes`/`pendingRxLevels` (+ таймаут-задачи с авто-повтором).

Потоки: все колбэки CoreBluetooth приходят на `bleQueue` (очередь, переданная в `CBCentralManager(delegate:queue:)`, BLE.swift:93) и там же мутируют состояние транспорта; `MeshSession` — `@MainActor`, колбэки проброшены через `Task { @MainActor in … }` с `[weak self]` (Session.swift:240-262). `ChatStore`/`Diagnostics` — serial-очереди (Store.swift:96, Diagnostics.swift:26).

---

## 2. Корректные решения (сделано хорошо)

1. **Read-based дренаж FromRadio соответствует новой прошивке.** В 2.7 FromRadio — только `PROPERTY_READ`, FromNum — notify-дверной звонок (firmware/…/NimbleBluetooth.cpp:1006-1008); клиент читает до пустого ответа (BLE.swift:418-423, 435-438) — та же модель, что у официального Python-клиента (`ble_interface.py`, чтение до пустого + FROMNUM notify). Legacy-ветка notify (8ba2bcc2) сохранена для старых прошивок (BLE.swift:379-384, 414-421).

2. **Первый read намеренно не запускается сразу** (BLE.swift:388-392) — верно: прошивка блокирует `onRead` до ~20 с при пустой очереди (firmware/…/NimbleBluetooth.cpp:467-525, цикл `tries < 4000` × 5 мс), и write с `want_config_id` встал бы в очереди ATT за этим read. Комментарий в коде точно описывает поведение прошивки.

3. **Все номера полей proto сверены с эталоном — расхождений нет.** Проверены: MeshPacket (from=1 f32, to=2 f32, channel=3, decoded=4, id=6 f32, rx_snr=8, hop_limit=9, want_ack=10, rx_rssi=12), Data (portnum=1, payload=2, want_response=3, request_id=6 f32, reply_id=7 f32, emoji=8 f32), FromRadio (packet=2, my_info=3, node_info=4, config=5, config_complete_id=7, channel=10, metadata=13), NodeInfo (num=1, user=2, position=3, snr=4, last_heard=5 f32, device_metrics=6, channel=7, via_mqtt=8, hops_away=9), User (id=1, long_name=2, short_name=3, hw_model=5, role=7), MyNodeInfo (my_node_num=1, reboot_count=8, device_id=12, firmware_edition=14, nodedb_count=15), Channel (index=1, settings=2, role=3), ChannelSettings (psk=2, name=3), Config (position=2, lora=6, bluetooth=7), LoRaConfig (1-15, 103-108), BluetoothConfig (enabled=1, mode=2, fixed_pin=3; PairingMode 0/1/2), Position (latitude_i=1 sfixed32, longitude_i=2, altitude=3, time=4), Routing (error_reason=3), AdminMessage (set_owner=32, set_channel=33, set_config=34, remove_by_nodenum=38, favorite=39/40, fixed_position=41/42, ignored=47/48, muted=49). Wire-типы (fixed32 vs varint, sfixed32) тоже совпадают (codec:30-61, 81-105, 1254-1359).

4. **Корреляция admin ACK/NAK через ROUTING_APP + request_id — ровно семантика прошивки.** `AdminModule` отвечает через `allocErrorResponse` → `allocAckNak`, которая ставит `portnum=ROUTING_APP` и `decoded.request_id=idFrom` (firmware/…/MeshModule.cpp:48-86); `setReplyTo` копирует `want_ack` запроса в ответ (MeshModule.cpp:233-245). Клиент ищет `adminRequests[requestID]` в ветке ROUTING (Session.swift:1636-1647) — корректно. Локальный admin (from==0 по BLE) доверенный, passkey не нужен — подтверждается кодом прошивки (AdminModule: авторизация требуется только для удалённых/PKI-запросов).

5. **Traceroute закодирован правильно.** `want_ack=true` в запросе обязательно — прошивка копирует его в ответ через `setReplyTo` (комментарий codec:130-136 дословно совпадает с MeshModule.cpp:240-241); ответ — TRACEROUTE_APP с `request_id` (=id запроса) и RouteDiscovery.route; пустой route валиден («прямое соединение», codec:860-863). `hop_limit` из LoRa-конфига с fallback 7 и обоснованием «0 = только прямым соседям» (Session.swift:1996-2001) — верно; прошивка вдобавок сама апгрейдит traceroute-запрос до `want_ack=true` (firmware/…/PhoneAPI.cpp:862-866). Таймаут масштабируется размером сети (Session.swift:1955-1957) — разумно для multi-hop.

6. **«Уровень приёма» (ping) семантически точен.** `Data.want_response` + `want_ack` (Session.swift:2212-2213); implicit ACK своей рации (from=0/своя нода) не завершает запрос (Session.swift:1659-1664) — согласуется с механизмом implicit ACK в прошивке (firmware/…/FloodingRouter.cpp:44-54); NAK от самой ноды (NO_RESPONSE=8, «нет сервиса отвечать») трактуется как «ноду услышали» (Session.swift:1668-1675) — верно по комментарии proto (`NO_RESPONSE`: reached destination, no service wants to respond). Различение «пакет ретранслирован, но не ответил» vs «офлайн» через `rxLevelPropagationSeen` — хорошая диагностика (Session.swift:2253-2268).

7. **POSITION_APP-семантика выдержана.** Позиция отправителя обновляется всегда (Session.swift:1831-1837); (0,0) = «null island» пропускается (Session.swift:1826, Models.swift:75-78); дедуп 5 минут по (node, lat_i, lon_i) против дублей MQTT+LoRa (Session.swift:1850-1856); broadcast-рассылки каналов скрыты по умолчанию — как в официальном клиенте (Session.swift:1845-1849); личные позиции всегда видны. Жёсткая фиксация ручной позиции последовательна во всех точках (my_info Session.swift:1371-1376, node_info 1393-1414, POSITION_APP 1748-1756).

8. **PSK действительно не персистится.** `ChatArchive` не содержит полей каналов/PSK (Store.swift:5-48); `persist()` не сохраняет `channels` (Session.swift:2393-2408); в логах — только `pskSize` (Session.swift:1471); ChannelEditorView не логирует введённый PSK. Обещание README.md:300-301 / SECURITY.md:27 на стороне macOS выполнено (исключение — краевые случаи hex-дампов, см. M1). Шифрование целиком на прошивке, клиент шлёт decoded payload открытым текстом (Session.swift:13-14) — корректно для BLE-подключения.

9. **Конфиг-дамп идемпотентен, ретраи согласованы с прошивкой.** Узлы/каналы ключуются по num/index — повторный дамп не дублирует (Session.swift:1379, 1465). Новый `want_config_id` заставляет прошивку **перезапустить** дамп (handleStartConfig, firmware/…/PhoneAPI.cpp:185-188, 76-86), а `config_complete_id` эхоит последний nonce (PhoneAPI.cpp:626-627) — поэтому ретрай-через-8-с не порождает двух параллельных дампов, а честно перезапускает один. `config_complete_id` в логе сверяется с ожидаемым (Session.swift:1474).

10. **Копируй-измени-отправь для set_config корректен.** `handleSetConfig` в прошивке — oneof: одна секция на сообщение, остальные не трогаются (firmware/…/AdminModule.cpp:633-700, `switch (c.which_payload_variant)`), поэтому `setBluetoothPairing` (Config{bluetooth}) и `setLoRa` (Config{lora}) не затирают другие секции. Внутри секции прошивка заменяет её целиком, поэтому «опускание нулевых полей» (codec:342-393) эквивалентно «отправить нули» (proto3 default). Полный набор LoRa-полей клиент действительно носит (Session.swift:866-890, RadioLoraInfo Models.swift:308-368).

11. **Потокобезопасность транспорта чистая.** Все мутации `MeshtasticBLE` (state, discovered, writeQueue, pendingChunks, wantDrain, readInFlight, probeScheduled) — только на `bleQueue`; delegate-колбэки CoreBluetooth приходят туда же (очередь задана в `CBCentralManager(delegate:queue:)`). `MeshSession` — целиком `@MainActor`; мостики `Task { @MainActor }` сохраняют порядок (серийная очередь-продюсер). **Циклов удержания не найдено:** все колбэки и Task-задачи захватывают `[weak self]` (Session.swift:210, 229-262, 654, 762, 1244, 1259, 1284, 2029, 2232). Таймеры алертов/ретраев отменяются при disconnect (Session.swift:1208-1209). `Diagnostics` был исправлен с параллельной записи на serial-очередь (Diagnostics.swift:23-26) — гонка перемешивания строк закрыта.

12. **Оптимистичный UI с откатом по NAK** для операций над нодами (Session.swift:1071-1107) и реакций (Session.swift:2485-2490, 2536-2544); `remove` коммитится только по ACK (Session.swift:1110-1115) — корректно, т.к. удаление необратимо на рации.

13. **Совместимость с rate-limit прошивки (частичная).** Авто-повтор traceroute через ≥30 с (таймаут 30-90 с) проходит 30-секундный троттл прошивки по portnum (firmware/…/PhoneAPI.cpp:828-834); случайные packetID безопасны против `wasSeenRecently`-дедупа (PhoneAPI.cpp:823). (Полная картина троттлинга — см. S10.)

14. **Тесты кодека — кросс-валидация MeshC ↔ SwiftProtobuf на перехваченных пакетах прошивки** (`Tests/MeshCTests/main.swift`: want_config/text/broadcast/admin/reply/routing/position/telemetry/traceroute/rx-level/reaction-роадтрипы, decoded-ошибки, незнакомые поля пропускаются) — сильная страховка парсера.

15. **Классификация pairing-ошибок** (код 133/2/8/9 + текст pairing/authentication/encryption → подсказка «удалите устройство из настроек Bluetooth», BLE.swift:256-272) — практически полезно; 133 — классический «encryption/pairing»-код CoreBluetooth.

---

## 3. Проблемы

### Критические

#### C1. Чанкинг ToRadio не переассемблируется прошивкой → длиннные сообщения теряются молча

**Где:** BLE.swift:69-73 (очередь записи), 174-205 (`pumpWriteQueue`/`writePendingChunk`), 204 (`writeValue … .withResponse`); прошивка: firmware/…/NimbleBluetooth.cpp:415-465 (`onWrite`: каждый write — отдельный ToRadio в `fromPhoneQueue`) и firmware/…/PhoneAPI.cpp:181-241 (`pb_decode` каждого элемента; при неудаче — `LOG_ERROR("Error: ignore malformed toradio")`, строка 240).

**Сценарий.** Клиент режет ToRadio на чанки `maximumWriteValueLength(withResponse) − 3` (фактически MTU−6, см. M6) и пишет их последовательно. Прошивка трактует **каждый write как полный ToRadio**: первый чанк — обрезанный protobuf (поле `packet` с длиной больше остатка) → `pb_decode` падает → «ignore malformed toradio»; остальные чанки — то же самое. Пакет не уходит в mesh, NAK клиенту не приходит, в его логе только «ToRadio chunk written OK» (ATT-запись прошла). **Тихая потеря сообщения.**

Официальный Python-клиент пишет весь сериализованный ToRadio **одним** `write_gatt_char` (meshtastic/python/…/ble_interface.py, `_sendToRadioImpl`) и полагается на большой согласованный MTU — чанкинга нет. Прошивка 2.7/2.8/develop переассемблировки не делает (проверено в v2.7.26.54e0d8d и develop).

**Где именно ломается.** ToRadio текстового сообщения ≈ 30 + len(text) байт. Практический лимит LoRa-пакета — 255 байт на эфире (firmware/…/RadioInterface.h:20 `MAX_LORA_PAYLOAD_LEN=255`; Router.cpp:630-631 `TOO_LARGE`), т.е. валидные сообщения — примерно ≤ ~220 байт текста:
- MTU 185 (чанк 179): текст ~145-220 байт **режется на чанки и теряется молча** — хотя прошивка такое сообщение бы приняла;
- MTU 517 (чанк 511): ни одно валидное сообщение не чанкуется — баг «спит»;
- `MESHC_MAX_MSG_LEN=1024` (codec.h:18) позволяет кодировать сообщения ~1000 байт — они теряются всегда (и без чанкинга тоже упёрлись бы в TOO_LARGE, но иначе: с явным NAK, а не с тишиной).

Дополнительно: в прошивке есть дедуп write-запросов `memcmp(lastToRadio, val, val.length())` (NimbleBluetooth.cpp:433) — короткий write, совпадающий с префиксом предыдущего, отбрасывается как «дубликат» (краевой случай для чанков).

**Фикс.** Не чанковать: писать ToRadio одним `writeValue` (как официальный клиент); при ошибке записи (пакет больше MTU) — surfaced-ошибка в `onError`/lastError, а не тишина. Опционально: перед первой записью логировать `maximumWriteValueLength` (сейчас не логируется — «требует проверки» фактического MTU на macOS). Для сообщений > практического LoRa-лимента — заранее предупреждать пользователя (прошивка ответит NAK TOO_LARGE=7, клиент его уже показывает как «пакет слишком большой», Models.swift:434).

**Статус:** критично по природе (тихая потеря данных в поддерживаемом сценарии), но **степень зависит от согласованного MTU** — см. чек-лист L1. На адаптерах с MTU 517+ баг может быть латентным.

---

### Значительные

#### S1. Авто-reconnect: бесконечный цикл без бэкoffа и лимита

**Где:** Session.swift:1281-1293 (`scheduleReconnect`: 3 с → `ble.connect`), 1184-1216 (`handleConnectionChanged(false)` → `scheduleReconnect`), BLE.swift:315-320 (`didFailToConnect` → `onConnectionChanged(false)`).

**Сценарий.** Пользователь подключается к выключенной/недоступной рации: `connect` → `didFailToConnect` → `onConnectionChanged(false)` → reconnect через 3 с → снова fail → … **Бесконечно**, покаapp жив, т.к. `lastConnectedDevice` очищается только явным `disconnect()` (Session.swift:292-294). Каждый цикл: `reportError` → lastError/statusText (шторм ошибок в UI), `state=.connecting` → «Подключение…» затирает «Переподключаюсь…» (Session.swift:1175-1176), фоновая активность BLE. Также: если в момент reconnect Bluetooth выключен, `ble.connect` молча выходит по guard (BLE.swift:137) — и **ретрай не перепланируется**; при возврате Bluetooth в poweredOn авто-reconnect не возобновляется (нет подписки на это событие в Session).

**Фикс.** Ограничить число попыток / экспоненциальный бэкoff (3/6/12/30 с, максимум N) или терминальное состояние «устройство недоступно — повторить вручную»; не считать `didFailToConnect` по вине пользователя отдельным триггером, если уже идёт reconnect-цепочка; перепланировать при возвращении `poweredOn`.

#### S2. Read-watchdog (8 с) короче блокировки onRead прошивки (~20 с) + пробник 4 с → наведение read-бэклога на idle-соединении

**Где:** BLE.swift:82 (`readTimeout=8`), 215-231 (watchdog в `drainStep`), 238-254 (пробник 4 с), 388-392 (комментарий о ~20-секундной блокировке); прошивка: firmware/…/NimbleBluetooth.cpp:467-525 (`onRead` ждёт данные до `tries=4000`×5 мс ≈ 20 с, затем «giving up and returning 0-size response», строки 498-525).

**Сценарий.** Idle-соединение (очередь FromRadio пуста): read #1 уходит в ~20-секундное ожидание прошивки; пробник на +4 с — no-op (`readInFlight`); на +8 с watchdog сбрасывает `readInFlight` и отправляет read #2 (ещё один outstanding ATT-read); на +12…+16 с — read #3 и т.д. Клиент порождает новый read каждые ~8-12 с, прошивка обрабатывает по одному за ~20 с → **бэклог outstanding reads растёт**; NimBLE-задача прошивки всё это время занята циклами onRead — та же задача обслуживает ATT-write (ToRadio) и другие операции, поэтому отправка сообщения после idle может задерживаться до ~20 с и более (в зависимости от поведения CoreBluetooth: либо клиент-side сериализация read-запросов, либо сетевой бэклог — **требует живой проверки**, L2). Сам комментарий BLE.swift:388-391 признаёт, что «write стоит в очереди ATT за read» — пробник воссоздаёт ровно эту ситуацию периодически.

**Фикс.** `readTimeout` > 20 с (напр. 25-30 с) ИЛИ пробник не должен форсировать read, пока `readInFlight` молuже максимального времени прошивки; альтернатива — не читать «впустую»: полагаться на FromNum-notify, а пробник использовать только как recover-after-timeout (напр., если notify не приходил > 60 с при known-трафике).

**Статус:** требует живой проверки (L2): в `diagnostics.log` смотреть частоту строк «read watchdog» на idle-соединении и отзывчивость рации при отправке сообщения после простоя. Если CoreBluetooth сериализует reads клиент-side, симптом — задержка отправки; если нет — рост беклога.

#### S3. Алерт «новая нода в сети» фактически не работает между дампaми; lastHeard стареет → ложные алерты «не слышна»

**Где (клиент):** Session.swift:1445-1452 (alert по `knownNodes.insert(...).inserted && configReady`), 1388-1390 (lastHeard только из node_info), 1553-1607 (TEXT_MESSAGE **не обновляет** `nodes[from].lastHeard`), 1799-1803 (пакеты portnum 4 NODEINFO_APP **молча игнорируются**); прошивка: firmware/…/src/modules/RoutingModule.cpp:36-39 (телефону доставляются **все broadcast**-пакеты и unicast-себе: `isBroadcast(mp.to) || isToUs(&mp)`), firmware/…/PhoneAPI.cpp:665-694 (`nodeInfoQueue` — только prefetch дампа; вне дампа FromRadio.node_info не отправляется), firmware/…/src/mesh/MeshService.cpp:97-113 (при услышанной новой ноде рация шлёт NodeInfo — это broadcast-пакет, который доходит до телефона как FromRadio.packet portnum 4).

**Сценарий.** После начального дампа прошивка **не отправляет** `FromRadio.node_info` вне дампов (единственный exception — user-profile-изменения как NODEINFO_APP mesh-пакет, firmware/…/NodeInfoModule.cpp:61-69). При этом NODEINFO_APP **broadcast**-пакеты (периодические nodeinfo всех нод + ответы на «услышал новую ноду») телефону доставляются — но клиент их отбрасывает (Session.swift:1800-1802: portnum 4 намеренно не логируется и не обрабатывается). Следствия:
1. **«Новая нода в сети»** не сработает: после `configReady` событий `MESHC_EVT_NODE_INFO` не возникает (данных просто не приходит) — фича из незакоммиченных правок мертва в рантайме (требует подтверждения на устройстве, L5 — вдруг я пропустил путь отправки).
2. **lastHeard стареет**: у нод, которые шлют только текст (не POSITION_APP), `lastHeard` фиксируется только на дампе → алерт «не слышна N часов» (Session.swift:631-642) сработает на **активную** ноду. Позиции/rx-level ping обновляют lastHeard (Session.swift:1835, 2293), текст — нет.

**Фикс.** (а) В `handlePacketEvent` обновлять `nodes[pkt_from].lastHeard = Date()` для **всех** входящих пакетов от известной/неизвестной ноды; (б) обрабатывать NODEINFO_APP mesh-пакеты (portnum 4): парсить payload как User (в MeshC есть `parse_user`, но он не экспонирован для mesh-пакетов — нужно расширение codec) → обновлять имя/lastHeard и гонять ту же knownNodes-логику; (в) как временная мера — триггерить `refreshNodes()` по таймеру (напр., раз в 10-15 мин), чтобы дамп обновлял базу.

#### S4. Шторм алертов батареи/«не слышна» при первом дампе

**Где:** Session.swift:1439 (`evaluateNodeAlerts()` на каждом NODE_INFO), 614-644 (guard только `alertsEnabled, state == .connected` — **без** `configReady`).

**Сценарий.** Первое подключение к сети с 100+ нодами: дамп льёт node_info; каждый вызов `evaluateNodeAlerts` сканирует всю accumulating-базу; все ноды с батареей ≤ порога и «не слышанными» дольше порога **одновременно** fires → шторм уведомлений сразу после подключения. Несогласовано с设计上: алерт «новая нода» в это же время намеренно подавляется до `config_complete` (Session.swift:1445-1451, 1486-1489).

**Фикс.** Подавлять battery/notHeard-алерты до первого `config_complete` (или копить и показывать одну сводку «N нод с низким зарядом»).

#### S5. Реакции в каналы отправляются с `want_ack=true` → потенциальный ACK-шторм

**Где:** Session.swift:2471 (`msg.want_ack = true` безусловно в `sendReactionPacket`) vs Session.swift:1129-1139 (текст в канал: `want_ack=false`, комментарий «подтверждения от всех нод затопили бы сеть») и 441-444 (позиция в канал: `wantAck: false`).

**Сценарий.** Реакция в групповой чат (to=broadcast) с `want_ack=true` — нарушает собственную политику проекта «broadcast без ACK». В загруженном канале это N ACK-пакетов в эфир на одну реакцию + засорение `pendingAcks`-корреляции у клиента (первый ACK разрешит `reactionPackets`, остальные — «routing без трекинга», Session.swift:1727). Точное поведение прошивки (ACK-ит ли она broadcast-пакеты с want_ack) — **требует проверки** (L6), но несогласованность с кодом проекта сама по себе дефект.

**Фикс.** `msg.want_ack = (to != MESHC_BROADCAST_ADDR)`.

#### S6. Ошибка записи ToRadio оставляет сообщение навсегда в статусе «отправляется»

**Где:** BLE.swift:441-449 (`didWriteValueFor` с ошибкой → `isWriting=false`, чанки сброшены, в сессию ничего не сообщается, кроме `onError`→lastError/statusText); Session.swift:341-352 (сообщение уже добавлено в историю со статусом `.sending` и `pendingAcks[packetID]`).

**Сценарий.** ATT-запись не прошла (разрыв в момент отправки, переполнение очереди, ошибка контроллера): пакет **не ушёл** в рацию → NAK не придёт никогда → «⏳» висит вечно (тот самый симптом, от которого защищаются `isSelf`-ветки, Session.swift:312-315). `writeQueue` при этом сохраняет остаток — следующая `send()` его добьёт, но конкретное сообщение уже «потеряно» без статуса.

**Фикс.** Пробросить ошибку записи в сессию (колбэк) и помечать соответствующие `pendingAcks`-сообщения как `.failed` (или делать один retry, затем failed).

#### S7. Fallback на SwiftProtobuf заявлен, но отсутствует; строгий парсер отбрасывает пакет молча

**Где:** Session.swift:1295-1296 (комментарий «При ошибке разбора — fallback на SwiftProtobuf (с логом)») vs 1320-1323 (по факту: лог + hex 48 байт + **пакет отброшен**); `MeshtasticProto`-таргет используется только в тестах (Package.swift:10-13). Строгость MeshC: несовпадение wire-типа у известного поля → `return false` (codec:534, 541, 548, 575, 803, 815, 821, 825, 829 и др.) → весь пакет отбрасывается.

**Сценарий.** Любая форма FromRadio, не разбираемая MeshC (новый вариант сообщения с неожиданным wire-типом, повреждение, будущая версия прошивки), молча теряется: ни события, ни fallback, ни уведомления пользователя — только строка в diagnostics.log. Комментарий вводит в заблуждение (обещанного fallback нет).

**Фикс.** Либо реализовать fallback (SwiftProtobuf уже есть в зависимостях), либо исправить комментарий; как минимум — считать и логировать счётчик отброшенных пакетов и показывать его в DiagnosticLogView.

#### S8. `connect()` не отменяет предыдущее подключение → гонка нескольких периферий (латентно)

**Где:** BLE.swift:135-149 (`connect` перезаписывает `peripheral`/`delegate`, не вызывая `cancelPeripheralConnection` для старого); BLE.swift:322-336 (`didDisconnectPeripheral` **любого** периферийала чистит общие `toRadioChar/fromRadioChar` и ставит `state=.disconnected`).

**Сценарий.** Подключиться к B, не отключившись от A (UI сейчас не даёт: список устройств скрыт при `state == .connected`, ContentView.swift:537; кнопка поиска — только в disconnected-состояниях, ContentView.swift:528-535). Если всё же достижимо (гонка UI/будущие фичи): A остаётся подключённой с тем же delegate; поздний `didDisconnect(A)` обнуляет характеристики **живого** соединения B и переводит сессию в `.disconnected`, тогда как BLE-канал B жив → отправка сообщений молча дропается (BLE.swift:161-163), авто-reconnect стартует от имени B… Состояние «одна периферия» не защищено инвариантом.

**Фикс.** В `connect()`: если `peripheral != nil && peripheral !== device.peripheral` — сначала `cancelPeripheralConnection(old)` (и дождаться `didDisconnect`, либо игнорировать его по identity-проверке: `guard peripheral === p` в `didDisconnectPeripheral`).

#### S9. Нет клиентского учёта rate-limit прошивки: текст (2 с), позиция (10 с), traceroute (30 с)

**Где (прошивка):** firmware/…/PhoneAPI.cpp:828-858: TRACEROUTE_APP — 1 раз/30 с (иначе уведомление + queueStatus, молча для клиента); POSITION_APP/WAYPOINT/ALERT/TELEMETRY — 1 раз/10 с (уведомление **закомментировано**, строка 849 — для клиента вообще тишина, кроме queueStatus, который клиент не читает); TEXT_MESSAGE_APP — 1 раз/2 с (приходит NAK `RATE_LIMIT_EXCEEDED=38`, строки 853-858). **Где (клиент):** нет throttling в `sendText` (Session.swift:304), `sendPosition` (384, 427), `sendRxLevelRequest` (2178); `routingErrorText` не знает коды 32-39 (Models.swift:426-439) → NAK 38 показывается как «ошибка 38»; ClientNotification (FromRadio field 16) и queueStatus (field 11) декодером пропускаются (codec:1352-1354) и клиентом не обрабатываются.

**Сценарии.** (1) Два текстовых сообщения менее чем через 2 с → второе падает с нечитаемой «ошибка 38». (2) Отправка геопозиции и ping-запрос («уровень приёма») в пределах 10 с → **второй пакет молча отброшен прошивкой**; клиент ждёт таймаут (30-90 с) и показывает «нода, похоже, офлайн» — ложный диагноз. (3) Ручной повтор traceroute < 30 с → молчаливый сброс, клиент висит до таймаута. Троттлинг — **per portnum, не per destination**: ping ноды A, затем ноды B < 10 с → B отброшен.

**Фикс.** (а) Клиентский throttle по portnum с теми же окнами (или очередь с задержкой); (б) тексты для кодов 32-39 в `routingErrorText` («превышен лимит частоты запросов — повторите позже»); (в) обработка ClientNotification/queueStatus хотя бы для логов диагностики.

---

### Незначительные

#### M1. Hex-дампы могут записать PSK/payload в diagnostics.log (краевые случаи) — нарушение абсолютного обещания

**Где:** BLE.swift:425-429 (чтения FromRadio ≤ 24 байт логируются hex-дампом); Session.swift:1320-1323 (не разобранная Decoding-пакет — первые 48 байт hex). Обещание: README.md:300-301 «на диск PSK не пишутся и не логируются», SECURITY.md:27.

**Сценарий.** FromRadio для канала index=0 с 16-байтовым PSK и пустым именем ≈ 24 байта → попадает под hex-дамп → **байты PSK в diagnostics.log**. Аналогично: decode-failure маленького пакета зальёт payload (в т.ч. текст сообщения) в лог. Для обычных каналов (> 24 байт) и нормального пути не срабатывает; 1-байтовый «default PSK» — публичная константа.

**Фикс.** Не логировать hex FromRadio.channel целиком (или маскировать поле psk); в failed-packet дампе пропускать bytes payload-полей или ограничиваться заголовком.

#### M2. ChatStore: повреждённый файл = тихая потеря истории; нет версии схемы

**Где:** Store.swift:120-174 (`load`: если не декодировался ни новый, ни legacy формат → пустой `LoadedArchive()` без бэкапа/карензина); Store.swift:5-48 (нет поля `version`); запись атомарна (`.atomic`, Store.swift:210) — риск снижения, но не устранён (disk full, внешнее редактирование, частичная запись сторонним инструментом).

**Фикс.** Хранить копию последнего удачного файла (`chats.json.bak`) и при провале декода пробовать её; при провале обоих — переименовать повреждённый в `chats.json.corrupt-<date>` и стартовать с пустым (с уведомлением в UI); добавить `version` для будущих миграций.

#### M3. Корреляционные карты и таймаут-задачи не чистятся при disconnect/reconnect

**Где:** Session.swift:1207-1215 (`handleConnectionChanged(false)`: отменяются только configRetry/alertTimer/nodeDbRefreshTimeout); `pendingAcks` (164), `adminRequests` (171), `nodeOps` (175), `reactionPackets` (173), `pendingTraceroutes` (139), `pendingRxLevels` (141), `rxLevelTimeoutTasks`/`tracerouteTimeoutTasks` (143, 162), `rxLevelAttempts`/`tracerouteAttempts` (147, 157), `rxLevelPropagationSeen` (151).

**Сценарий.** Disconnect во время traceroute/ping/admin-операции: записи остаются; после reconnect таймаут-задачи (если не отменены) сработают по старому и выставят ошибки на ноды; редкий поздний ACK из старой сессии может ошибочно обновить статус нового сообщения (коллизия packetID маловероятна, но state leaking — да). Память растёт ограниченно (число операций за сессию).

**Фикс.** В `handleConnectionChanged(false)` очищать все корреляционные словари и отменять timeout-задачи (и `rxLevelPropagationSeen`/`attempts`).

#### M4. Дедуп-состояния алертов и позиций никогда не чистятся; после reconnect — устаревшая дедупликация

**Где:** Session.swift:73-74 (`alertedBattery`/`alertedNotHeard`), 169 (`lastPositionMessages`); `nodes.removeAll()` при reconnect (Session.swift:1196) не синхронизирует эти множества.

**Сценарий.** Нода с низким зарядом заalertена; reconnect; нода снова в базе с тем же зарядом — **повторного алерта не будет** (запись в `alertedBattery` пережила очистку нод); «перезарядка» снимает запись только при `lvl > threshold` внутри итерации (Session.swift:626-628). Рост памяти ограничен числом нод (терпимо), но семантика дедупа после reconnect нарушена.

**Фикс.** Чистить `alertedBattery`/`alertedNotHeard` (и, возможно, `lastPositionMessages`) при `handleConnectionChanged(true)` вместе с `nodes.removeAll()`.

#### M5. `applyTracerouteResponse` не сверяет request_id и принимает входящий traceroute-запрос за ответ

**Где:** Session.swift:2085-2116: любой TRACEROUTE_APP-пакет (codec ставит `has_route_discovery=true` всегда, codec:858-864) траккуется как RouteDiscovery-ответ: `nodeNum = pkt_from`, маршрут пишется на эту ноду, **все** pending-запросы к этой ноде снимаются (2101), таймаут отменяется, шлётся уведомление «Маршрут построен» (2112-2115). Прошивка доставляет телефону и входящие unicast-запросы к своей ноде (RoutingModule.cpp:36-39 `isToUs`), т.е. traceroute-запрос **от другого клиента к нашей ноде** будет прочитан как ответ.

**Сценарий.** Другая нода трассирует маршрут до нашей рации → клиент показывает фиктивный маршрут на ноду-инициатора и посылает «Маршрут построен»; если у клиента был pending traceroute к этой ноде — он ложно закрывается. Также при двух параллельных запросах к одной ноде (см. M11) ответ снимет оба.

**Фикс.** Требовать `pkt_request_id != 0` и совпадение с одним из `pendingTraceroutes`; отличать запрос (пустой route + want_response) от ответа.

#### M6. Размер чанка — двойное вычитание ATT-заголовка

**Где:** BLE.swift:178: `maximumWriteValueLength(for: .withResponse)` уже возвращает MTU−3; ещё −3 → чанки MTU−6. Косметика (больше чанков), но актуально для C1/M6-фикса: при отказе от чанкинга вопрос исчезает.

#### M7. Нет heartbeat — прошивка не получает keepalive от клиента

**Где:** клиент никогда не шлёт `ToRadio.heartbeat` (прошивка поддерживает: firmware/…/PhoneAPI.cpp:214-232 — heartbeat nonce=0 → queueStatus-ответ, nonce=1 → принудительный nodeinfo-broadcast; также любой ToRadio дёргает `powerFSM.trigger(EVENT_CONTACT_FROM_PHONE)`, PhoneAPI.cpp:177).

**Следствие.** На battery-нодах рация может уснуть/уйти в deep sleep при долгом простое (BLE-соединение само по себе её будит лишь частично); клиент также лишается queueStatus-фидбэка и механизма «nodeinfo ping». **Требует проверки** на реальной battery-рации (L7).

**Фикс.** Периодический `ToRadio{heartbeat}` (напр., раз в 5 мин) через существующий `ble.send`; опционально обработка queueStatus в диагностике.

#### M8. Машина состояния сканирования хрупка

**Где:** BLE.swift:110-125: `startScanning` пишет `state=.scanning` **без проверки** текущего состояния (при connected затёр бы `.connected`; UI не даёт — ContentView.swift:528-535, но инвариант не защищён); автостоп-таймер 20 с (119-123) при повторном `startScanning` создаёт второй таймер, который может раньше времени остановить скан; `stopScanning` (127-133) ставит `.poweredOn` даже если это не текущая ветка. Additionally: `discovered.removeAll()` (114) обнуляет список при каждом скане (мерцание UI).

**Фикс.** Guard: скан только из `.poweredOn`/`.disconnected`; хранить generation-счётчик скана для автостопа; не трогать `state`, если уже connected.

#### M9. Badge приложения никогда не сбрасывается

**Где:** Notifier.swift:70-72 (`content.badge = totalUnread`); сброса badge нет нигде (grep по проекту). Badge «залипает» на последнем показанном значении.

**Фикс.** `UNUserNotificationCenter.current().setBadgeCount(0)` при открытии приложения/сбросе непрочитанных.

#### M10. `persist()` на каждое сообщение — write amplification

**Где:** Session.swift:2362-2377 (`appendMessage`/`appendChannelMessage` → `persist()`), Store.swift:188-211 (полная перекомпиляция архива + атомарная запись каждого раза). В активном канале (частые сообщения, 500-сообщенный limit на разговор) — постоянная запись всего JSON (сотни КБ). Работает, но шумно для диска.

**Фикс.** Дебаунс persist (напр., 1-2 с) либо инкрементальные сохранения; хотя бы неpersist-ить на каждое входящее, а батчить.

#### M11. `sendTraceroute` без защиты от параллельных запросов к одной ноде

**Где:** Session.swift:1983-1990: повторный вызов создаёт второй packetID и второй таймаут, не проверяя `pendingTraceroutes`/`traceroutePending` для этой ноды. Вcombination с M5 (ответ снимает все pending к ноде) — гонка состояний. Плюс: ручной повтор < 30 с молча отбрасывается прошивкой (S9).

**Фикс.** Guard `if tracerouteTimeoutTasks[nodeNum] != nil || pendingTraceroutes.contains(where: {$0.value == nodeNum}) { return }` + блокировка кнопки в UI (проверить — см. L8).

#### M12. Входящие TEXT_MESSAGE не дедуплицируются по packet id

**Где:** Session.swift:1553-1607 — нет проверки «этот packet id уже добавлен». Позиции дедуплицируются (5 мин, Session.swift:1850-1856) именно из-за дублей доставки MQTT+LoRa. Прошивка дедупит входящие (`shouldFilterReceived`, firmware/…/FloodingRouter.cpp:38-54 «Ignore dupe incoming msg»), поэтому дубли unlikely — **требует проверки** при включённом MQTT-канале (L9).

#### M13. Формат tapback: флаг `Data.emoji=1` vs кодпоинт — интероп не проверен

**Где:** Session.swift:2475 (`msg.emoji_flag = 1`, payload — текст эмодзи), детект входящих: `pkt_emoji_flag != 0 && pkt_reply_id != 0` (Session.swift:1564). Proto-комментарий `Data.emoji` («If true, then what is in the payload should be treated as an emoji», third_party/…/mesh.proto) поддерживает флаг-интерпретацию; однако клиенты, кладущие **кодпоинт** в `Data.emoji` и оставляющие payload пустым, дадут здесь реакцию с пустым текстом (`String(data: Data())` = "" → пустой чип). Официальные клиенты (Android/iOS/web) не сверены — **требует живой проверки** (L10). `removeMyReaction` локальный — задокументировано и-parity с Android (Session.swift:2546-2548) — ок.

#### M14. `config_complete_id` не сверяется с `wantConfigID`

**Где:** Session.swift:1473-1490: `configReady=true` по **любому** config_complete; id только логируется (1474). Практически безопасно (прошивка перезапускает дамп на новый nonce и эхоит последний, PhoneAPI.cpp:185-188, 626-627), но инвариант не защищён: поздний/чужой complete (или будущая прошивка с другим поведением) преждевременно закроет ретраи и включит «готов».

**Фикс.** `guard evt.config_complete_id == wantConfigID else { log; return }`.

#### M15. Лимиты имён в UI не паритет с прошивкой

**Где:** DeviceSettingsView.swift:44-60: long_name до 40 символов, short до 4; сообщение «прошивка отклонит». Фактически прошивка **обрезает** (User.long_name: «Limited to 24 bytes of UTF-8… devices truncate them», third_party/…/mesh.proto User), short_name — «ideally two characters». Не ошибкаtransporta, но пользователь получит усечённое имя без предупреждения.

#### M16. `meshc_dec_from_radio`:multi-field FromRadio → обрабатывается только последнее поле

**Где:** codec:1293-1357: цикл по полям перезаписывает `evt->type`; если в одном FromRadio несколько variant-полей — выживет последнее. Прошивка шлёт по одному variant на сообщение (PhoneAPI.cpp: `memset(fromRadioScratch)` + один tag), так что на практике не manifests; robustness-заметка для парсера.

#### M17. Прочая косметика

- `statusText` — last-writer-wins между handleStateChange/scheduleReconnect/admin/traceroute (Session.swift:1170-1181, 1289, 740, 2077): «Переподключаюсь…» затирается «Подключение…» — косметически сбивчиво.
- `configPacketsReceived` не сбрасывается при ретраях дампа (Session.swift:1257-1279) — счётчик прогресса растёт через несколько дампов.
- `sendText` при `myNodeNum == 0` (до my_info) пишет `fromNode: 0` в историю (Session.swift:344) — косметика.
- В прошивке дедуп write `memcmp(lastToRadio, val, val.length())` сравнивает только длину **нового** write (NimbleBluetooth.cpp:433) — короткий write-префикс предыдущего отбрасывается как дубликат; клиент его не достигает (случайные packetID), informational.
- State restoration между запусками приложения отсутствует (только in-session авто-reconnect): `lastConnectedDevice` — в памяти (Session.swift:177); при старте нужен ручной скан. Это похоже на осознанное решение (README: «Поиск раций… и подключение»), но в задаче отмечено — фиксирую как факт.

---

## 4. Режимы, требующие живой проверки на устройстве (чек-лист)

1. **L1 (C1) — длинные сообщения.** Отправить 200- и 400-символьное сообщение; на стороне получателя проверить доставку; на рации (serial-лог) искать `Error: ignore malformed toradio`. Зафиксировать фактический `maximumWriteValueLength(for: .withResponse)` (добавить временный лог) — от него зависит, активен ли баг.
2. **L2 (S2) — idle-соединение.** Оставить соединение на 30-60 мин без трафика; в diagnostics.log считать частоту строк «read watchdog»; затем отправить сообщение и замерить задержку до ACK. При росте задержки/бесконечных watchdog — подтвердить бэклог reads.
3. **L3 (S1) — авто-reconnect.** Выключить рацию при активном соединении; наблюдать: сколько попыток, интервалы, что с UI (шторм lastError?), что происходит при выключении/включении Bluetooth на Mac.
4. **L4 (S4) — шторм алертов при первом подключении.** Подключиться к сети с ≥20 нодами с низким зарядом: количество уведомлений в момент дампа.
5. **L5 (S3) — «новая нода» и lastHeard.** (а) Добавить новую ноду в сеть во время активной сессии — приходит ли уведомление «Новая нода в сети» без ручного «Обновить ноды»? (б) Нода, шлющая только текст: проверить, обновляется ли её «последний раз слышна» после часа работы (ожидается: НЕТ — ложный алерт «не слышна»).
6. **L6 (S5) — реакции в канале.** Отправить реакцию в загруженный канал; проверить (serial-лог рации/наблюдение за сетью), шлются ли ACK от других нод; статус своей реакции.
7. **L7 (M7) — battery-рация в простое.** Подключить battery-ноду, оставить на час: не уходит ли рация в sleep/разрыв (heartbeat-тема).
8. **L8 (M11) — двойной traceroute.** Дважды тапнуть «Запросить маршрут» по одной ноде быстро: что в UI и в логе (два запроса? ответ снимает оба?).
9. **L9 (M12) — дубли сообщений.** При включённом MQTT-проксировании канала: дублируются ли входящие текст-сообщения в истории?
10. **L10 (M13) — интероп tapback.** Отправить реакцию официальным Android/iOS-клиентом на ту же ноду/сообщение: отображается ли эмодзи корректно (не пустой чип)? И наоборот — видна ли наша реакция официальному клиенту?
11. **L11 — разрыв во время дампа.** Отключить рацию в середине загрузки базы (большой nodedb): корректен ли полный reconnect-цикл (nodes очищены, дамп перезапущен, configReady пришёл)?
12. **L12 — pairing 133.** Удалить bond рации, подключиться заново: появляется ли подсказка про удаление из настроек Bluetooth; восстанавливается ли соединение после.
13. **L13 — повреждённый chats.json.** Обрезать файл намеренно: стартует ли приложение, теряется ли история молча (ожидается: да, M2), есть ли способ восстановления.
14. **L14 — ошибка записи.** Выключить рацию в момент отправки сообщения: остаётся ли сообщение в «⏳» навсегда (S6)?
15. **L15 — legacy-прошивка (если доступна, ≤2.5).** Проверить notify-путь FromRadio 8ba2bcc2 (BLE.swift:379-384): дренаж, пустой ответ, finishDrain.
16. **L16 — rate-limit (S9).** Отправить два position-сообщения (или геопозиция + ping) менее чем через 10 с: второй молча теряется (таймаут ping с ложным «офлайн»)? Два текста менее чем через 2 с: «ошибка 38»?

---

## Приложение A. Источники верификации прошивки

- `meshtastic/firmware` **v2.7.26.54e0d8d** (tarball) и `develop`:
  - `src/nimble/NimbleBluetooth.cpp`: onWrite (каждый write = ToRadio, дедуп memcmp) — 415-465; onRead (ожидание ~20 с, `tries<4000`) — 467-525; `setMTU(517)` — 832; characterization (FromRadio READ-only, FromNum NOTIFY, auth/enc вне NO_PIN) — 997-1023.
  - `src/mesh/PhoneAPI.cpp`: handleToRadio — 175-243 («ignore malformed toradio» — 240); want_config_id → handleStartConfig — 185-188; heartbeat — 214-232; state-машина дампа — 252-262; prefetch nodeInfo (только дамп) — 665-694; rate-limit portnum (traceroute 30 с / position 10 с / text 2 с) — 828-858; wasSeenRecently — 823; traceroute want_ack upgrade — 862-866.
  - `src/modules/RoutingModule.cpp`: доставка телефону — только `isBroadcast(to) || isToUs` и `from != 0` — 36-39.
  - `src/mesh/MeshService.cpp`: handleFromRadio → sendToPhone без доп. фильтра — 85-113; nodeinfo-ответ на новую ноду — 97-107.
  - `src/mesh/MeshModule.cpp`: allocAckNak (ROUTING_APP + request_id) — 48-74; allocErrorResponse — 76-86; setReplyTo (копирует want_ack) — 233-245.
  - `src/modules/AdminModule.cpp`: set_config oneof-per-section — 633-700; set_channel без защиты primary — 213-219.
  - `src/mesh/FloodingRouter.cpp`: дедуп входящих, implicit ACK — 38-54.
  - `src/mesh/Router.cpp`: TOO_LARGE при `> MAX_LORA_PAYLOAD_LEN(255)` — 630-631; `src/mesh/RadioInterface.h:20`.
  - `src/modules/NodeInfoModule.cpp`: user-change push как NODEINFO_APP-пакет — 61-69.
- `meshtastic/python` (master): `meshtastic/ble_interface.py` — одиночный `write_gatt_char` (без чанкинга), FROMNUM notify, чтение до пустого.
- Proto-эталон: локальный `third_party/meshtastic-protobufs/meshtastic/*.proto` (соответствует 2.7/2.8: admin-поля до 49, Data.bitfield, MeshPacket.rx_rssi optional и т.д.).

## Приложение B. Сводная таблица находок

| ID | Severity | Область | Суть |
|----|----------|---------|------|
| C1 | критическая | BLE write | чанки ToRadio не переассемблируются прошивкой → тихая потеря длинных сообщений (MTU-зависимо) |
| S1 | значительная | reconnect | бесконечный 3-секундный цикл reconnect без бэкoffа/лимита; не возобновляется после poweredOff |
| S2 | значительная | BLE read | watchdog 8 с < блокировка onRead ~20 с + пробник 4 с → read-бэклог на idle (требует L2) |
| S3 | значительная | session | NODEINFO_APP-пакеты игнорируются; lastHeard не обновляется текстом → мёртвый алерт «новая нода», ложные «не слышна» |
| S4 | значительная | alerts | шторм battery/notHeard-алертов во время первого дампа |
| S5 | значительная | reactions | broadcast-реакции с want_ack=true → ACK-шторм (требует L6) |
| S6 | значительная | BLE write | ошибка записи → сообщение навсегда «⏳» |
| S7 | значительная | decode | fallback SwiftProtobuf заявлен, но отсутствует; строгий парсер молча отбрасывает |
| S8 | значительная (латентно) | BLE connect | connect() без отмены старой периферии → гонка состояний (UI сейчас гейтит) |
| S9 | значительная | rate-limit | нет клиентского throttle (text 2 с / position 10 с / traceroute 30 с); «ошибка 38» |
| M1 | незначительная | security | hex-дампы ≤24/48 байт могут утащить PSK/payload в лог (краевоe) |
| M2 | незначительная | persist | повреждённый chats.json → тихая потеря; нет .bak/версии |
| M3 | незначительная | session | корреляционные карты/таймауты не чистятся при disconnect |
| M4 | незначительная | alerts | alerted*/lastPosition не чистятся; дедуп переживает reconnect |
| M5 | незначительная | traceroute | ответ не сверяется по request_id; входящий запрос = ложный «маршрут построен» |
| M6 | незначительная | BLE write | чанк MTU−6 (двойное вычитание) |
| M7 | незначительная | BLE | нет heartbeat (power FSM/queueStatus/nodeinfo-ping) |
| M8 | незначительная | BLE scan | state-машина сканирования хрупка |
| M9 | незначительная | notifier | badge не сбрасывается |
| M10 | незначительная | persist | запись файла на каждое сообщение |
| M11 | незначительная | traceroute | нет in-flight guard |
| M12 | незначительная | chat | нет ID-дедупа входящего текста (маловероятно, L9) |
| M13 | незначительная | reactions | интероп формата emoji не проверен (L10) |
| M14 | незначительная | session | config_complete_id не сверяется |
| M15 | незначительная | UI | лимиты имён 40/4 vs усечение прошивкой 24 байта |
| M16 | незначительная | codec | multi-field FromRadio → только последнее поле |
| M17 | незначительная | косметика | statusText races, счётчик дампа, fromNode=0, memcmp-дедуп прошивки, нет state restoration |

**Итого:** 1 критическая, 9 значительных, 17+ незначительных (M17 — группа).
