package org.meshtastic.meshclient.ui

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.foundation.BorderStroke
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.ContextCompat
import org.meshtastic.meshclient.Diagnostics
import org.meshtastic.meshclient.MeshtasticService
import java.text.SimpleDateFormat
import java.util.Locale

/** Регионы LoRa (порт DeviceSettingsView.regionOptions) */
internal val regionOptions: List<Pair<Int, String>> = listOf(
    0 to "Не задан", 1 to "США (US 915)", 2 to "Европа 433 (EU_433)",
    3 to "Европа 868 (EU_868)", 4 to "Китай (CN 470)", 5 to "Япония (JP 920)",
    6 to "ANZ (AU/NZ/BR)", 7 to "Корея (KR 920)", 8 to "Тайвань (TW 920)",
    9 to "Россия (RU 868)", 10 to "Индия (IN 865)", 11 to "Новая Зеландия 865",
    12 to "Таиланд (TH 920)", 13 to "2.4 ГГц (LORA_24)",
    14 to "Украина 433 (UA_433)", 15 to "Украина 868 (UA_868)",
)

/** Modem-пресеты (порт DeviceSettingsView.presetOptions) */
internal val presetOptions: List<Pair<Int, String>> = listOf(
    0 to "LongFast", 1 to "LongSlow", 2 to "VeryLongSlow", 3 to "MediumSlow",
    4 to "MediumFast", 5 to "ShortSlow", 6 to "ShortFast", 7 to "LongModerate",
    8 to "ShortTurbo", 9 to "LongTurbo", 10 to "LiteFast", 11 to "LiteSlow",
    12 to "NarrowFast", 13 to "NarrowSlow",
)

@Composable
fun SettingsScreen(version: Int) {
    // Прямая подписка на тик сервиса в своём scope (чтение uiTick) — экран
    // гарантированно перерисовывается на каждое обновление; параметр version
    // от родителя scope надёжно не инвалидирует (см. NodesScreen).
    MeshtasticService.uiTick.value
    val service = MeshtasticService.instance ?: run {
        NotReadyPlaceholder()
        return
    }
    val session = service.session
    val ble = service.ble

    // Диагностика: экран перерисовывается вместе с тиком версии? (каждый 5-й тик)
    androidx.compose.runtime.LaunchedEffect(version) {
        if (version % 5 == 0) {
            Diagnostics.log("settings: version=$version devices=${ble.discoveredSnapshot().size}")
        }
    }

    Column(
        Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        // version передаётся в каждую секцию: в strong-skipping режиме вызов секции с
        // неизменными параметрами (service/session/ble) ПРОПУСКАЕТСЯ при
        // перерисовке экрана — поля сессии (statusText/connected/nodes…) не
        // являются Compose-state и подписки не создают. Изменение параметра
        // version (тик сервиса, 1с) принудительно перерисовывает секцию, и
        // она перечитывает свежие данные сессии.
        ConnectionSection(service, session, ble, version)
        AppearanceSection(version)
        DeviceInfoSection(session, version)
        OwnerSection(session, version)
        BluetoothSection(session, version)
        LoraSection(session, version)
        PositionSection(session, version)
        PhoneGpsSection(session, version)
        ChatPositionsSection(session, version)
        AlertsSection(session, version)
        DiagnosticsSection()
        HelpSection()
        Spacer(Modifier.height(24.dp))
    }
}

// ---- Секция: диагностика ----

