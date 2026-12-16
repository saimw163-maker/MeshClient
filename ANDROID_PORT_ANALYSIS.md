# Анализ: порт MeshClient на Android

## TL;DR

**~35% проекта переносится почти напрямую, ещё ~30% — логикой 1:1, полностью переписывать придётся UI-слой (~30%).** Самое ценное — не код, а **протокольное знание** (верифицированные против firmware 2.7.19 форматы: tapback-реакции, local admin, дамп конфигурации, quirks BLE-обмена) и **тестовая база** (1.2M проверок) — они переносятся полностью.

## Переносимость по компонентам

| Компонент | Строк | Переносимость | Что нужно для Android |
|---|---|---|---|
| **MeshC** (mesh_proto.c/h, mesh_codec.c/h) | 1277 | **~100%** | Чистый C11: только `<math/stdbool/stddef/stdint/string.h>`. Собирается Android NDK clang без изменений. Проверено: платформозависимостей нет |
| **mesh_varint_asm.s** | 78 | **~99%** | ARM64 = та же архитектура (arm64-v8a), ABI AAPCS64 общий. Единственное отличие — **префикс `_` у символов** (Apple Mach-O): `_meshc_varint_encode` → на ELF без подчёркивания. Фикс: 2 строки или `#ifdef` |
| **Протокольное знание** | — | **100%** | Номера полей, tapback-формат (верифицирован по web/Android-клиентам Meshtastic), local admin (`from==0`), copy-modify-send для `set_config`, quirks прошивки (блокирующий onRead, zero-size reads, FromNum) — всё в коде/комментариях/README |
| **Тесты MeshCTests** | 19 сценариев | **100% (C-часть)** | Те же golden-векторы и реальные байты сбоев компилируются под NDK; Kotlin-сторона повторит кросс-валидацию |
| **Models.swift** | 183 | **1:1 → Kotlin** | data classes: MeshNode, ChatMessage, Reaction, ChannelInfo, RadioLoraInfo… |
| **MeshSession.swift** | ~1300 | **логикой 1:1 → Kotlin** | Машинa состояний конфига (retry 3×8с, partial fallback), ACK/NAK-корреляция (pendingAcks/adminRequests/reactionPackets), жёсткая ручная позиция, маршрутизация входящих, чипы реакций, нормализация U+FE0F — всё переносится как есть, язык другой |
| **MeshtasticBLE.swift** | 444 | **логикой 1:1, API другой** | CoreBluetooth → **BluetoothGatt**: дренаж-цикл чтения, пробник 4с, watchdog зависших reads, чанки записи, reconnect — вся логика переносима, но вызовы другие (+ см. Android-специфику ниже) |
| **ChatStore / Diagnostics** | 119 | тривиально | JSON-файл в `filesDir` / logcat + файл |
| **HardwareModelLabels** | 157 | скриптом | Тот же генератор из тех же .proto |
| **MeshtasticProto** (Swift generated) | 40 941 | **нет** | Заменить: (а) `protoc --java_out` из тех же protobufs, или (б) лучше — **расширить MeshC** на set_owner/set_config-кодирование и вообще выбросить protobuf-рантайм из клиента |
| **MeshClient UI** (SwiftUI) | 1798 | **нет (переписать)** | Jetpack Compose: тот же UX-макет (список+деталь, чаты, реакции-чипы, пикер эмодзи, карта, настройки) |
| **Карта (MapKit)** | — | нет | **osmdroid** (OSM-тайлы, без API-ключа) или Google Maps (нужен ключ + GMS) |
| **Сборка (.app-бандл, скрипты)** | — | нет | Gradle + NDK (CMake для MeshC) |

## Android-специфика (чего не было на macOS)

1. **BLE**:
   - дефолтный MTU 23 (20 байт payload) — нужен `requestMtu(512)` (прошивка Meshtastic сама запрошивает 517); наша логика чанков «MTU−3» переносится напрямую;
   - `WRITE_TYPE_WITH_RESPONSE` для ToRadio — как сейчас;
   - колбэки GATT приходят в binder-поток — нужен свой executor (аналог `bleQueue`);
   - разрешения: API 31+ — `BLUETOOTH_SCAN`/`BLUETOOTH_CONNECT`; API ≤30 — **location permission для сканирования**.
