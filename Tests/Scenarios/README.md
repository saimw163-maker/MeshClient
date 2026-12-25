# Сценарии паритет-харнесса (волна 1: docs/analysis/09 §3.1)

Каталог `Tests/Scenarios/*.json` — декларативные прогоны «сессия ↔ протокол»
для обеих платформ (macOS: `Tests/MeshCEmulatorTests`, Android:
`ParityScenarioTest`). Эмулятор — `Sources/MeshCEmulator` (C, единый код:
SPM для macOS, JNI-мост для Android).

## Жизненный цикл раннера (паритет 1:1)

1. `emul_load(сценарий)` — fail-fast валидация (невалидный шаг — ошибка).
2. Сессия подключается (want_config_id уходит в транспорт).
3. Цикл сходимости: доставка событий эмулятора сессии (байты/обрыв/
   реконнект) ↔ накопленный ToRadio → `feed_to_radio`; пока есть прогресс.
4. Действия `actions` (раннер-эквивалент UI-триггеров) → повторный цикл
   сходимости (авто-ACK сценария).
5. Снапшот состояния сессии → сверка с `expected/<имя>.json`.

## Формат сценария

```json
{
  "name": "02-text-ack",
  "description": "произвольный текст",
  "my_node_num": 3148439428,
  "auto_ack": true,
  "auto_ack_error": 0,
  "emits": [ "ШАГ" ],
  "on_want_config": [ "ШАГ" ],
  "on_admin_get": { "canned_messages": "A|B" },
  "actions": [ "ДЕЙСТВИЕ" ]
}
```

- `emits` — FromRadio-шаги, доставляемые сразу (до/во время подключения).
- `on_want_config` — дамп, отвечаемый на каждый `want_config_id`
  (config_complete получает фактический id запроса — эхо, как прошивка).
  Шаги `disconnect`/`reconnect` здесь допустимы, но для сценария
  реконнекта используйте `actions` (в on_want_config они повторяются
  на каждом дампе — цикл).
- `on_admin_get` — ответы на admin get-запросы сессии:
  `canned_messages` (строка через '|'), `module_config_hex`/`config_hex`
  (raw-байты AdminMessage). Нет настройки — тишина («рация не ответила»).
- `auto_ack` — эмулятор подтверждает want_ack-пакеты сессии routing-пакетом
  `{request_id = id пакета, error_reason}`; `auto_ack_error` != 0 — NAK
  (например, 38 = RATE_LIMIT_EXCEEDED).
- Адресация шагов: число, `"my"` (своя нода), `"broadcast"`.

### Шаги (emits / on_want_config)

| type | Поля |
|---|---|
| `my_info` | node_num, reboot_count, nodedb_count, firmware_edition, device_id_hex |
| `node_info` | node_num*, long_name, short_name, user_id, lat/lon (град.), alt, snr, last_heard, channel, via_mqtt, hops_away, hw_model, role, battery, voltage, channel_utilization, air_util_tx, uptime_seconds |
| `channel` | index*, role, name, psk_hex |
| `config` | lora{use_preset, modem_preset, bandwidth, spread_factor, coding_rate, frequency_offset, region, hop_limit, tx_enabled, tx_power, channel_num, override_duty_cycle, sx126x_rx_boosted_gain, override_frequency, pa_fan_disabled, ignore_mqtt, serial_hal_only, transparent_mode, config_ok_to_mqtt, fem_lna_mode, ignore_incoming[]}, bluetooth{mode, fixed_pin} |
| `metadata` | firmware_version* |
| `config_complete` | id ("want_config" — только в on_want_config; иначе число) |
| `packet` | from, to, channel, id (опц. — авто), portnum* (text/position/nodeinfo/routing/admin/telemetry/traceroute или число), want_ack, rx_snr, rx_rssi, hop_limit, want_response, request_id, reply_id, emoji; payload по portnum: text (строка), lat/lon/alt/time (position), user_id/long_name/short_name/hw_model/role (nodeinfo), routing_error (routing), route[] (traceroute), admin_hex (admin), tel_time/tel_device{}/tel_env{}/tel_power{} (telemetry); `payload_hex` — raw-перекрытие |
| `raw` | hex — готовые FromRadio-байты (перехваченные пакеты) |
| `disconnect` / `reconnect` | действия раннера (обрыв/восстановление соединения) |

### Действия (actions)

