# CONTRIBUTING

Спасибо за интерес к проекту!

## Сообщения об ошибках и предложения

- Баги и пожелания — через [GitHub Issues](../../issues). Для багов
  используйте шаблон: укажите модель рации, версию прошивки Meshtastic,
  ОС и код ошибки (если есть).
- Уязвимости — не через публичные issues, а согласно [SECURITY.md](SECURITY.md).

## Сборка и тесты перед PR

**C-ядро (MeshC) — кросс-платформенно:**

```bash
cmake -S Sources/MeshC -B /tmp/meshc-build -DMESHCT_BUILD_TESTS=ON
cmake --build /tmp/meshc-build
ctest --test-dir /tmp/meshc-build --output-on-failure
# или на macOS:
./Scripts/run_ctests.sh
```

**macOS-приложение:**

```bash
swift build -c release   # сборка всех таргетов
swift run MeshCTests     # golden vectors + fuzz + кросс-валидация
./Scripts/make_app.sh    # .app-бандл
```

**Android:**

```bash
cd android
./gradlew :app:testDebugUnitTest
```

## Подпись macOS и уведомления

`.app`-бандл подписывается `Scripts/sign_app.sh` (вызывается из
`Scripts/make_app.sh`). Ad-hoc подпись (`codesign --sign -`) блокирует
`UNUserNotificationCenter` на macOS («Notifications are not allowed for this
application») и сбрасывает TCC-разрешение на Bluetooth после каждой
пересборки. Поэтому скрипт по умолчанию использует стабильную self-signed
идентичность **«MeshClient Dev»** (RSA-2048, 10 лет, `extendedKeyUsage =
codeSigning`):

- при первом запуске идентичность создаётся и импортируется в логический
  keychain (`build/sign-identity/` — сертификаты и ключ, не коммитятся);
  доверие политике Code Signing добавляется автоматически (best-effort;
  если не удалось — скрипт печатает команду для ручного доверия);
- повторная сборка переиспользует ту же идентичность — разрешения Bluetooth
  и уведомления переживают пересборки;
- `MESHC_SIGN_IDENTITY=<имя>` — использовать другую идентичность;
  `MESHC_SIGN_IDENTITY=` (пусто) — ad-hoc подпись (так подписываются
  CI-артефакты).

Перенос на новую машину: скопируйте `build/sign-identity/identity.p12` И
`build/sign-identity/p12-password.txt` (случайный сервисный пароль p12,
ревью P1.10 — переносите вместе с ключом) и импортируйте, либо просто
запустите `Scripts/sign_app.sh` — идентичность пересоздастся (другой
отпечаток = одноразовый сброс TCC).

Срок жизни сертификата — 10 лет; при истечении (или после сброса keychain)
идентичность пересоздаётся заново — новый отпечаток снова одноразово
сбрасывает TCC-разрешения (уведомления/Bluetooth), разрешения выдаются
заново. Если `codesign` падает с ошибкой keychain («errSecAuthFailed»,
«SecKeychainUnlock» и т.п.) — разблокируйте логический keychain:
`security unlock-keychain ~/Library/Keychains/login.keychain-db` и повторите
сборку (P3-хвост ревью 06 — задокументировано).

## Соглашения

- C-ядро: C11, `-Wall -Wextra` без новых предупреждений; публичные функции
  — только через заголовки в `Sources/MeshC/include/`; новые поля протокола
  — сначала в `mesh_codec.h`, потом в кодеке и тестах.
- Любое изменение декодера/кодера сопровождается тестом на реальных байтах
  (см. `Tests/MeshCCtests/main.c` — там есть дамп-векторы из живого firmware).
- ARM64 asm-остров варинтов менять нельзя без перепроверки fuzz-тестов
  asm-vs-ref (они в `swift run MeshCTests`).
- Kotlin/Swift: существующий стиль (комментарии на русском, MARK-секции).
- Не коммитьте build-артефакты — `.gitignore` покрывает `.build/`, `build/`,
  `android/app/.cxx/`; инструменты генерации ставятся `Scripts/fetch_tools.sh`.

## Релизы (мейнтейнеры)

Релиз — тег `v*` (`git tag -a vX.Y.Z && git push origin vX.Y.Z`). Workflow
`Release` собирает обе платформы и прикрепляет артефакты к GitHub Release:

- **Android** — `MeshClient.apk`: release-сборка, подписанная **стабильным
  ключом проекта** (обновления будущих релизов ставятся поверх без удаления).
  Ключа в репозитории НЕТ (репо публичный): он хранится у мейнтейнеров в
  `~/.meshclient/` (`.p12` + файл паролей, см. `.gitignore`) и в GitHub
  Secrets репозитория: `ANDROID_KEYSTORE_BASE64` (base64 файла),
  `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`.
  Без секретов workflow соберёт с debug-подписью и предупреждением.
  **Делайте резервную копию ключа**: его потеря сделает невозможным
  обновление установленных приложений «поверх» в будущих релизах.
- **macOS** — `MeshClient-macOS.zip` (ad-hoc подпись на CI-раннере; локальные
  сборки подписываются стабильной идентичностью — см. «Подпись macOS и
  уведомления»).

Миграция: APK 0.6.0 и ранее подписаны debug-ключом CI-раннера — для
установки нового релиза поверх такой версии приложение нужно сначала
удалить (одноразово).

## Лицензия

Отправляя PR, вы соглашаетесь, что ваш код распространяется под
[GPL-3.0](LICENSE).