@Composable
private fun DiagnosticsSection() {
    var showLog by remember { mutableStateOf(false) }
    Card {
        Column(
            Modifier.fillMaxWidth().padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text("Диагностика", fontSize = 14.sp, fontWeight = FontWeight.Medium)
            Text(
                "Журнал работы приложения: подключения, трассировка маршрутов, " +
                    "ошибки. Копируйте или отправляйте копию для отчёта о проблеме.",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
            OutlinedButton(onClick = { showLog = true }) {
                Text("Открыть журнал", fontSize = 13.sp)
            }
        }
    }
    if (showLog) {
        DiagnosticsLogOverlay(onClose = { showLog = false })
    }
}

/** Полноэкранный журнал: хвост файла, автообновление каждые 3 с, копирование
    в буфер и отправка (порт DiagnosticsLogView.swift macOS) */
@Composable
private fun DiagnosticsLogOverlay(onClose: () -> Unit) {
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    var text by remember { mutableStateOf(Diagnostics.tailLines()) }
    var note by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(Unit) {
        while (true) {
            text = Diagnostics.tailLines()
            kotlinx.coroutines.delay(3000)
        }
    }

    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Surface(
            Modifier.fillMaxSize(),
            color = MaterialTheme.colorScheme.background,
        ) {
            Column(
                Modifier.fillMaxSize().padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    TextButton(onClick = onClose) { Text("← Назад", fontSize = 13.sp) }
                    Text("Журнал диагностики", fontSize = 14.sp, fontWeight = FontWeight.Medium)
                    Spacer(Modifier.weight(1f))
                    TextButton(onClick = {
                        clipboard.setText(AnnotatedString(text))
                        note = "Скопировано (~${text.length / 1024} КБ)"
                    }) { Text("Копировать", fontSize = 13.sp) }
                    TextButton(onClick = {
                        val intent = Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_SUBJECT, "MeshClient: журнал диагностики")
                            putExtra(Intent.EXTRA_TEXT, text)
                        }
                        context.startActivity(Intent.createChooser(intent, "Отправить журнал"))
                    }) { Text("Отправить", fontSize = 13.sp) }
                }
                note?.let {
                    Text(it, fontSize = 11.sp, color = MaterialTheme.colorScheme.secondary)
                }
                Text(
                    text,
                    fontSize = 10.sp,
                    fontFamily = FontFamily.Monospace,
                    modifier = Modifier.fillMaxWidth().weight(1f).verticalScroll(rememberScrollState()),
                )
            }
        }
    }
}

// ---- Секция: справка ----

@Composable
private fun HelpSection() {
    var showHelp by remember { mutableStateOf(false) }
    Card {
        Column(
            Modifier.fillMaxWidth().padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text("Справка", fontSize = 14.sp, fontWeight = FontWeight.Medium)
            Text(
                "Описание всех возможностей приложения: подключение, чаты, карта, " +
                    "управление нодами, трассировка маршрута, уровень приёма, " +
                    "телеметрия и настройки.",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
            OutlinedButton(onClick = { showHelp = true }) {
                Text("Открыть справку", fontSize = 13.sp)
            }
        }
    }
    if (showHelp) {
        HelpOverlay(onClose = { showHelp = false })
    }
}

/** Полноэкранная справка: Markdown-документ (assets/help.md — зеркало
    docs/HELP.md), отрисовка через MarkdownView (порт HelpView.swift macOS).
    Скролл — на самой справке (документ длинный). */
@Composable
private fun HelpOverlay(onClose: () -> Unit) {
    val context = LocalContext.current
    val markdown = remember {
        runCatching {
            context.assets.open("help.md").bufferedReader().use { it.readText() }
        }.getOrDefault("# Справка\n\nНе удалось загрузить документ справки.")
    }
    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Surface(
            Modifier.fillMaxSize(),
            color = MaterialTheme.colorScheme.background,
        ) {
            Column(
                Modifier.fillMaxSize().padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    TextButton(onClick = onClose) { Text("← Назад", fontSize = 13.sp) }
                    Text("Справка", fontSize = 14.sp, fontWeight = FontWeight.Medium)
                }
                MarkdownView(
                    markdown = markdown,
                    modifier = Modifier.fillMaxWidth().weight(1f).verticalScroll(rememberScrollState()),
                )
            }
        }
    }
}

// ---- Секция: подключение ----

