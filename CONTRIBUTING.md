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

## Лицензия

Отправляя PR, вы соглашаетесь, что ваш код распространяется под
[GPL-3.0](LICENSE).