| type | Поля | Вызов сессии |
|---|---|---|
| `send_text_node` | node*, text* | sendText(to:node, text, replyToID) |
| `send_text_channel` | channel*, text* | sendText(toChannel:channel, text, replyToID) |
| `send_reaction_node` | node*, emoji*, target* | sendReaction(toNode, emoji, targetPacketID) |
| `send_reaction_channel` | channel*, emoji*, target* | sendReaction(toChannel, emoji, targetPacketID) |
| `refresh_canned` | — | refreshCannedMessages() |
| `disconnect` | — | обрыв соединения (macOS: transport.onConnectionChanged(false); Android: session.handleConnectionChanged(false)) |
| `reconnect` | — | восстановление соединения (повторный want_config → дамп) |
| `fire_timeouts` | — | фаерит все накопленные таймауты сессии (macOS: ManualScheduler.fireAll; Android: ManualScheduler.fireAll — шов SessionScheduler/DelayScheduler, B8): ACK 60 с, canned 10 с, module 10 с. Сценарии 13/14 |

## Контракт снапшота (`expected/<имя>.json`)

Снапшот строится `MeshSession.debugSnapshotJSON()` (macOS) /
`MeshSession.snapshotJson()` (Android) — **должен совпадать побайтово**:

- ключи и порядок: channels, chats, connected, config_ready, canned,
  canned_busy, my_node_num, node_prefs, nodes, offline_queue, reactions,
  unread;
  (`canned_busy` — busy-флаг canned-цикла: доказывает, что таймаут
  get_canned фаерил — сценарий 14; `offline_queue` — число сообщений в
  офлайн-очереди отправки, 0.13.0 §2 — сценарии 16/17);
- БЕЗ wall-clock-полей (lastHeard/даты) и локализованных строк;
- координаты — целые `lat_i`/`lon_i` (единицы 1e-7 градуса, round);
- float (snr/voltage/rx_snr) — формат `%.6g` (значения сценариев подобраны
  так, что форматтеры Swift и Java совпадают);
- статусы сообщений/реакций — raw-значения: sending/delivered/failed;
- `packet_id` исходящих сообщений нормализован в 0 (id генерируется
  случайно; корреляция ACK проверяется статусом); входящие — скриптованные;
- сообщения в чатах — в порядке поступления; ноды/каналы/ключи chats/
  reactions/unread — отсортированы; реакции внутри — по (packetID, fromNode);
- JSON-экранирование: `\" \\ \n \r \t`, управляющие < 0x20 — `\u00xx`.

## Рабочий процесс

1. Новый сценарий → `swift run MeshCEmulatorTests --update-golden <имя>`
   (записывает эталон) → **вручную проверить** `expected/<имя>.json`.
2. Прогон обеих платформ: `swift run MeshCEmulatorTests` +
   `cd android && ./gradlew :app:testDebugUnitTest --tests "*ParityScenarioTest*"`.
3. Расхождение снапшотов = паритет-баг платформы — чинить логику сессии,
   НЕ золотой файл (эталон меняется только при намеренном изменении
   контракта — обе платформы в одном коммите).

## Аудит PSK (0.13.0 §1) — векторы паритета

Классификация ключа канала и тексты предупреждений — общие для обеих
платформ (macOS `PskAudit.audit/warning` в MeshClientCore/Models.swift ↔
Android `PskAuditCheck.audit/warning` в Models.kt). Тесты с одинаковыми
векторами: MeshCTests `testPskAudit` ↔ `PskAuditTest.kt`. Векторы:

| PSK | Класс | Предупреждение |
|---|---|---|
| `[]` | none | «Канал без шифрования — любой в сети прочтёт трафик. Задайте PSK.» |
| `[0x01]` | defaultKey | «Публичный дефолтный ключ (AQ==) — любой может читать и писать в канал. Задайте свой PSK (16 или 32 байта).» |
| `[0x02]` | weak | «Слабый ключ (1 байт или нули) — задайте случайный PSK 16 или 32 байта.» |
| `[0x00, 0x00]` | weak | то же |
| `[0x01, 0x02]` | ok | нет |
| 16×`0x01` | ok | нет |
| 32×`0x00` | weak | то же |
| `[0x01, 0x00]` | ok | нет |

## Экспорт позиций нод (0.13.0 §3) — паритет

Построители GPX 1.1 / KML 2.2 общие для обеих платформ (macOS
`NodePositionsExport.swift` ↔ Android `NodePositionsExport.kt`). Тесты с
одинаковыми векторами: MeshCTests `testNodePositionsExport` ↔
`NodePositionsExportTest.kt` (точные строки — внутри тестов). Правила:

- ноды сортируются по `num`; ноды без позиции отсеивает вызывающий
  ((0,0) = позиция не задана);
- время НЕ экспортируется (детерминированность и паритет);
- координаты — `%.7f` (7 знаков); KML — порядок `lon,lat[,alt]`;
- `name` экранируется XML (`& < > "`).
