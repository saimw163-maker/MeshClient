package org.meshtastic.meshclient.ui

// Мост состояния UI: MeshtasticService.uiTick (Compose snapshot state) —
// читается напрямую в теле MeshClientApp (Navigation.kt) и бампается сервисом
// (poll 1с / session.onChange / результаты скана). Список найденных устройств
// идёт отдельно через MeshtasticService.discoveredState (StateFlow,
// collectAsState в SettingsScreen) — мгновенно, без ожидания poll.
// Колбэк-слушатели не годятся: чтение состояния внутри вспомогательного
// @Composable регистрируется в его собственном restart-scope, а не в scope
// вызывающего — перерисовки вызывающего не происходит.
