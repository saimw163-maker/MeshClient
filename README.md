# MeshClient

English version: [README.en.md](README.en.md)

[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE)
[![CI](https://img.shields.io/github/actions/workflow/status/saimw163-maker/MeshClient/ci.yml?branch=main)](https://github.com/saimw163-maker/MeshClient/actions/workflows/ci.yml)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black.svg?logo=apple)](#)
[![Android 8+](https://img.shields.io/badge/Android-8%2B-3DDC84.svg?logo=android&logoColor=white)](#)

Нативный мессенджер для macOS, подключающийся к LoRa-рации **Meshtastic** по Bluetooth.
Swift / SwiftUI / CoreBluetooth, протокол Meshtastic 2.x (protobuf `ToRadio`/`FromRadio`).
Android-версия (Kotlin + Compose, общее C-ядро) — см. раздел «Android» ниже.

## Возможности (MVP)

- Поиск раций по BLE (сервис Meshtastic API) и подключение
- Запрос и кэш базы узлов mesh-сети (`want_config_id` → `node_info`)
- Персональные чаты с узлами: входящий текст, отправка с ACK-статусами
  (⏳ отправлено → ✓ доставлено / ⚠ ошибка маршрутизации)
- Групповые чаты каналов: отправка broadcast-пакетом всем участникам канала,
  входящие маршрутизируются по каналу, имена отправителей в пузырях
- Ответы на сообщения: контекст-меню («Ответить» на входящем пузыре),
  баннер ответа над полем ввода, `Data.reply_id` в пакете (MeshC-кодек),
  цитата исходного сообщения в пузырях ответов
- Пикер эмодзи (кнопка ☺ в строке ввода личного и группового чатов):
  ~170 эмодзи по категориям, вставка в текст сообщения — уходят как обычный
  UTF-8 (совместимо со всеми клиентами Meshtastic). Нативные реакции —
  отдельный механизм, см. ниже
- Счётчики непрочитанных в списке чатов (бейджи, полужирный заголовок;
  обнуляются при открытии чата, переживают перезапуск)
- Нативные уведомления о входящих сообщениях (UNUserNotificationCenter):
  баннер + звук + badge; тап по уведомлению открывает нужный чат;
  muted/ignored-ноды не уведомляют
- Управление нодами (контекстное меню в sidebar и кнопки в панели
  информации): избранное (звёздочка, первыми в списке), игнорирование
  (рация игнорирует пакеты ноды — admin set/remove_ignored_node),
  заглушение уведомлений (toggle_muted_node), удаление ноды из nodedb
  рации (remove_by_nodenum, с подтверждением)
- Поиск: ноды и каналы в sidebar (имя/сокращение/user ID/номер) и
  сообщения в открытых чатах (фильтр + счётчик совпадений)
- Быстрый фильтр списка нод: чипы «Все / Избранные / Слышимые» —
  жёсткие фильтры поверх поиска; «Слышимые» — ноды, слышанные за
  последний час («в эфире»)
- Принудительное обновление базы узлов с рации по кнопке («Обновить
  ноды» в тулбаре macOS / кнопка обновления на экране нод Android) —
  полный дамп node_info без переподключения
- Трассировка маршрута до ноды через mesh: «Запросить маршрут» в панели
  информации о ноде (TRACEROUTE_APP → RouteDiscovery: маршрут и время
  запроса в панели)
- Геопозиция сообщением в чат: кнопка 📍 в строке ввода отправляет свою
  позицию пакетом POSITION_APP (пузырь «📍 широта, долгота · высота»);
  тап по сообщению открывает карту с маркером в этой точке; входящие
  позиции других нод: личные — сообщениями в личных чатах, рассылки
  каналов — обновляют позицию ноды на карте (показ сообщений в чатах
  каналов — по умолчанию выключен, переключатель в настройках)
- Локальное удаление сообщений: «Удалить» в меню сообщения и «Очистить
  историю чата/канала…» — удаление только из истории на этом устройстве
  (протокол Meshtastic не передаёт удаления); вместе с сообщением стираются
  его реакции
- Внешний вид: тема Системная/Светлая/Тёмная (macOS: «MeshClient →
  Настройки…» ⌘,; Android: «Настройки → Внешний вид»)
- Пересылка сообщений: sheet выбора назначения (узлы/каналы) с
  редактируемым текстом + системный шаринг (ShareLink) в контекст-меню
- **Tapback-реакции** (нативный формат Meshtastic, проверен по исходникам
  web/Android-клиентов): контекст-меню пузыря → «Реакция» (10 быстрых
  эмодзи + «Своя реакция…» — полный пикер ~175 эмодзи, выбранный уходит
  как tapback; есть в macOS- и Android-версиях); пакет = TEXT_MESSAGE с
  payload-эмодзи, `reply_id` = id сообщения,
  `Data.emoji = 1` (флаг), want_ack; чипы реакций под пузырями (счётчик =
  число уникальных нод, «❤» и «❤️» — одна реакция, U+FE0F нормализуется);
  тап по своему чипу снимает реакцию локально (пакета «отзыв реакции» в
  Meshtastic нет — так же делает Android-клиент); доставка своих реакций
  отслеживается по ACK/NAK; реакции сохраняются в chats.json
- История чатов в JSON (`~/Library/Application Support/MeshClient/chats.json`)
- Авто-reconnect при обрыве связи
- Отображение режима спаривания Bluetooth рации (`config.bluetooth.mode`:
  Random PIN / Fixed PIN / No PIN — с предупреждением об открытом API)
  и версии прошивки (`DeviceMetadata`)
- Сводка приёмки узлов в секции «Узлы»: «Слышу за час: M из N» — ноды,
  чей nodeinfo со свежим `lastHeard` поступал за последний час; у таких нод
  в списке — зелёная точка-индикатор «в эфире»
- **Полноценная телеметрия** (macOS + Android): декодирование пакетов
  TELEMETRY_APP — метрики устройства (батарея, напряжение, загрузка
  канала, эфирное время, аптайм), окружения (температура, влажность,
  давление, сопротивление газа, напряжение датчика, ток, IAQ) и питания
  каналов 1–3 (напряжение/ток); отображаются в панели информации о
  подключённой рации и о ноде вместе со временем последнего пакета.
  Телеметрия хранится в памяти и на диск не пишется — как и база узлов:
  источник истины рация, при переподключении данные приходят заново
- **Карта узлов прямо в приложении** (MapKit): кнопка «Карта» в тулбаре окна;
  аннотации с именами узлов (своя нода — зелёная), клик по аннотации открывает
  чат узла, кнопка «Показать все» вписывает все позиции в вид;
  ссылка «На карте» в панели информации о ноде Центрирует карту на ней
- **Настройки устройства** (клик по устройству → шестерёнка в тулбаре):
  - имя узла (long/short) — `AdminMessage{set_owner}`;
  - Bluetooth: режим спаривания + фиксированный PIN — `set_config{bluetooth}`;
  - координаты: фиксированная широта/долгота/высота — `AdminMessage{set_fixed_position}`
    (+ сброс через `remove_fixed_position`); оптимистичное обновление своей
    ноды на карте;
  - LoRa: регион, modem preset, hop limit — `set_config{lora}`.
  Секции `set_config` заменяются целиком, поэтому приложение отправляет
  полную изменённую копию текущей секции (copy-modify-send); смена
  региона/preset может перезагрузить рацию — срабатывает авто-reconnect
- Редактирование каналов (имя, PSK base64/hex, роль; создание secondary)
- Обработка ошибок BLE с классификацией pairing-проблем (код 133, отказ
  шифрования/аутентификации) с подсказкой «удалите устройство из настроек
  Bluetooth и подключитесь заново»
- Шифрование каналов выполняет прошивка: приложение передаёт
  `decoded.payload` открытым текстом, рация шифрует под PSK канала
  и расшифровывает входящие — локальная криптография не нужна

## Скриншоты (Android)

**Список нод** — поиск, индикатор «в эфире», бейджи непрочитанных,
маркеры избранного/игнора
![Список нод](docs/screenshots/android-nodes.png)

**Чат с нодой** — панель информации с кнопками управления (избранное /
mute / игнор / удаление), статусы доставки, tapback-реакции
![Чат](docs/screenshots/android-chat.png)

**Поиск нод** — по имени, сокращению, ID, номеру и модели железа
![Поиск](docs/screenshots/android-search.png)

**Действия над нодой** — меню по долгому тапу: избранное, заглушить,
игнорировать, удалить
![Меню ноды](docs/screenshots/android-node-menu.png)

**Действия над сообщением** — реакция, ответ, копирование, пересылка,
системный шеринг
![Меню сообщения](docs/screenshots/android-message-menu.png)

**Пересылка** — выбор назначения (нода/канал) и редактируемый текст
![Пересылка](docs/screenshots/android-forward.png)

**Каналы** — список с превью последнего сообщения и поиском
![Каналы](docs/screenshots/android-channels.png)

**Карта нод** — 113 нод с позициями (osmdroid / OSM)
![Карта](docs/screenshots/android-map.png)

**Настройки** — подключение к рации и внешний вид (тема: системная /
светлая / тёмная)
![Настройки](docs/screenshots/android-settings.png)

## Сборка

```bash
./Scripts/make_app.sh   # swift build + упаковка в build/MeshClient.app + подпись
open build/MeshClient.app
```

Подпись — стабильная self-signed идентичностью «MeshClient Dev»
(`Scripts/sign_app.sh`): ad-hoc подпись блокирует уведомления macOS и сбрасывает
разрешение Bluetooth при каждой пересборке. Подробности — в CONTRIBUTING.md
(раздел «Подпись macOS и уведомления»).

Требования: Swift 6.x toolchain, macOS 14+. Ядро (`MeshC`/`MeshClientCore`)
и тесты собираются одними Command Line Tools; UI-таргет (SwiftUI) требует
Xcode — плагин макросов `@State`/`@StateObject`
(`libSwiftUIMacros.dylib`) поставляется только с ним. Если Xcode установлен,
`make_app.sh` автоматически подключает его плагин из
`/Applications/Xcode.app/.../MacOSX.platform/.../plugins`, а если его нет —
сразу сообщит об этом с инструкцией (в CI UI-сборка идёт на `macos-latest`,
где Xcode есть). Без Xcode доступны: `swift build --target MeshClientCore`,
`swift run MeshCTests`, `./Scripts/run_ctests.sh`.

`.app`-бандл нужен, чтобы macOS показала запрос разрешения на Bluetooth (TCC).

## Структура

```
Sources/
  MeshC/                 # C-ядро протокола + ARM64 asm varint (гибрид)
    include/               mesh_proto.h, mesh_codec.h
    src/                   mesh_proto.c, mesh_codec.c, mesh_varint_asm.S
    JNI/                   JNI-мост для Android (mesh_jni.c, MeshCBridge.kt)
  MeshtasticProto/     # сгенерированный protobuf (meshtastic/protobufs)
  MeshClientCore/
    MeshtasticBLE.swift  # BLE-транспорт: скан, коннект, GATT, цикл чтения FromRadio
    MeshSession.swift    # протокольная сессия: конфиг, узлы, каналы, чаты, ACK
    Models.swift         # MeshNode, ChatMessage, MessageStatus, ChannelInfo
    ChatStore.swift      # персистентность истории (JSON)
  MeshClient/           # SwiftUI: sidebar (устройства/чаты), чат, статус
android/                # Android-приложение (Kotlin + Compose, JNI → MeshC)
Tests/
  MeshCTests/          # автономный прогон тестов MeshC (swift run MeshCTests)
  MeshCCtests/         # pure-C тесты ядра (host/Android/Linux, без Swift)
Scripts/fetch_tools.sh  # загрузка protoc + swift-protobuf + meshtastic-protobufs
Scripts/run_ctests.sh    # сборка+прогон C-тестов + ELF-кросс-сборка под Android
Scripts/make_app.sh     # сборка .app-бандла
Sources/MeshC/CMakeLists.txt  # C-сборка ядра (host/Android NDK/Linux)
VERSION                    # единая версия macOS и Android
```

Инструменты генерации (`tools/protoc`, `tools/swift-protobuf`) и
`third_party/meshtastic-protobufs` в репозиторий не входят — ставятся
одной командой:

```bash
./Scripts/fetch_tools.sh
```

## Тесты C-ядра

```bash
swift run MeshCTests   # golden vectors + fuzz asm-vs-ref + кросс-валидация SwiftProtobuf
./Scripts/run_ctests.sh  # pure-C тесты (~800k проверок) + проверка Android-сборки
```

Pure-C набор (`Tests/MeshCCtests`) покрывает то же ядро без Swift-зависимостей:
golden/fuzz/errors varint, реальные сбойные пакеты из живого дампа firmware
2.7.19 (регрессия бага двойного пропуска LEN-полей), неизвестные LEN-поля,
reactions/routing/nodeinfo. Те же тесты собираются под Android NDK и Linux —
этап порта описан в `ANDROID_PORT_ANALYSIS.md`.

**JNI-мост для Android** (`Sources/MeshC/JNI/`, этап 3 порта):
`meshc_event_to_json` — сериализация событий FromRadio в плоский JSON
(бинарные поля — hex-строки); `mesh_jni.c` — 10 native-методов (кодек
ToRadio + декод FromRadio→JSON); Kotlin-эталон API — `MeshCBridge.kt`.
Сборка: `Sources/MeshC/CMakeLists.txt` + NDK r27c (артефакты `libmeshc.a`,
`libmeshc_jni.so` ELF ARM64). Хост-JNI-тесты (`Tests/MeshCJniTest`, JDK)
выполняются в том же `Scripts/run_ctests.sh`.

**Android-приложение** (`android/`, этап 4 порта): Kotlin-проект
(Gradle 8.13 + AGP 8.9 + NDK r27c + SDK 35) — `MeshtasticBle.kt`
(BluetoothGatt-транспорт: MTU-чанки, CCCD-нотификации, дренаж/пробник/
watchdog — логика 1:1 с macOS-версией), `MeshSession.kt` (порт сессии:
конфиг-цикл, узлы/каналы/чаты, ACK/NAK, реакции, все admin-операции через
общее C-ядро), debug-консоль MainActivity. APK ~1 МБ с `libmeshc_jni.so`.
Сборка: `cd android && gradle :app:assembleDebug`; юнит-тесты полного
конвейера (байты → JNI → C-декодер → JSON → сессия, 26 сценариев):
`gradle :app:testDebugUnitTest`. Полноценный UI — этап 6.

**Foreground-сервис** (`MeshtasticService`, этап 5): держит BLE-соединение
и сессию в фоне (тип `connectedDevice`, START_STICKY), авто-reconnect по
сохранённому адресу рации после смерти процесса, уведомления: ongoing-
уведомление сервиса + уведомление о входящем сообщении (тап → приложение).

**Compose UI** (`android/…/ui/`, этап 6 — порт завершён): Material3-интерфейс
с нижней навигацией (Узлы/Каналы/Карта/Настройки) и стеком чатов: список нод
(индикатор «в эфире», хопы, метка геопозиции, превью, сводка «Слышу за час:
X из Y»), каналы (создание + редактирование по долгому тапу: имя, PSK
base64/hex, роль, подсказка типа ключа — порт ChannelEditorView), личный/
групповой чат (пузыри, цитаты ответов, хопы, статусы доставки,
tapback-реакции с быстрым меню по долгому тапу, ответ/копирование, пикер
эмодзи ~170 шт., **панель «Информация о ноде»** — порт NodeInfoPanel:
модель, роль, батарея, напряжение, SNR, загрузка канала, эфирное время,
позиция с кнопкой «На карте»), настройки (подключение/скан/отключение,
информация об устройстве + «Подключено с», set_owner, режимы Bluetooth,
LoRa-регион/preset/hop limit, координаты с жёсткой фиксацией), карта на
osmdroid (OSM-тайлы, маркеры нод, своя нода — зелёная точка, тап по маркеру
→ чат ноды, «Показать все», фокус «На карте»). Мост состояния:
`MeshtasticService.uiTick` (Compose snapshot state) читается вscope каждого
экрана/секции; список сканируемых устройств — `discoveredState` (StateFlow +
collectAsState). BLE: повторы записи при занятом GATT, авто-reconnect после
разрыва (10с × 5, отменяется ручным «Отключиться»), классификация
pairing-ошибок (коды 133/2/8/9 + эвристики, как в macOS). Сборка:
`gradle :app:assembleDebug` (APK ~10 МБ); юнит-тесты:
`gradle :app:testDebugUnitTest` (26 сценариев). Релизная сборка:
`:app:assembleRelease` — подпись стабильным ключом проекта
(секреты CI; мейнтейнерам — CONTRIBUTING → «Релизы»).

Кодирование исходящих пакетов, **декодирование входящего потока `FromRadio`** и
**все admin-сообщения** (`set_owner`, `set_config` bluetooth/lora полной секции,
`set_fixed_position`, `remove_fixed_position`) выполняются через C-ядро (`MeshC`,
инкремент 2 + этап 2 Android-порта). SwiftProtobuf/protobuf-генерация **полностью
удалены из клиента** (MeshtasticProto остался только в тестах для кросс-валидации):
бинарник 12.7 МБ → 1.94 МБ. При ошибке разбора пакета — лог + hex-дамп в
diagnostics (fallback-путь удалён; MeshC верифицирован живым дампом firmware 2.7.19
и регрессионными тестами на реальных байтах).

## Протокол (кратко)

GATT-сервис `6ba1b218-15a8-461f-9fa8-5dcae273eafd`:

| Характеристика | UUID | Направление |
|---|---|---|
| ToRadio   | `f75c76d2-129e-4dad-a1dd-7866124401e7` | write (withResponse), чанками ≤ MTU-3 |
| FromRadio | `2c55e69e-4993-11ed-b878-0242ac120002` (новая прошивка) / `8ba2bcc2-…` (legacy) | read-цикл до пустого ответа |
| FromNum   | `ed9da18c-a800-4f66-a670-aa7547e34453` | notify — сигнал «есть пакеты» |

Поток после подключения: `ToRadio{want_config_id}` → `FromRadio{my_info, node_info*, channel*, config_complete_id}`.
Входящие mesh-пакеты приходят как `FromRadio.packet` с заполненным `decoded`
(прошивка расшифровывает). Text: `PortNum.TEXT_MESSAGE_APP`, payload — UTF-8.
ACK/NAK: `PortNum.ROUTING_APP`, `decoded.request_id` = id исходного пакета,
ошибка — в `Routing.error_reason` (payload).

## Регенерация protobuf

Сначала загрузите инструменты: `./Scripts/fetch_tools.sh` (однократно).
Затем:

```bash
cd third_party/meshtastic-protobufs
../../tools/protoc/bin/protoc \
  --plugin=protoc-gen-swift=../../tools/swift-protobuf/.build/release/protoc-gen-swift \
  --swift_opt=Visibility=Public \
  --swift_out=../../Sources/MeshtasticProto/Generated \
  -I. meshtastic/*.proto nanopb.proto
```

## Приватность и безопасность

- PSK каналов хранятся только в памяти приложения (рация шифрует/расшифровывает
  сама); на диск PSK не пишутся и не логируются.
- История чатов — локальный JSON открытым текстом
  (`~/Library/Application Support/MeshClient/chats.json` на macOS, приватное
  хранилище приложения на Android). Считайте его таким же, как переписка
  в мессенджере на разблокированном телефоне.
- Уязвимости сообщайте согласно [SECURITY.md](SECURITY.md), не через issues.

## Лицензия

[GPL-3.0](LICENSE) — как и vendored proto-источники
(meshtastic/protobufs) и прошивка Meshtastic. См. также [LICENSE](LICENSE).

## Вклад

См. [CONTRIBUTING.md](CONTRIBUTING.md): как собрать, прогнать тесты и
оформить PR. Баги — через [issues](../../issues) с шаблоном.

## Планы (не в MVP)

Полный роадмап с оценками объёма и порядке релизов —
[docs/ROADMAP.md](docs/ROADMAP.md).

- Редактирование остальных секций конфигурации (position, power, security)
- PKC-шифрование (admin/secure-каналы, curve25519 + AES)
- Menu-bar режим (нативные уведомления о новых сообщениях — сделаны)
- Маршрутизация: статистика hop'ов, SNR на хоп маршрута (traceroute — сделан)
