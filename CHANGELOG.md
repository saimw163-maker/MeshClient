# Changelog

Формат основан на [Keep a Changelog](https://keepachangelog.com/ru/1.1.0/),
проект следует [семантическому версионированию](https://semver.org/lang/ru/).

## [Unreleased]

## [0.6.0] — 2026-12-17

### Добавлено
- **Быстрый фильтр списка нод (macOS + Android)**: чипы «Все / Избранные /
  Слышимые» над списком — жёсткие фильтры, комбинируемые с текстовым
  поиском. «Слышимые» — ноды, чей nodeinfo слышен за последний час (то же
  окно, что у зелёной точки «в эфире»); «Избранные» — отмеченные
  звёздочкой. Текст пустого списка учитывает активный фильтр; на Android
  сводка «Слышу за час» теперь показывает счёт от всей базы нод (паритет
  с macOS).
- **Полноценная телеметрия в информации об устройстве и ноде (macOS +
  Android)**: MeshC декодирует пакеты TELEMETRY_APP (portnum 67) —
  DeviceMetrics (батарея, напряжение, загрузка канала, эфирное время,
  аптайм), EnvironmentMetrics (температура, влажность, давление,
  сопротивление газа, напряжение датчика, ток, IAQ) и PowerMetrics
  (каналы 1–3: напряжение/ток); нумерация полей oneof сверена с прошивкой
  2.7.x (device=2, environment=3, power=5, неизвестные варианты
  пропускаются). Метрики устройства ноды дополнены аптайном (в том числе
  из node_info). Секция «Телеметрия» — в панели информации о подключённой
  рации (DeviceView / «Информация об устройстве») и в панели информации
  о ноде (NodeInfoPanel): батарея, напряжение, загрузка канала, эфирное
  время, аптайм, метрики датчиков, каналы питания, время последнего
  пакета. Тесты: кросс-валидация MeshC ↔ SwiftProtobuf (варианты
  device/environment/power/unknown + uptime в node_info), C-голдины
  декодирования и JSON, +1 пайплайн-тест Android (байты → JNI → C →
  JSON → сессия).
- Счётчики непрочитанных в списке чатов (бейджи, персист в chats.json).
- Нативные уведомления о входящих сообщениях (UNUserNotificationCenter):
  баннер + звук + badge; тап открывает чат; muted/ignored не уведомляют.
- Управление нодами: избранное / игнорирование / mute / удаление из nodedb
  рации (новые admin-энкодеры MeshC: remove_by_nodenum, set/remove_
  favorite_node, set/remove_ignored_node, toggle_muted_node + структурные
  тесты). Контекстное меню в sidebar и кнопки в панели информации.
- Поиск: ноды и каналы в sidebar; сообщения в открытых чатах
  (фильтр + счётчик совпадений с русской плюрализацией). Поиск нод —
  по имени/сокращению/user ID/!hex/номеру, а также модели железа
  («tbeam», «heltec») и роли («router», «client»).
- Пересылка сообщений (sheet назначения с редактируемым текстом) и
  системный шаринг (ShareLink) в контекст-меню пузыря.
- **Настройка темы (внешний вид) в macOS-приложении**: меню «MeshClient →
  Настройки… (⌘,)» → «Внешний вид»: Системная/Светлая/Тёмная
  (preferredColorScheme + @AppStorage; зеркало Android «Настройки →
  Внешний вид»). Фон чатов и пузыри следуют выбранной теме.
- **Порт всего вышеперечисленного на Android** (Kotlin/Compose): бейджи
  непрочитанных, меню нод по долгому тапу + кнопки в панели информации,
  поиск (экраны нод/каналов + сообщения в чатах), пересылка (диалог
  назначения) и системный шеринг (ACTION_SEND); mute/ignored-фильтр в
  уведомлениях foreground-сервиса. JNI: единый nativeEncodeAdminNodeOp
  (6 операций, диспетчеризация по полю AdminMessage); +7 юнит-тестов
  конвейера (unread/персист/encode-golden/ACK/NAK-откат/remove/сортировка).
  Починен buildHostJniLib: таск теперь объявляет inputs исходников (иначе
  dylib не пересобирался после правок C — UnsatisfiedLinkError).

## [0.5.0] — 2026-12-16

### Добавлено
- Compose UI для Android (этап 6): нижняя навигация (Узлы/Каналы/Карта/
  Настройки), личный и групповой чаты с пузырями, цитатами ответов,
  tapback-реакциями, пикером эмодзи, панель «Информация о ноде»,
  карта на osmdroid, полный набор настроек устройства.
- Фон чатов в стиле Telegram (узор-дудлы, светлая/тёмная темы) —
  macOS и Android.
- Подготовка к публикации: лицензия GPL-3.0, CI (C-тесты macOS/Linux,
  Swift-сборка, Android unit-тесты), CONTRIBUTING/SECURITY/CHANGELOG,
  gradle wrapper, скрипт загрузки инструментов `Scripts/fetch_tools.sh`.

### Изменено
- C-ядро переносимо на не-ARM64 платформы: asm-остров варинтов
  подключается только на ARM64, для остальных архитектур — C-фолбэк.
- Версия Android и macOS берётся из единого файла `VERSION`;
  зафиксирован NDK r27c (`ndkVersion`).
- Зависимость swift-protobuf — по URL с SemVer-диапазоном (ранее —
  локальный клон в `tools/`).
- Build-артефакты и vendored-инструменты убраны из репозитория
  (`.gitignore`, чистка истории).

## [0.4.0] — Android: foreground-сервис и UI-этапы

- Foreground-сервис `MeshtasticService` (тип `connectedDevice`,
  START_STICKY): фоновое BLE-соединение, авто-reconnect, уведомления
  о входящих сообщениях.
- Debug-консоль и юнит-тесты полного конвейера
  (байты → JNI → C-декодер → JSON → сессия, 12 сценариев).

## [0.3.0] — Android-порт: JNI-мост

- JNI-мост `Sources/MeshC/JNI/` (`meshc_event_to_json`, `mesh_jni.c`,
  10 native-методов), Kotlin-эталон API `MeshCBridge.kt`.
- Кросс-сборка `libmeshc.a` + `libmeshc_jni.so` под NDK r27c.

## [0.2.0] — переход на C-ядро и ASM

- Декодирование FromRadio и все admin-сообщения через C-ядро MeshC;
  SwiftProtobuf удалён из клиента (бинарник 12.7 МБ → 1.94 МБ).
- ARM64 asm-остров varint (`mesh_varint_asm.S`) с fuzz-проверкой
  asm-vs-ref и кросс-валидацией против SwiftProtobuf.

## [0.1.0] — первый релиз (macOS)

- BLE-транспорт Meshtastic (скан, коннект, GATT, read-цикл FromRadio).
- Личные и групповые чаты, ACK/NAK-статусы, ответы на сообщения,
  tapback-реакции, эмодзи-пикер.
- Карта узлов (MapKit), настройки устройства (owner/bluetooth/LoRa/
  позиция), редактирование каналов, история чатов в JSON,
  авто-reconnect, классификация pairing-ошибок (код 133 и др.).

[0.6.0]: https://github.com/saimw163-maker/MeshClient/commits/main
[0.5.0]: https://github.com/saimw163-maker/MeshClient/commits/main
[0.4.0]: https://github.com/saimw163-maker/MeshClient/commits/main
[0.3.0]: https://github.com/saimw163-maker/MeshClient/commits/main
[0.2.0]: https://github.com/saimw163-maker/MeshClient/commits/main
[0.1.0]: https://github.com/saimw163-maker/MeshClient/commits/main