2. **Фоновый режим**: Android убивает BLE в фоне — нужен **foreground service** с type `connectedDevice` (API 34+) + уведомления. На macOS этой проблемы нет (приложение в фокусе). Это самая объёмная новая часть (~3–5 дней).
3. **Уведомления о новых сообщениях** — NotificationChannel + привязка к foreground service.
4. **protobuf**: либо `protoc java_out` (Java/Kotlin-классы из тех же .proto), либо расширить MeshC и не тащить рантайм вообще (рекомендую — ядро уже покрывает 90% сообщений).

## Рекомендуемая архитектура порта

```
┌────────────────────────────────────────────┐
│ Android UI (Jetpack Compose, Kotlin)       │  ← переписать (~2–3 недели)
├────────────────────────────────────────────┤
│ Kotlin-слой сессии (аналог MeshSession)    │  ← логика 1:1 (~1–1.5 недели)
│ BLE-транспорт на BluetoothGatt             │  ← логика 1:1 + Android-специфика
│ Foreground service + уведомления           │  ← новое (~3–5 дней)
├────────────────────────────────────────────┤
│ JNI-мост (тонкий: byte[] in/out + события) │  ← новый (~2–3 дня)
├────────────────────────────────────────────┤
│ MeshC (тот же C, сборка NDK/CMake)         │  ← переносится (~1–2 дня,
│ + asm varint (фикс префикса символов)      │     asm — 2 строки)
└────────────────────────────────────────────┘
```

**JNI-поверхность (предложение)**: события `MeshcFromRadioEvent` — C-структура с char-массивами; самый простой и отлаживаемый мост — функция `meshc_event_to_json(evt, buf, cap)` → Kotlin парсит через встроенный `org.json`. Для мессенджера (пакеты/сек) оверхед ничтожен. Альтернатива — JNI-доступ к полям структуры по смещениям (хрупко, не рекомендую).

## Этапы и оценки

