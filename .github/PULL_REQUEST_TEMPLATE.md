## Что делает этот PR

<!-- Кратко: проблема / изменение -->

## Связанные issues

<!-- Closes #123 -->

## Чек-лист

- [ ] C-ядро: `./Scripts/run_ctests.sh` (или cmake+ctest) — зелёные
- [ ] Swift: `swift build -c release` и `swift run MeshCTests` — зелёные
- [ ] Android (если затронуты): `./gradlew :app:testDebugUnitTest` — зелёные
- [ ] Изменения протокольного кода покрыты тестами на реальных байтах
- [ ] README/CHANGELOG обновлены (если нужно)