@Composable
private fun ConnectionSection(
    service: MeshtasticService,
    session: org.meshtastic.meshclient.MeshSession,
    ble: org.meshtastic.meshclient.MeshtasticBle,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    SectionCard("Устройство и подключение") {
        InfoRow("Статус", if (session.connected) "подключено" else "не подключено")
        // К какой рации подключено (порт connectedDeviceName из sidebar macOS):
        // у сети несколько раций, конфигурация каналов у каждой своя
        service.ble.connectedDeviceName?.let { InfoRow("Рация", it) }
        if (session.myNodeNum != 0u) {
            InfoRow("Моя нода", "!%08x".format(session.myNodeNum.toLong()))
        }
        InfoRow("Конфигурация", if (session.configReady) "загружена" else "…")
        if (session.statusText.isNotEmpty()) InfoRow("Статус", session.statusText)
        session.lastError?.let { InfoRow("Ошибка", it) }

        Spacer(Modifier.height(8.dp))
        Button(
            onClick = { ble.startScanning() },
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Сканировать рации")
        }
        if (session.connected) {
            // Отключиться (порт кнопки секции «Устройство» sidebar macOS);
            // ручное отключение останавливает авто-reconnect (MeshtasticBle)
            Spacer(Modifier.height(8.dp))
            OutlinedButton(
                onClick = { ble.disconnect() },
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text("Отключиться")
            }
        }
        Spacer(Modifier.height(8.dp))
        // Список устройств — прямая подписка на StateFlow сервиса
        // (onDiscovered → discoveredState): обновление мгновенно, на каждом
        // результате скана, и НЕ зависит от перерисовки по параметру version.
        val devices by service.discoveredState.collectAsState()
        // Диагностика: что UI реально видит
        androidx.compose.runtime.LaunchedEffect(devices.size) {
            Diagnostics.log("UI: список устройств = ${devices.size}")
        }
        if (devices.isEmpty()) {
            Text(
                "Устройства не найдены",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline,
            )
            // Семантика BLE: подключённая (или авто-переподключаемая) рация
            // прекращает вещание и в результатах скана невидима — выглядит
            // как «сканирование не работает». Подсказка: сначала отключиться
            Text(
                if (session.connected) {
                    "Рация подключена — подключённые рации не вещают и в " +
                        "скане не видны. Нажмите «Отключиться», затем " +
                        "«Сканировать рации» — рация появится в списке."
                } else {
                    "В скане видны только рации, которые сейчас вещают: " +
                        "подключённая рация невидима, выключенная рация не " +
                        "вещает. Включите рацию и подойдите ближе."
                },
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
        } else {
            devices.forEach { device ->
                OutlinedButton(
                    onClick = { service()?.connectTo(device.address) },
                    modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
                ) {
                    Text("${device.name}  (${device.rssi} dBm)")
                }
            }
        }
    }
}

private fun service(): MeshtasticService? = MeshtasticService.instance

// ---- Секция: информация об устройстве ----

@Composable
private fun DeviceInfoSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    val info = session.deviceInfo
    SectionCard("Информация об устройстве") {
        info.firmwareVersion?.let { InfoRow("Прошивка", it) }
        info.firmwareEdition?.let { InfoRow("Выпуск", it) }
        info.deviceID?.let { InfoRow("Device ID", it) }
        info.rebootCount?.let { InfoRow("Перезагрузок", it.toString()) }
        info.nodedbCount?.let { InfoRow("Нод в базе", it.toString()) }
        info.pairingModeText?.let { InfoRow("Bluetooth", it) }
        info.connectedAt?.let {
            InfoRow(
                "Подключено с",
                SimpleDateFormat("dd.MM HH:mm", Locale.getDefault()).format(it),
            )
        }
        // Телеметрия своей ноды: батарея, напряжение, загрузка канала,
        // эфирное время, аптайм, датчики (TELEMETRY_APP) — порт DeviceView.swift
        val myNode = session.node(session.myNodeNum)
        if (myNode != null && hasTelemetryData(myNode)) {
            TelemetryInfoRows(myNode, labelFontSize = 13.sp)
        }
    }
}

// ---- Секция: владелец ----