| Этап | Содержание | Оценка |
|---|---|---|
| 1. C-ядро под NDK ✅ **ВЫПОЛНЕНО** | CMake-сборка MeshC (`Sources/MeshC/CMakeLists.txt`), фикс asm-символов (`.S` + условный префикс `MESHC_SYM`), pure-C тесты (`Tests/MeshCCtests`, 800 099 проверок), скрипт `Scripts/run_ctests.sh` (host-прогон + ELF-кросс-сборка asm). Попутно найден и исправлен реальный баг: asm-декодер varint не проверял границы ввода (чтение за конец буфера на обрезанных данных) | 1–2 дня |
| 2. Расширение MeshC ✅ **ВЫПОЛНЕНО** | кодирование set_owner/set_config (bluetooth+lora полной секции, включая repeated ignore_incoming, pa_fan_disabled, fem_lna_mode, config_ok_to_mqtt)/set_fixed_position/remove_fixed_position; fallback-декодер и protobuf из MeshClientCore удалены (MeshtasticProto остался только в тестах для кросс-валидации); **бинарник 12.7 МБ → 1.94 МБ (-85%)**, bundle 14 МБ → 3.6 МБ; кросс-тест C-кодеров ↔ SwiftProtobuf | 2–3 дня |
| 3. JNI-мост ✅ **ВЫПОЛНЕНО** | `meshc_event_to_json` (C-сериализация событий в плоский JSON, hex для бинарных полей); `Sources/MeshC/JNI/mesh_jni.c` — 10 native-методов (кодирование ToRadio + декодирование FromRadio→JSON); Kotlin-эталон `MeshCBridge.kt`; CMake-таргет `meshc_jni` (NDK/JDK); **NDK r27c установлен** (~/Library/Android/sdk/ndk/27.2.12479018): артефакты `libmeshc.a` + `libmeshc_jni.so` (ELF ARM64) + Android-тесты собираются; хост-JNI-тесты (JDK 25, 17 проверок) — поймали и зафиксировали **use-after-free** (сериализация после ReleaseByteArrayElements) и static-буфер (потокобезопасность) | 2–3 дня |
| 4. Kotlin BLE + сессия ✅ **ВЫПОЛНЕНО** | `android/` — Gradle 8.13 + AGP 8.9 + Kotlin 2.1 + NDK r27c + SDK 35: `MeshtasticBle.kt` (BluetoothGatt: requestMtu(517), чанки MTU−3, CCCD-нотификации, дренаж/пробник 4с/watchdog 8с — логика 1:1 с macOS), `MeshSession.kt` (полный порт: конфиг-цикл с ретраями, узлы/каналы/разговоры, ACK/NAK/реакции, manual lock, все отправители через JNI), `MeshEvents.kt` (JSON-парсер), ChatStore/Diagnostics/HardwareModelLabels, debug-MainActivity; **APK 1 МБ с libmeshc_jni.so (arm64-v8a)**; **11 JVM unit-тестов полного конвейера** (байты → JNI → C-декодер → JSON → парсер → сессия): перехваченные пакеты firmware 2.7.19, manual lock, реакции, DM/broadcast, round-trip отправки, ACK/NAK — все зелёные; тесты поймали баг агрегации реакций (не присваивался emoji чипа) | 1.5–2 недели |
| 5. Foreground service + уведомления ✅ **ВЫПОЛНЕНО** | `MeshtasticService.kt`: foreground-сервис с типом `connectedDevice` (API 34+: permission + manifest-type), START_STICKY, **авто-reconnect по сохранённому адресу** (SharedPreferences + `connectByAddress` через кэш адаптера — переживает смерть процесса), два канала уведомлений (ongoing-сервис LOW + сообщения DEFAULT), уведомление о входящем сообщении (тап → MainActivity); `MeshSession.onIncomingMessage`-хук; MainActivity переведена на сервис-ориентированную poll-модель + запрос BLE/notification-разрешений; хук-тест в юнит-наборе (**12 тестов зелёные**); APK 1.05 МБ. Рантайм-проверка сервиса/уведомлений на устройстве — остаётся (нет Android-устройства в окружении) | 3–5 дней |
| 6. Compose UI ✅ **ВЫПОЛНЕНО** | Material3 UI (BOM 2024.12): нижняя навигация (Узлы/Каналы/Карта/Настройки) + стек чатов; экраны — список нод (индикатор «в эфире», хопы, 📍, превью), каналы (+создание), личный/групповой чат (пузыри, цитаты ответов, хопы, статусы, tapback-чипы + быстрые реакции по долгому тапу, ответ/копирование, пикер эмодзи ~170), настройки (подключение/скан, устройство, set_owner, Bluetooth-режимы, LoRa-регион/preset/hop, координаты с жёсткой фиксацией), карта osmdroid (OSM-тайлы, маркеры нод, центрирование на своей ноде); мост состояния: session.onChange → слушатели сервиса → Compose (+poll 1с); **12/12 юнит-тестов, APK 10.2 МБ** (Compose + osmdroid + libmeshc_jni.so) | 2–3 недели |

## Итог: порт завершён (этапы 1–6)

Один C-источник истины (`Sources/MeshC`) собирается и под macOS (SPM), и под
Android (NDK/gradle externalNativeBuild); протокольное знание, тесты и admin-
кодирование общие. Осталось: рантайм-верификация на устройстве (BLE, сервис,
уведомления, карта) — в окружении порта Android-устройства отсутствовали.
| 7. Верификация на устройстве | живой тест против firmware 2.7.x, отладка по логам | ~1 неделя |
| **Итого** | | **~1.5–2.5 месяца** фокуса |

## Стратегическая заметка

Существует **официальное Android-приложение Meshtastic** (открытый Kotlin-код, `meshtastic/Meshtastic-Android`) — его BLE-слой и foreground service можно использовать как **эталонный референс** Android-специфики (тот же репозиторий уже цитировался при верификации tapback-формата). Наш козырь против него — общий C-кодек с macOS-версией (одна протокольная кодовая база, синхронные фиксы) и уже найденные/задокументированные протокольные секреты.

## Вывод

Порт **целесообразен и дёшев относительно полноценной разработки с нуля**: самое трудное (реверс-инжиниринг протокола против firmware, форматы реакций, admin-потоки, отладка на живом устройстве) уже сделано и задокументировано. Переносится ядро + тесты + вся доменная логика; переписываются только BLE-вызовы, UI и добавляется foreground service.