@Composable
private fun OwnerSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    // После подключения поля заполняются текущими именами владельца своей
    // ноды (из базы узлов). remember привязан к значению: когда рация
    // сообщает новое имя — поле обновляется; пока значение стабильно,
    // правки пользователя сохраняются.
    val myNode = session.node(session.myNodeNum)
    var longName by remember(myNode?.longName) { mutableStateOf(myNode?.longName ?: "") }
    var shortName by remember(myNode?.shortName) { mutableStateOf(myNode?.shortName ?: "") }
    SectionCard("Имя владельца (set_owner)") {
        OutlinedTextField(
            value = longName,
            onValueChange = { longName = it.take(40) },
            label = { Text("Полное имя (≤40)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = shortName,
            onValueChange = { shortName = it.take(4) },
            label = { Text("Короткое имя (≤4)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        Button(
            onClick = { session.setDeviceOwnerNames(longName.trim(), shortName.trim()) },
            enabled = longName.isNotBlank() && shortName.isNotBlank(),
            modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
        ) {
            Text("Сохранить имена")
        }
    }
}

// ---- Секция: Bluetooth ----

@Composable
private fun BluetoothSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    val current = session.bluetoothInfo
    // Поле PIN заполняется текущим значением рации (если задан)
    var fixedPin by remember(current?.fixedPin) {
        mutableStateOf(current?.fixedPin?.takeIf { it > 0u }?.toString() ?: "")
    }
    SectionCard("Bluetooth-спаривание") {
        if (current != null) {
            InfoRow(
                "Текущий режим",
                when (current.modeRaw) {
                    0 -> "Random PIN"
                    1 -> "Fixed PIN"
                    2 -> "No PIN (открытый API)"
                    else -> "код ${current.modeRaw}"
                },
            )
            if (current.fixedPin > 0u) InfoRow("PIN", current.fixedPin.toString())
        } else {
            Text("Конфигурация ещё не загружена", fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline)
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { session.setBluetoothPairing(0, 0u) },
                modifier = Modifier.weight(1f),
            ) { Text("Random PIN") }
            OutlinedButton(
                onClick = {
                    val pin = fixedPin.toUIntOrNull()
                    if (pin != null) session.setBluetoothPairing(1, pin)
                },
                modifier = Modifier.weight(1f),
                enabled = fixedPin.toUIntOrNull() != null,
            ) { Text("Fixed PIN") }
            OutlinedButton(
                onClick = { session.setBluetoothPairing(2, 0u) },
                modifier = Modifier.weight(1f),
            ) { Text("No PIN") }
        }
        OutlinedTextField(
            value = fixedPin,
            onValueChange = { fixedPin = it.filter { c -> c.isDigit() }.take(9) },
            label = { Text("Фиксированный PIN (для Fixed PIN)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
        )
        if (current?.modeRaw == 2) {
            Text(
                "Внимание: No PIN открывает API без пароля — только для отладки",
                fontSize = 11.sp,
                color = MaterialTheme.colorScheme.error,
            )
        }
    }
}

// ---- Секция: LoRa ----

@Composable
private fun LoraSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    var showRegionPicker by remember { mutableStateOf(false) }
    var showPresetPicker by remember { mutableStateOf(false) }
    val lora = session.loraInfo
    // Поле hop limit заполняется текущим значением рации
    var hopLimit by remember(lora?.hopLimit) {
        mutableStateOf(lora?.hopLimit?.toString() ?: "")
    }

    SectionCard("LoRa-настройки") {
        if (lora != null) {
            InfoRow(
                "Регион",
                regionOptions.firstOrNull { it.first == lora.regionRaw }?.second ?: "код ${lora.regionRaw}",
            )
            InfoRow(
                "Preset",
                presetOptions.firstOrNull { it.first == lora.modemPresetRaw }?.second
                    ?: "код ${lora.modemPresetRaw}",
            )
            InfoRow("Hop limit", lora.hopLimit.toString())
            if (lora.txPower != 0) InfoRow("Tx power", "${lora.txPower} dBm")
        } else {
            Text("Конфигурация ещё не загружена", fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline)
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { showRegionPicker = true },
                modifier = Modifier.weight(1f),
            ) { Text("Регион…") }
            OutlinedButton(
                onClick = { showPresetPicker = true },
                modifier = Modifier.weight(1f),
            ) { Text("Preset…") }
        }
        OutlinedTextField(
            value = hopLimit,
            onValueChange = { hopLimit = it.filter { c -> c.isDigit() }.take(2) },
            label = { Text("Hop limit (0–7)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
        )
        Button(
            onClick = {
                val current = session.loraInfo ?: return@Button
                val hop = hopLimit.toUIntOrNull() ?: current.hopLimit
                session.setLoRa(current.regionRaw, current.modemPresetRaw, hop)
            },
            modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
        ) {
            Text("Применить LoRa")
        }
    }

    if (showRegionPicker) {
        OptionPickerDialog(
            title = "Регион",
            options = regionOptions,
            onDismiss = { showRegionPicker = false },
            onPick = { raw ->
                val current = session.loraInfo
                if (current != null) {
                    session.setLoRa(raw, current.modemPresetRaw, current.hopLimit)
                }
                showRegionPicker = false
            },
        )
    }
    if (showPresetPicker) {
        OptionPickerDialog(
            title = "Modem preset",
            options = presetOptions,
            onDismiss = { showPresetPicker = false },
            onPick = { raw ->
                val current = session.loraInfo
                if (current != null) {
                    session.setLoRa(current.regionRaw, raw, current.hopLimit)
                }
                showPresetPicker = false
            },
        )
    }
}

@Composable
private fun OptionPickerDialog(
    title: String,
    options: List<Pair<Int, String>>,
    onDismiss: () -> Unit,
    onPick: (Int) -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            Column {
                options.forEach { (raw, label) ->
                    TextButton(
                        onClick = { onPick(raw) },
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(label, modifier = Modifier.fillMaxWidth())
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("Закрыть") }
        },
    )
}

// ---- Секция: координаты ----

@Composable
private fun PositionSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    val manual = session.manualPosition
    val myNode = session.node(session.myNodeNum)
    // Поля координат заполняются текущей позицией своей ноды (если транслируется)
    var lat by remember(myNode?.latitude) { mutableStateOf(myNode?.latitude?.toString() ?: "") }
    var lon by remember(myNode?.longitude) { mutableStateOf(myNode?.longitude?.toString() ?: "") }
    var alt by remember(myNode?.altitude) { mutableStateOf(myNode?.altitude?.toString() ?: "") }

    SectionCard("Фиксированные координаты") {
        if (manual != null) {
            Surface(color = MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)) {
                Text(
                    "🔒 Жёсткая фиксация активна — broadcast-позиции игнорируются, пока не сбросите",
                    fontSize = 12.sp,
                    modifier = Modifier.padding(8.dp),
                )
            }
        } else if (!session.connected) {
            // Раньше «Задать» без подключения молча проигрывало (ошибка
            // жила в другой секции) — явно предупреждаем здесь
            Text(
                "Нет подключения к рации — координаты можно задать только " +
                    "после подключения (раздел «Устройство и подключение»)",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline,
            )
        }
        myNode?.let { node ->
            if (node.hasValidPosition) {
                InfoRow(
                    "Текущая позиция",
                    String.format(java.util.Locale.US, "%.5f, %.5f", node.latitude!!, node.longitude!!) +
                        (node.altitude?.let { " · $it м" } ?: ""),
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(
                value = lat,
                onValueChange = { lat = it },
                label = { Text("Широта") },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
            OutlinedTextField(
                value = lon,
                onValueChange = { lon = it },
                label = { Text("Долгота") },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
        }
        OutlinedTextField(
            value = alt,
            onValueChange = { alt = it },
            label = { Text("Высота, м (опционально)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        Row(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
        ) {
            Button(
                onClick = {
                    val latD = lat.replace(',', '.').toDoubleOrNull() ?: return@Button
                    val lonD = lon.replace(',', '.').toDoubleOrNull() ?: return@Button
                    val altI = alt.toIntOrNull()
                    session.setFixedPosition(latD, lonD, altI)
                },
                enabled = lat.replace(',', '.').toDoubleOrNull() != null &&
                    lon.replace(',', '.').toDoubleOrNull() != null,
                modifier = Modifier.weight(1f),
            ) {
                Text("Задать")
            }
            OutlinedButton(
                onClick = { session.removeFixedPosition() },
                modifier = Modifier.weight(1f),
            ) {
                Text("Сбросить")
            }
        }
    }
}

// ---- Секция: GPS телефона для своей ноды ----

/**
 * «GPS телефона для своей ноды»: позиция своей ноды берётся с GPS телефона
 * (карта, центрирование, расстояния) — когда у рации нет GPS-фикса. При
 * включении запрашивается разрешение геолокации; статус — фикс / ожидание /
 * ошибка (нет разрешения / геолокация выключена).
 */
@Composable
/** Позиционные рассылки каналов в чатах каналов: переключатель показа
    сообщений (по умолчанию выключено — позиции только обновляют координаты
    нод на карте, как в официальном клиенте Meshtastic) */
private fun ChatPositionsSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    val enabled = session.showChannelPositions

    SectionCard("Геопозиции в чатах") {
        Text(
            "Позиции, которые рации других узлов транслируют в канал " +
                "(LongFast и др.), обновляют их координаты на карте. Показывать " +
                "их сообщениями в чатах каналов — по умолчанию выключено (как в " +
                "официальном клиенте Meshtastic): авто-рассылки не заспамляют " +
                "чаты. Личные позиции (отправленные в личный чат) показываются " +
                "всегда.",
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(
                "Показывать рассылки каналов в чатах",
                fontSize = 14.sp,
                modifier = Modifier.weight(1f),
            )
            Switch(
                checked = enabled,
                onCheckedChange = { on ->
                    session.setShowChannelPositions(on)
                },
            )
        }
    }
}

@Composable
private fun AlertsSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)

    SectionCard("Алерты нод") {
        Text(
            "Уведомление, когда батарея ноды опускается ниже порога или " +
                "нода не слышна N часов. Новая нода уведомляется при первом " +
                "упоминании в сети после загрузки базы — вне зависимости от " +
                "«только для избранных»; при переподключении дамп базы " +
                "молчит. Учитываются только реальные проценты батареи: " +
                "питание USB и неизвестный уровень игнорируются. Своя нода " +
                "не алертится.",
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        // Включить алерты
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Включить алерты нод", fontSize = 14.sp, modifier = Modifier.weight(1f))
            Switch(
                checked = session.alertsEnabled,
                onCheckedChange = { on -> session.setAlertsEnabled(on) },
            )
        }
        // Новая нода в сети
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Новая нода в сети", fontSize = 14.sp, modifier = Modifier.weight(1f))
            Switch(
                checked = session.notifyAboutNewNodes,
                onCheckedChange = { on -> session.setNotifyAboutNewNodes(on) },
            )
        }
        // Нода пропала (не слышна N часов)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Нода пропала (не слышна N ч)", fontSize = 14.sp, modifier = Modifier.weight(1f))
            Switch(
                checked = session.notHeardAlertEnabled,
                onCheckedChange = { on -> session.setNotHeardAlertEnabled(on) },
            )
        }
        // Только избранные
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Только для избранных нод", fontSize = 14.sp, modifier = Modifier.weight(1f))
            Switch(
                checked = session.alertsFavoritesOnly,
                onCheckedChange = { on -> session.setAlertsFavoritesOnly(on) },
            )
        }
        // Порог батареи (5...50%, шаг 5)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Порог батареи", fontSize = 14.sp, modifier = Modifier.weight(1f))
            TextButton(onClick = { session.setBatteryAlertThreshold(session.batteryAlertThreshold - 5) }) {
                Text("−", fontSize = 16.sp)
            }
            Text("${session.batteryAlertThreshold}%", fontSize = 13.sp)
            TextButton(onClick = { session.setBatteryAlertThreshold(session.batteryAlertThreshold + 5) }) {
                Text("+", fontSize = 16.sp)
            }
        }
        // Порог «не слышна» (1...168 ч, шаг 1)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text("Не слышна", fontSize = 14.sp, modifier = Modifier.weight(1f))
            TextButton(onClick = { session.setNotHeardAlertHours(session.notHeardAlertHours - 1) }) {
                Text("−", fontSize = 16.sp)
            }
            Text("${session.notHeardAlertHours} ч", fontSize = 13.sp)
            TextButton(onClick = { session.setNotHeardAlertHours(session.notHeardAlertHours + 1) }) {
                Text("+", fontSize = 16.sp)
            }
        }
    }
}

@Composable
private fun PhoneGpsSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    val enabled = session.phoneGpsEnabled
    val fix = session.phoneGpsFix
    val error = session.phoneGpsError
    val context = LocalContext.current

    // Запрос разрешения геолокации при включении тумблера
    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) {
            MeshtasticService.instance?.setPhoneGpsEnabled(true)
        } else {
            session.setPhoneGpsError("Нет разрешения на геолокацию — включите в настройках Android")
        }
    }

    SectionCard("GPS телефона для своей ноды") {
        Text(
            "Позиция своей ноды берётся с GPS телефона (карта, центрирование, " +
                "расстояния) — когда у рации нет GPS-фикса. Позиция от рации " +
                "при этом игнорируется.",
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(
                "Использовать GPS телефона",
                fontSize = 14.sp,
                modifier = Modifier.weight(1f),
            )
            Switch(
                checked = enabled,
                onCheckedChange = { on ->
                    if (on) {
                        val hasPerm = ContextCompat.checkSelfPermission(
                            context, Manifest.permission.ACCESS_FINE_LOCATION
                        ) == PackageManager.PERMISSION_GRANTED
                        if (hasPerm) {
                            MeshtasticService.instance?.setPhoneGpsEnabled(true)
                        } else {
                            permissionLauncher.launch(Manifest.permission.ACCESS_FINE_LOCATION)
                        }
                    } else {
                        MeshtasticService.instance?.setPhoneGpsEnabled(false)
                    }
                },
            )
        }
        // Статус GPS (ошибка — выше всего: даже при выключенном тумблере
        // показываем причину, по которой GPS не заработал)
        Spacer(Modifier.height(4.dp))
        when {
            error != null -> Text(
                "⚠ $error",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.error,
            )
            !enabled -> Text(
                "Выключено — позиция своей ноды берётся с рации.",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline,
            )
            fix != null -> Text(
                "📍 Фикс: " + String.format(Locale.US, "%.5f, %.5f", fix.latitude, fix.longitude) +
                    String.format(Locale.US, " (±%.0f м)", fix.accuracy),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.primary,
            )
            else -> Text(
                "Ожидание фикса GPS…",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
        }
    }
}

// ---- Хелперы ----

@Composable
private fun SectionCard(title: String, content: @Composable () -> Unit) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp)) {
            Text(title, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
            Spacer(Modifier.height(8.dp))
            content()
        }
    }
}

@Composable
private fun InfoRow(label: String, value: String) {
    Row(
        Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(label, fontSize = 13.sp, color = MaterialTheme.colorScheme.secondary)
        Text(value, fontSize = 13.sp, fontWeight = FontWeight.Medium)
    }
}

// ---- Секция: внешний вид ----

/**
 * Выбор темы: Система (следует настройкам телефона) / Светлая / Тёмная.
 * Выбор сохраняется (AppThemeStore → SharedPreferences) и применяется
 * мгновенно — без пересоздания Activity.
 */
@Composable
private fun AppearanceSection(version: Int) {
    MeshtasticService.uiTick.value // подписка на тик в своём scope (см. NodesScreen)
    val context = LocalContext.current
    SectionCard("Внешний вид") {
        Text("Тема", fontSize = 13.sp, color = MaterialTheme.colorScheme.secondary)
        Spacer(Modifier.height(4.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            AppTheme.entries.forEach { t ->
                val selected = AppThemeStore.theme.value == t
                // Кнопки одного веса (все контурные, одинаковая форма) —
                // выбранная выделяется яркой рамкой primary, остальные
                // приглушены; ничего не выглядит «жирнее» остальных
                OutlinedButton(
                    onClick = { AppThemeStore.set(context, t) },
                    modifier = Modifier.weight(1f),
                    border = BorderStroke(
                        width = if (selected) 2.dp else 1.dp,
                        color = if (selected) {
                            MaterialTheme.colorScheme.primary
                        } else {
                            MaterialTheme.colorScheme.outlineVariant
                        },
                    ),
                ) {
                    Text(t.label, fontSize = 12.sp)
                }
            }
        }
        Spacer(Modifier.height(4.dp))
        Text(
            "«Система» — как в настройках телефона",
            fontSize = 11.sp,
            color = MaterialTheme.colorScheme.outline,
        )
    }
}
