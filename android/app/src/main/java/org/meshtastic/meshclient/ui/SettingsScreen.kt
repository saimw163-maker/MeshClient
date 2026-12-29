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
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import kotlinx.coroutines.launch
import androidx.compose.ui.Alignment
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import org.meshtastic.meshclient.R
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.ContextCompat
import org.meshtastic.meshclient.ChatExport
import org.meshtastic.meshclient.Diagnostics
import org.meshtastic.meshclient.MeshtasticService
import org.meshtastic.meshclient.ModuleConfigKind
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Регионы LoRa (порт DeviceSettingsView.regionOptions) */
internal val regionOptions: List<Pair<Int, Int>> = listOf(
    0 to R.string.device_settings_lora_region_not_set,
    1 to R.string.device_settings_lora_region_us,
    2 to R.string.device_settings_lora_region_eu433,
    3 to R.string.device_settings_lora_region_eu868,
    4 to R.string.device_settings_lora_region_cn,
    5 to R.string.device_settings_lora_region_jp,
    6 to R.string.device_settings_lora_region_anz,
    7 to R.string.device_settings_lora_region_kr,
    8 to R.string.device_settings_lora_region_tw,
    9 to R.string.device_settings_lora_region_ru,
    10 to R.string.device_settings_lora_region_in,
    11 to R.string.device_settings_lora_region_nz,
    12 to R.string.device_settings_lora_region_th,
    13 to R.string.device_settings_lora_region_24,
    14 to R.string.device_settings_lora_region_ua433,
    15 to R.string.device_settings_lora_region_ua868,
)

/** Modem-пресеты (порт DeviceSettingsView.presetOptions) */
internal val presetOptions: List<Pair<Int, String>> = listOf(
    0 to "LongFast", 1 to "LongSlow", 2 to "VeryLongSlow", 3 to "MediumSlow",
    4 to "MediumFast", 5 to "ShortSlow", 6 to "ShortFast", 7 to "LongModerate",
    8 to "ShortTurbo", 9 to "LongTurbo", 10 to "LiteFast", 11 to "LiteSlow",
    12 to "NarrowFast", 13 to "NarrowSlow",
)

/** Лимит admin-поля рации для строки быстрых сообщений: прошивка хранит
    char[201] — 200 БАЙТ + NUL; лимит считается в БАЙТАХ (ревью P1.2;
    порт DeviceSettingsView.cannedLimit macOS) */
internal const val CANNED_LIMIT = 200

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
        LanguageSection()
        DeviceInfoSection(session, version)
        OwnerSection(session, version)
        CannedMessagesSection(session, version)
        TelemetryModuleSection(session, version)
        NeighborInfoModuleSection(session, version)
        StoreForwardModuleSection(session, version)
        ExternalNotificationModuleSection(session, version)
        PositionBroadcastModuleSection(session, version)
        BluetoothSection(session, version)
        LoraSection(session, version)
        PositionSection(session, version)
        PhoneGpsSection(session, version)
        ChatPositionsSection(session, version)
        HistoryExportSection(session, version)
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
            Text(stringResource(R.string.settings_diagnostics), fontSize = 14.sp, fontWeight = FontWeight.Medium)
            Text(
                stringResource(R.string.settings_diagnostics_caption),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
            OutlinedButton(onClick = { showLog = true }) {
                Text(stringResource(R.string.settings_diagnostics_open), fontSize = 13.sp)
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
                    TextButton(onClick = onClose) { Text(stringResource(R.string.common_back), fontSize = 13.sp) }
                    Text(stringResource(R.string.settings_diagnostics_title), fontSize = 14.sp, fontWeight = FontWeight.Medium)
                    Spacer(Modifier.weight(1f))
                    TextButton(onClick = {
                        clipboard.setText(AnnotatedString(text))
                        note = context.getString(R.string.settings_diagnostics_copied, text.length / 1024)
                    }) { Text(stringResource(R.string.common_copy), fontSize = 13.sp) }
                    TextButton(onClick = {
                        val intent = Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_SUBJECT, context.getString(R.string.settings_diagnostics_email_subject))
                            putExtra(Intent.EXTRA_TEXT, text)
                        }
                        context.startActivity(
                            Intent.createChooser(
                                intent, context.getString(R.string.settings_diagnostics_share),
                            ),
                        )
                    }) { Text(stringResource(R.string.common_send), fontSize = 13.sp) }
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
            Text(stringResource(R.string.settings_help), fontSize = 14.sp, fontWeight = FontWeight.Medium)
            Text(
                stringResource(R.string.settings_help_caption),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
            )
            OutlinedButton(onClick = { showHelp = true }) {
                Text(stringResource(R.string.settings_help_open), fontSize = 13.sp)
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
    // Fallback-текст резолвится ДО remember (его лямбда — не @Composable)
    val helpFallback = "# " + stringResource(R.string.settings_help) + "\n\n" +
        stringResource(R.string.settings_help_load_error)
    val markdown = remember {
        runCatching {
            context.assets.open("help.md").bufferedReader().use { it.readText() }
        }.getOrDefault(helpFallback)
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
                    TextButton(onClick = onClose) { Text(stringResource(R.string.common_back), fontSize = 13.sp) }
                    Text(stringResource(R.string.settings_help), fontSize = 14.sp, fontWeight = FontWeight.Medium)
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
    SectionCard(stringResource(R.string.settings_connection)) {
        InfoRow(
            stringResource(R.string.settings_status),
            stringResource(
                if (session.connected) R.string.settings_connected
                else R.string.settings_not_connected,
            ),
        )
        // К какой рации подключено (порт connectedDeviceName из sidebar macOS):
        // у сети несколько раций, конфигурация каналов у каждой своя
        service.ble.connectedDeviceName?.let { InfoRow(stringResource(R.string.settings_radio), it) }
        if (session.myNodeNum != 0u) {
            InfoRow(stringResource(R.string.settings_my_node), "!%08x".format(session.myNodeNum.toLong()))
        }
        InfoRow(
            stringResource(R.string.settings_config),
            if (session.configReady) stringResource(R.string.settings_config_loaded) else "…",
        )
        if (session.statusText.isNotEmpty()) InfoRow(stringResource(R.string.settings_status), session.statusText)
        session.lastError?.let { InfoRow(stringResource(R.string.settings_error), it) }

        Spacer(Modifier.height(8.dp))
        Button(
            onClick = { ble.startScanning() },
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(stringResource(R.string.settings_scan))
        }
        if (session.connected) {
            // Отключиться (порт кнопки секции «Устройство» sidebar macOS);
            // ручное отключение останавливает авто-reconnect (MeshtasticBle)
            Spacer(Modifier.height(8.dp))
            OutlinedButton(
                onClick = { ble.disconnect() },
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(stringResource(R.string.settings_disconnect))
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
                stringResource(R.string.settings_no_devices),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline,
            )
            // Семантика BLE: подключённая (или авто-переподключаемая) рация
            // прекращает вещание и в результатах скана невидима — выглядит
            // как «сканирование не работает». Подсказка: сначала отключиться
            Text(
                if (session.connected) {
                    stringResource(R.string.settings_scan_hint_connected)
                } else {
                    stringResource(R.string.settings_scan_hint_disconnected)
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
    SectionCard(stringResource(R.string.settings_device_info)) {
        info.firmwareVersion?.let { InfoRow(stringResource(R.string.settings_firmware), it) }
        info.firmwareEdition?.let { InfoRow(stringResource(R.string.settings_firmware_edition), it) }
        info.deviceID?.let { InfoRow("Device ID", it) }
        info.rebootCount?.let { InfoRow(stringResource(R.string.settings_reboot_count), it.toString()) }
        info.nodedbCount?.let { InfoRow(stringResource(R.string.settings_nodedb_count), it.toString()) }
        info.pairingModeText?.let { InfoRow("Bluetooth", it) }
        info.connectedAt?.let {
            InfoRow(
                stringResource(R.string.settings_connected_since),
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
    SectionCard(stringResource(R.string.settings_owner_title)) {
        OutlinedTextField(
            value = longName,
            onValueChange = { longName = it.take(40) },
            label = { Text(stringResource(R.string.settings_owner_long)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = shortName,
            onValueChange = { shortName = it.take(4) },
            label = { Text(stringResource(R.string.settings_owner_short)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        Button(
            onClick = { session.setDeviceOwnerNames(longName.trim(), shortName.trim()) },
            enabled = longName.isNotBlank() && shortName.isNotBlank(),
            modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
        ) {
            Text(stringResource(R.string.settings_owner_save))
        }
    }
}

// ---- Секция: быстрые сообщения (CannedMessageModule) ----

/** Быстрые заготовки сообщений рации: список строк хранится на рации одной
    строкой через '|' (admin-поле, лимит ~200 символов). Сохранение —
    AdminMessage{set_canned_...} + ACK/NAK; загрузка — get-запрос.
    Порт секции «Быстрые сообщения» DeviceSettingsView macOS. */
@Composable
private fun CannedMessagesSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    // Черновик списка: правки пользователя копятся до «Сохранить на рации»;
    // синхронизация с сессией после загрузки (get) или подтверждения (ACK)
    var draft by remember { mutableStateOf(session.cannedMessages) }
    LaunchedEffect(session.cannedMessages) {
        draft = session.cannedMessages
    }
    // Запрос списка при открытии экрана И после готовности сессии.
    // LaunchedEffect(Unit) был одноразовым: если экран открылся раньше,
    // чем завершилось авто-подключение, guard в refreshCannedMessages
    // отменял запрос (!connected || myNodeNum == 0), и список не
    // загружался вовсе. myNodeNum приходит ПОСЛЕ connected (событие
    // my_info в потоке конфигурации), поэтому ключ эффекта включает
    // оба условия — он перезапускается на каждом их изменении
    // (секция перерисовывается тином сервиса).
    LaunchedEffect(session.connected, session.myNodeNum) {
        if (session.connected && session.myNodeNum != 0u &&
            session.cannedMessages.isEmpty() && !session.cannedMessagesBusy
        ) {
            session.refreshCannedMessages()
        }
    }
    // Суммарная длина в БАЙТАХ (объединённая строка с '|' — ровно то, что
    // уходит на рацию; ревью P1.2: символьный лимит не защищает от обрезки
    // UTF-8 посередине)
    val joinedLength = draft.joinToString("|").toByteArray().size
    // Черновик пуст после тримма (сохранять нечего; прошивка пустую строку
    // игнорирует — ревью P1.1)
    val cannedEmpty = draft.none { it.trim().isNotEmpty() }
    SectionCard(stringResource(R.string.canned_title)) {
        if (session.cannedMessagesBusy) {
            Text(stringResource(R.string.device_settings_refreshing), fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary)
            Spacer(Modifier.height(4.dp))
        }
        draft.forEachIndexed { idx, msg ->
            Row(
                Modifier.fillMaxWidth().padding(vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                OutlinedTextField(
                    value = msg,
                    onValueChange = { v ->
                        draft = draft.toMutableList().also { it[idx] = v }
                    },
                    label = { Text(stringResource(R.string.canned_item_label, idx + 1)) },
                    singleLine = true,
                    modifier = Modifier.weight(1f),
                )
                TextButton(
                    onClick = { draft = draft.toMutableList().also { it.removeAt(idx) } },
                ) {
                    Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error)
                }
            }
        }
        if (draft.isEmpty() && !session.cannedMessagesBusy) {
            Text(
                when {
                    !session.connected ->
                        stringResource(R.string.canned_empty_not_connected)
                    session.cannedMessages.isEmpty() ->
                        stringResource(R.string.canned_empty_none)
                    else ->
                        stringResource(R.string.canned_empty_cannot_save)
                },
                fontSize = 12.sp, color = MaterialTheme.colorScheme.outline,
            )
        }
        Spacer(Modifier.height(8.dp))
        // Кнопки столбиком во всю ширину: weight(1f) в Row сжимал кнопки,
        // и подписи переносились на две строки на узких экранах
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { draft = draft + "" },
                modifier = Modifier.fillMaxWidth(),
            ) { Text(stringResource(R.string.canned_add)) }
            OutlinedButton(
                onClick = { session.refreshCannedMessages() },
                enabled = !session.cannedMessagesBusy,
                modifier = Modifier.fillMaxWidth(),
            ) { Text(stringResource(R.string.canned_refresh)) }
            Button(
                onClick = {
                    session.setCannedMessages(
                        draft.map { it.trim() }.filter { it.isNotEmpty() }
                    )
                },
                // Пустой черновик сохранять бессмысленно (прошивка no-op на
                // пустую строку — P1.1), слишком длинный — сессия отклонит (P1.2)
                enabled = !session.cannedMessagesBusy && !cannedEmpty &&
                    joinedLength <= CANNED_LIMIT,
                modifier = Modifier.fillMaxWidth(),
            ) { Text(stringResource(R.string.common_save)) }
        }
        if (joinedLength > CANNED_LIMIT) {
            Text(
                stringResource(R.string.canned_too_long, joinedLength, CANNED_LIMIT),
                fontSize = 11.sp, color = MaterialTheme.colorScheme.error,
            )
        }
        Spacer(Modifier.height(4.dp))
        Text(
            stringResource(R.string.canned_caption),
            fontSize = 11.sp, color = MaterialTheme.colorScheme.outline,
        )
    }
}

// ---- Секции: конфигурации модулей (ModuleConfig / PositionConfig) ----

/** Общий скелет секции конфига модуля: индикатор загрузки, контент, кнопки
    «Обновить с рации» / «Сохранить на рации» (паритет с moduleSectionBody
    DeviceSettingsView macOS). loaded=false и не busy — плейсхолдер-подсказка */
@Composable
private fun ModuleSectionBody(
    emptyPlaceholder: String,
    busy: Boolean,
    loaded: Boolean,
    onRefresh: () -> Unit,
    onSave: () -> Unit,
    content: @Composable () -> Unit,
) {
    if (busy) {
        Text(stringResource(R.string.device_settings_refreshing), fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary)
        Spacer(Modifier.height(4.dp))
    } else if (loaded) {
        content()
    } else {
        Text(emptyPlaceholder, fontSize = 12.sp,
            color = MaterialTheme.colorScheme.outline)
    }
    Spacer(Modifier.height(8.dp))
    // Кнопки столбиком во всю ширину: в Row с weight(1f) на узких экранах
    // подписи «Обновить с рации»/«Сохранить на рации» переносились на 2 строки
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedButton(
            onClick = onRefresh,
            enabled = !busy,
            modifier = Modifier.fillMaxWidth(),
        ) { Text(stringResource(R.string.device_settings_refresh)) }
        Button(
            onClick = onSave,
            enabled = !busy && loaded,
            modifier = Modifier.fillMaxWidth(),
        ) { Text(stringResource(R.string.device_settings_save)) }
    }
}

/** Строка тумблера: подпись + Switch (паритет с переключателем
    ChatPositionsSection) */
@Composable
private fun ModuleSwitchRow(label: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
    ) {
        Text(label, fontSize = 14.sp, modifier = Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}

/** Числовое поле конфига модуля (только цифры; пусто → 0 при сохранении,
    как parseModuleUInt macOS) */
@Composable
private fun ModuleNumberField(label: String, value: String, onValueChange: (String) -> Unit) {
    OutlinedTextField(
        value = value,
        onValueChange = { onValueChange(it.filter { c -> c.isDigit() }.take(10)) },
        label = { Text(label) },
        singleLine = true,
        modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
    )
}

/** Числовое поле конфига модуля (ревью P1.8, паритет parseModuleUInt macOS):
    пустая строка → 0 (proto3 default); непустая — должна быть UInt32, иначе
    null (сохранение секции блокируется, ошибка — в ModuleSaveError).
    Раньше `toUIntOrNull() ?: 0u` молча подставляло 0 при переполнении
    (10 цифр > 4294967295) — тихая неверная конфигурация. */
private fun parseModuleUInt(text: String): UInt? {
    val trimmed = text.trim()
    if (trimmed.isEmpty()) return 0u
    return trimmed.toUIntOrNull()
}

/** Ошибка сохранения секции модуля (паритет moduleError macOS) */
@Composable
private fun ModuleSaveError(error: String?) {
    error?.let {
        Text(it, fontSize = 12.sp, color = MaterialTheme.colorScheme.error)
        Spacer(Modifier.height(4.dp))
    }
}

/** Подпись-пояснение секции */
@Composable
private fun ModuleCaption(text: String) {
    Spacer(Modifier.height(4.dp))
    Text(text, fontSize = 11.sp, color = MaterialTheme.colorScheme.outline)
}

/** Конфигурация модуля телеметрии (TelemetryConfig): интервалы рассылки
    метрик + тумблеры сбора. Чтение — get_module_config, установка —
    set_module_config (полная секция) + ACK/NAK; после сохранения рация
    перезагружается (~7 c). Порт секции «Телеметрия» DeviceSettingsView. */
@Composable
private fun TelemetryModuleSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    val context = LocalContext.current
    val cfg = session.telemetryConfig
    // Черновики: remember(cfg) — переинициализация при загрузке/ACK-обновлении
    var deviceInterval by remember(cfg) {
        mutableStateOf(cfg?.deviceUpdateInterval?.toString() ?: "")
    }
    var envInterval by remember(cfg) {
        mutableStateOf(cfg?.environmentUpdateInterval?.toString() ?: "")
    }
    var airInterval by remember(cfg) {
        mutableStateOf(cfg?.airQualityInterval?.toString() ?: "")
    }
    var powerInterval by remember(cfg) {
        mutableStateOf(cfg?.powerUpdateInterval?.toString() ?: "")
    }
    var healthInterval by remember(cfg) {
        mutableStateOf(cfg?.healthUpdateInterval?.toString() ?: "")
    }
    var envMeasurement by remember(cfg) {
        mutableStateOf(cfg?.environmentMeasurementEnabled ?: false)
    }
    var deviceTel by remember(cfg) {
        mutableStateOf(cfg?.deviceTelemetryEnabled ?: false)
    }
    var airQuality by remember(cfg) {
        mutableStateOf(cfg?.airQualityEnabled ?: false)
    }
    var saveError by remember { mutableStateOf<String?>(null) }
    SectionCard(stringResource(R.string.device_settings_telemetry_title)) {
        ModuleSectionBody(
            emptyPlaceholder = stringResource(R.string.device_settings_telemetry_empty),
            busy = session.moduleConfigBusy,
            loaded = cfg != null,
            onRefresh = { session.refreshModuleConfig(ModuleConfigKind.TELEMETRY) },
            onSave = {
                val current = cfg ?: return@ModuleSectionBody
                // Валидация (ревью P1.8, паритет parseModuleUInt macOS):
                // переполнение/невалидное значение — блок сохранения с ошибкой,
                // а не молчаливая подмена 0.
                val dev = parseModuleUInt(deviceInterval)
                val env = parseModuleUInt(envInterval)
                val air = parseModuleUInt(airInterval)
                val pow = parseModuleUInt(powerInterval)
                val health = parseModuleUInt(healthInterval)
                if (dev == null || env == null || air == null || pow == null || health == null) {
                    saveError = context.getString(R.string.device_settings_telemetry_error)
                    return@ModuleSectionBody
                }
                saveError = null
                session.setTelemetryConfig(
                    current.copy(
                        deviceUpdateInterval = dev,
                        environmentUpdateInterval = env,
                        airQualityInterval = air,
                        powerUpdateInterval = pow,
                        healthUpdateInterval = health,
                        environmentMeasurementEnabled = envMeasurement,
                        deviceTelemetryEnabled = deviceTel,
                        airQualityEnabled = airQuality,
                    )
                )
            },
        ) {
            ModuleSaveError(saveError)
            ModuleSwitchRow(stringResource(R.string.device_settings_telemetry_env_measure), envMeasurement) { envMeasurement = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_telemetry_device_broadcast), deviceTel) { deviceTel = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_telemetry_air_measure), airQuality) { airQuality = it }
            ModuleNumberField(stringResource(R.string.device_settings_telemetry_device_interval), deviceInterval) { deviceInterval = it }
            ModuleNumberField(stringResource(R.string.device_settings_telemetry_env_interval), envInterval) { envInterval = it }
            ModuleNumberField(stringResource(R.string.device_settings_telemetry_air_interval), airInterval) { airInterval = it }
            ModuleNumberField(stringResource(R.string.device_settings_telemetry_power_interval), powerInterval) { powerInterval = it }
            ModuleNumberField(stringResource(R.string.device_settings_telemetry_health_interval), healthInterval) { healthInterval = it }
            ModuleCaption(
                stringResource(R.string.device_settings_telemetry_caption),
            )
        }
    }
}

/** Конфигурация модуля «соседи» (NeighborInfoConfig). Прошивка клампит
    интервал < 14400 c (4 ч) → 21600 c (6 ч) — предупреждение в UI.
    Порт секции «Соседи (Neighbor Info)» DeviceSettingsView. */
@Composable
private fun NeighborInfoModuleSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value
    val context = LocalContext.current
    val cfg = session.neighborInfoConfig
    var enabled by remember(cfg) { mutableStateOf(cfg?.enabled ?: false) }
    var transmitOverLora by remember(cfg) { mutableStateOf(cfg?.transmitOverLora ?: false) }
    var interval by remember(cfg) {
        mutableStateOf(cfg?.updateInterval?.toString() ?: "")
    }
    val intervalValue = interval.toUIntOrNull()
    var saveError by remember { mutableStateOf<String?>(null) }
    SectionCard(stringResource(R.string.device_settings_neighbor_title)) {
        ModuleSectionBody(
            emptyPlaceholder = stringResource(R.string.device_settings_neighbor_empty),
            busy = session.moduleConfigBusy,
            loaded = cfg != null,
            onRefresh = { session.refreshModuleConfig(ModuleConfigKind.NEIGHBOR_INFO) },
            onSave = {
                val current = cfg ?: return@ModuleSectionBody
                // Валидация (ревью P1.8): переполнение/невалидное значение —
                // блок сохранения с ошибкой (паритет macOS), а не молчаливый 0.
                val iv = parseModuleUInt(interval)
                if (iv == null) {
                    saveError = context.getString(R.string.device_settings_neighbor_error)
                    return@ModuleSectionBody
                }
                saveError = null
                session.setNeighborInfoConfig(
                    current.copy(
                        enabled = enabled,
                        transmitOverLora = transmitOverLora,
                        updateInterval = iv,
                    )
                )
            },
        ) {
            ModuleSaveError(saveError)
            ModuleSwitchRow(stringResource(R.string.device_settings_neighbor_enabled), enabled) { enabled = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_neighbor_lora), transmitOverLora) { transmitOverLora = it }
            ModuleNumberField(stringResource(R.string.device_settings_neighbor_interval), interval) { interval = it }
            if (intervalValue != null && intervalValue > 0u && intervalValue < 14400u) {
                Text(
                    stringResource(R.string.device_settings_neighbor_interval_warning),
                    fontSize = 11.sp, color = MaterialTheme.colorScheme.error,
                )
            }
            ModuleCaption(
                stringResource(R.string.device_settings_neighbor_caption),
            )
        }
    }
}

/** Конфигурация store-and-forward (StoreForwardConfig).
    Порт секции «Хранение и пересылка» DeviceSettingsView. */
@Composable
private fun StoreForwardModuleSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value
    val context = LocalContext.current
    val cfg = session.storeForwardConfig
    var enabled by remember(cfg) { mutableStateOf(cfg?.enabled ?: false) }
    var heartbeat by remember(cfg) { mutableStateOf(cfg?.heartbeat ?: false) }
    var isServer by remember(cfg) { mutableStateOf(cfg?.isServer ?: false) }
    var records by remember(cfg) { mutableStateOf(cfg?.records?.toString() ?: "") }
    var historyMax by remember(cfg) { mutableStateOf(cfg?.historyReturnMax?.toString() ?: "") }
    var historyWindow by remember(cfg) {
        mutableStateOf(cfg?.historyReturnWindow?.toString() ?: "")
    }
    var saveError by remember { mutableStateOf<String?>(null) }
    SectionCard(stringResource(R.string.device_settings_store_forward_title)) {
        ModuleSectionBody(
            emptyPlaceholder = stringResource(R.string.device_settings_store_forward_empty),
            busy = session.moduleConfigBusy,
            loaded = cfg != null,
            onRefresh = { session.refreshModuleConfig(ModuleConfigKind.STORE_FORWARD) },
            onSave = {
                val current = cfg ?: return@ModuleSectionBody
                // Валидация (ревью P1.8): переполнение/невалидное значение —
                // блок сохранения с ошибкой (паритет macOS), а не молчаливый 0.
                val rec = parseModuleUInt(records)
                val hMax = parseModuleUInt(historyMax)
                val hWin = parseModuleUInt(historyWindow)
                if (rec == null || hMax == null || hWin == null) {
                    saveError = context.getString(R.string.device_settings_store_forward_error)
                    return@ModuleSectionBody
                }
                saveError = null
                session.setStoreForwardConfig(
                    current.copy(
                        enabled = enabled,
                        heartbeat = heartbeat,
                        isServer = isServer,
                        records = rec,
                        historyReturnMax = hMax,
                        historyReturnWindow = hWin,
                    )
                )
            },
        ) {
            ModuleSaveError(saveError)
            ModuleSwitchRow(stringResource(R.string.device_settings_store_forward_enabled), enabled) { enabled = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_store_forward_heartbeat), heartbeat) { heartbeat = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_store_forward_server), isServer) { isServer = it }
            ModuleNumberField(stringResource(R.string.device_settings_store_forward_records), records) { records = it }
            ModuleNumberField(stringResource(R.string.device_settings_store_forward_history_max), historyMax) { historyMax = it }
            ModuleNumberField(stringResource(R.string.device_settings_store_forward_history_window), historyWindow) { historyWindow = it }
            ModuleCaption(
                stringResource(R.string.device_settings_store_forward_caption),
            )
        }
    }
}

/** Конфигурация внешнего уведомления (ExternalNotificationConfig):
    buzzer/вибро/звонок через GPIO или PWM.
    Порт секции «Внешнее уведомление» DeviceSettingsView. */
@Composable
private fun ExternalNotificationModuleSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value
    val context = LocalContext.current
    val cfg = session.externalNotificationConfig
    var enabled by remember(cfg) { mutableStateOf(cfg?.enabled ?: false) }
    var usePwm by remember(cfg) { mutableStateOf(cfg?.usePwm ?: false) }
    var alertMessage by remember(cfg) { mutableStateOf(cfg?.alertMessage ?: false) }
    var alertBell by remember(cfg) { mutableStateOf(cfg?.alertBell ?: false) }
    var outputMs by remember(cfg) { mutableStateOf(cfg?.outputMs?.toString() ?: "") }
    var nagTimeout by remember(cfg) { mutableStateOf(cfg?.nagTimeout?.toString() ?: "") }
    var saveError by remember { mutableStateOf<String?>(null) }
    SectionCard(stringResource(R.string.device_settings_ext_notification_title)) {
        ModuleSectionBody(
            emptyPlaceholder = stringResource(R.string.device_settings_ext_notification_empty),
            busy = session.moduleConfigBusy,
            loaded = cfg != null,
            onRefresh = { session.refreshModuleConfig(ModuleConfigKind.EXTERNAL_NOTIFICATION) },
            onSave = {
                val current = cfg ?: return@ModuleSectionBody
                // Валидация (ревью P1.8): переполнение/невалидное значение —
                // блок сохранения с ошибкой (паритет macOS), а не молчаливый 0.
                val outMs = parseModuleUInt(outputMs)
                val nag = parseModuleUInt(nagTimeout)
                if (outMs == null || nag == null) {
                    saveError = context.getString(R.string.device_settings_ext_notification_error)
                    return@ModuleSectionBody
                }
                saveError = null
                session.setExternalNotificationConfig(
                    current.copy(
                        enabled = enabled,
                        usePwm = usePwm,
                        alertMessage = alertMessage,
                        alertBell = alertBell,
                        outputMs = outMs,
                        nagTimeout = nag,
                    )
                )
            },
        ) {
            ModuleSaveError(saveError)
            ModuleSwitchRow(stringResource(R.string.device_settings_ext_notification_enabled), enabled) { enabled = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_ext_notification_pwm), usePwm) { usePwm = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_ext_notification_message), alertMessage) { alertMessage = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_ext_notification_bell), alertBell) { alertBell = it }
            ModuleNumberField(stringResource(R.string.device_settings_ext_notification_output_ms), outputMs) { outputMs = it }
            ModuleNumberField(stringResource(R.string.device_settings_ext_notification_nag), nagTimeout) { nagTimeout = it }
            ModuleCaption(
                stringResource(R.string.device_settings_ext_notification_caption),
            )
        }
    }
}

/** Позиционные биены (PositionConfig, config.proto — НЕ ModuleConfig):
    интервал авто-рассылок позиции + умное вещание. Установка —
    set_config{position} (полная секция) + ACK/NAK; рация перезагружается.
    Порт секции «Позиционные биены» DeviceSettingsView. */
@Composable
private fun PositionBroadcastModuleSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value
    val context = LocalContext.current
    val cfg = session.positionConfig
    var smartEnabled by remember(cfg) {
        mutableStateOf(cfg?.positionBroadcastSmartEnabled ?: false)
    }
    var broadcastSecs by remember(cfg) {
        mutableStateOf(cfg?.positionBroadcastSecs?.toString() ?: "")
    }
    var smartMinInterval by remember(cfg) {
        mutableStateOf(cfg?.broadcastSmartMinimumIntervalSecs?.toString() ?: "")
    }
    var saveError by remember { mutableStateOf<String?>(null) }
    SectionCard(stringResource(R.string.device_settings_position_beacons_title)) {
        ModuleSectionBody(
            emptyPlaceholder = stringResource(R.string.device_settings_position_beacons_empty),
            busy = session.moduleConfigBusy,
            loaded = cfg != null,
            onRefresh = { session.refreshModuleConfig(ModuleConfigKind.POSITION) },
            onSave = {
                val current = cfg ?: return@ModuleSectionBody
                // Валидация (ревью P1.8): переполнение/невалидное значение —
                // блок сохранения с ошибкой (паритет macOS), а не молчаливый 0.
                val bSecs = parseModuleUInt(broadcastSecs)
                val sMin = parseModuleUInt(smartMinInterval)
                if (bSecs == null || sMin == null) {
                    saveError = context.getString(R.string.device_settings_position_beacons_error)
                    return@ModuleSectionBody
                }
                saveError = null
                session.setPositionConfig(
                    current.copy(
                        positionBroadcastSecs = bSecs,
                        positionBroadcastSmartEnabled = smartEnabled,
                        broadcastSmartMinimumIntervalSecs = sMin,
                    )
                )
            },
        ) {
            ModuleSaveError(saveError)
            ModuleNumberField(stringResource(R.string.device_settings_position_beacons_interval), broadcastSecs) { broadcastSecs = it }
            ModuleSwitchRow(stringResource(R.string.device_settings_position_beacons_smart), smartEnabled) { smartEnabled = it }
            ModuleNumberField(stringResource(R.string.device_settings_position_beacons_smart_min), smartMinInterval) { smartMinInterval = it }
            ModuleCaption(
                stringResource(R.string.device_settings_position_beacons_caption),
            )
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
    SectionCard(stringResource(R.string.device_settings_bluetooth_title)) {
        if (current != null) {
            InfoRow(
                stringResource(R.string.device_settings_bluetooth_mode),
                when (current.modeRaw) {
                    0 -> "Random PIN"
                    1 -> "Fixed PIN"
                    2 -> stringResource(R.string.device_settings_bluetooth_mode_nopin)
                    else -> stringResource(R.string.device_settings_code_fallback, current.modeRaw)
                },
            )
            if (current.fixedPin > 0u) InfoRow("PIN", current.fixedPin.toString())
        } else {
            Text(stringResource(R.string.device_settings_not_loaded), fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline)
        }
        Spacer(Modifier.height(8.dp))
        // Кнопки столбиком во всю ширину: weight(1f) в Row сжимал кнопки,
        // и подписи переносились на две строки на узких экранах
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { session.setBluetoothPairing(0, 0u) },
                modifier = Modifier.fillMaxWidth(),
            ) { Text("Random PIN") }
            OutlinedButton(
                onClick = {
                    val pin = fixedPin.toUIntOrNull()
                    if (pin != null) session.setBluetoothPairing(1, pin)
                },
                modifier = Modifier.fillMaxWidth(),
                enabled = fixedPin.toUIntOrNull() != null,
            ) { Text("Fixed PIN") }
            OutlinedButton(
                onClick = { session.setBluetoothPairing(2, 0u) },
                modifier = Modifier.fillMaxWidth(),
            ) { Text("No PIN") }
        }
        OutlinedTextField(
            value = fixedPin,
            onValueChange = { fixedPin = it.filter { c -> c.isDigit() }.take(9) },
            label = { Text(stringResource(R.string.device_settings_bluetooth_fixed_pin_label)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
        )
        if (current?.modeRaw == 2) {
            Text(
                stringResource(R.string.device_settings_bluetooth_nopin_warning),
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

    SectionCard(stringResource(R.string.device_settings_lora_title)) {
        if (lora != null) {
            InfoRow(
                stringResource(R.string.device_settings_lora_region),
                regionOptions.firstOrNull { it.first == lora.regionRaw }
                    ?.let { stringResource(it.second) }
                    ?: stringResource(R.string.device_settings_code_fallback, lora.regionRaw),
            )
            InfoRow(
                "Preset",
                presetOptions.firstOrNull { it.first == lora.modemPresetRaw }?.second
                    ?: stringResource(R.string.device_settings_code_fallback, lora.modemPresetRaw),
            )
            InfoRow("Hop limit", lora.hopLimit.toString())
            if (lora.txPower != 0) InfoRow("Tx power", "${lora.txPower} dBm")
        } else {
            Text(stringResource(R.string.device_settings_not_loaded), fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline)
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { showRegionPicker = true },
                modifier = Modifier.weight(1f),
            ) { Text(stringResource(R.string.device_settings_lora_region_button)) }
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
            Text(stringResource(R.string.device_settings_lora_apply))
        }
    }

    if (showRegionPicker) {
        OptionPickerDialog(
            title = stringResource(R.string.device_settings_lora_region),
            options = regionOptions.map { (raw, res) -> raw to stringResource(res) },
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
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_close)) }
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

    SectionCard(stringResource(R.string.settings_fixed_position_title)) {
        if (manual != null) {
            Surface(color = MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)) {
                Text(
                    stringResource(R.string.settings_fixed_position_locked),
                    fontSize = 12.sp,
                    modifier = Modifier.padding(8.dp),
                )
            }
        } else if (!session.connected) {
            // Раньше «Задать» без подключения молча проигрывало (ошибка
            // жила в другой секции) — явно предупреждаем здесь
            Text(
                stringResource(R.string.settings_fixed_position_disconnected),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline,
            )
        }
        myNode?.let { node ->
            if (node.hasValidPosition) {
                InfoRow(
                    stringResource(R.string.settings_current_position),
                    String.format(java.util.Locale.US, "%.5f, %.5f", node.latitude!!, node.longitude!!) +
                        (node.altitude?.let { " · " + stringResource(R.string.common_meters, it) } ?: ""),
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(
                value = lat,
                onValueChange = { lat = it },
                label = { Text(stringResource(R.string.settings_latitude)) },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
            OutlinedTextField(
                value = lon,
                onValueChange = { lon = it },
                label = { Text(stringResource(R.string.settings_longitude)) },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
        }
        OutlinedTextField(
            value = alt,
            onValueChange = { alt = it },
            label = { Text(stringResource(R.string.settings_altitude)) },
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
                Text(stringResource(R.string.settings_set))
            }
            OutlinedButton(
                onClick = { session.removeFixedPosition() },
                modifier = Modifier.weight(1f),
            ) {
                Text(stringResource(R.string.settings_reset))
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

    SectionCard(stringResource(R.string.settings_chat_positions_title)) {
        Text(
            stringResource(R.string.settings_chat_positions_caption),
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(
                stringResource(R.string.settings_chat_positions_toggle),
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

// ---- Секция: экспорт истории ----

/** «Экспорт всей истории…» (фича 0.10.0; паритет с macOS SettingsView):
    все личные чаты + все каналы одним файлом (JSON/CSV/HTML) */
@Composable
private fun HistoryExportSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)
    var showFormatDialog by remember { mutableStateOf(false) }
    var pendingSnapshot by remember { mutableStateOf<ChatExport.Snapshot?>(null) }
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    // SAF-ланчеры экспорта: по одному на формат (CreateDocument фиксирует
    // MIME при создании ланчера). Запись — через scope.launch: writeExportBytes
    // suspend и пишет на IO (ревью P1.7: main-thread ANR на большой истории)
    val exportJsonLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("application/json")) { uri ->
        pendingSnapshot?.let { snapshot ->
            scope.launch {
                writeExportBytes(context, uri, snapshot, ChatExport.Format.JSON,
                    context.getString(R.string.export_all_chats))
            }
        }
    }
    val exportCsvLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("text/csv")) { uri ->
        pendingSnapshot?.let { snapshot ->
            scope.launch {
                writeExportBytes(context, uri, snapshot, ChatExport.Format.CSV,
                    context.getString(R.string.export_all_chats))
            }
        }
    }
    val exportHtmlLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("text/html")) { uri ->
        pendingSnapshot?.let { snapshot ->
            scope.launch {
                writeExportBytes(context, uri, snapshot, ChatExport.Format.HTML,
                    context.getString(R.string.export_all_chats))
            }
        }
    }

    // Есть ли история хотя бы где-то (иначе кнопка недоступна — паритет
    // с macOS: пустую историю не экспортируем)
    val hasHistory = session.directConversationsSnapshot().values.any { it.isNotEmpty() } ||
        session.channelsWithHistory().any { session.channelConversation(it).isNotEmpty() }

    SectionCard(stringResource(R.string.export_history_title)) {
        Text(
            stringResource(R.string.export_history_caption),
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        Button(onClick = { showFormatDialog = true }, enabled = hasHistory) {
            Text(stringResource(R.string.export_all_history))
        }
    }

    // Выбор формата экспорта (порт ChatExportUI ExportMenu macOS): снапшот
    // строится в момент выбора формата (актуальная история)
    if (showFormatDialog) {
        AlertDialog(
            onDismissRequest = { showFormatDialog = false },
            title = { Text(stringResource(R.string.export_all_history_dialog_title)) },
            text = {
                Column {
                    Text(stringResource(R.string.export_all_chats_prompt), fontSize = 13.sp)
                    Spacer(Modifier.height(8.dp))
                    TextButton(onClick = {
                        showFormatDialog = false
                        pendingSnapshot = allHistoryExportSnapshot(session)
                        exportJsonLauncher.launch(
                            ChatExport.suggestedFilename(
                                context.getString(R.string.export_all_chats), ChatExport.Format.JSON))
                    }) { Text("JSON") }
                    TextButton(onClick = {
                        showFormatDialog = false
                        pendingSnapshot = allHistoryExportSnapshot(session)
                        exportCsvLauncher.launch(
                            ChatExport.suggestedFilename(
                                context.getString(R.string.export_all_chats), ChatExport.Format.CSV))
                    }) { Text("CSV") }
                    TextButton(onClick = {
                        showFormatDialog = false
                        pendingSnapshot = allHistoryExportSnapshot(session)
                        exportHtmlLauncher.launch(
                            ChatExport.suggestedFilename(
                                context.getString(R.string.export_all_chats), ChatExport.Format.HTML))
                    }) { Text("HTML") }
                }
            },
            confirmButton = {
                TextButton(onClick = { showFormatDialog = false }) { Text(stringResource(R.string.common_cancel)) }
            },
        )
    }
}

/** Снапшот всей истории для экспорта: все непустые личные чаты + все
    непустые каналы одним файлом (паритет с macOS allHistorySnapshot).
    Набор чатов — непустые чаты сессии; значения — полная выборка из БД
    (0.16.0 §1: оконная загрузка сессии на экспорт не влияет) */
private fun allHistoryExportSnapshot(
    session: org.meshtastic.meshclient.MeshSession,
): ChatExport.Snapshot {
    val direct = session.directConversationsSnapshot().filterValues { it.isNotEmpty() }
        .mapValues { (num, _) -> session.allMessages(num) }
    val channels = session.channelsWithHistory()
        .mapNotNull { idx ->
            val msgs = session.allMessages(idx)
            msgs.takeIf { it.isNotEmpty() }?.let { idx to msgs }
        }
        .toMap()
    val senders = buildSet {
        add(session.myNodeNum)
        direct.values.flatten().forEach { add(it.fromNode) }
        channels.values.flatten().forEach { add(it.fromNode) }
    }
    return ChatExport.Snapshot(
        direct = direct,
        channels = channels,
        nodeNames = exportNodeNames(session, senders),
        channelNames = session.channelsSnapshot()
            .associate { it.index to it.name.ifEmpty { "Канал ${it.index}" } },
        myNodeNum = session.myNodeNum,
    )
}

@Composable
private fun AlertsSection(
    session: org.meshtastic.meshclient.MeshSession,
    version: Int,
) {
    MeshtasticService.uiTick.value // подписка секции на тик (см. NodesScreen)

    SectionCard(stringResource(R.string.alerts_title)) {
        Text(
            stringResource(R.string.alerts_caption),
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        // Включить алерты
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(stringResource(R.string.alerts_enable), fontSize = 14.sp, modifier = Modifier.weight(1f))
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
            Text(stringResource(R.string.alerts_new_node), fontSize = 14.sp, modifier = Modifier.weight(1f))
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
            Text(stringResource(R.string.alerts_node_missing), fontSize = 14.sp, modifier = Modifier.weight(1f))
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
            Text(stringResource(R.string.alerts_favorites_only), fontSize = 14.sp, modifier = Modifier.weight(1f))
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
            Text(stringResource(R.string.alerts_battery_threshold), fontSize = 14.sp, modifier = Modifier.weight(1f))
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
            Text(stringResource(R.string.alerts_not_heard), fontSize = 14.sp, modifier = Modifier.weight(1f))
            TextButton(onClick = { session.setNotHeardAlertHours(session.notHeardAlertHours - 1) }) {
                Text("−", fontSize = 16.sp)
            }
            Text(stringResource(R.string.alerts_hours, session.notHeardAlertHours), fontSize = 13.sp)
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
            session.setPhoneGpsError(
                context.getString(R.string.settings_phone_gps_permission_error),
            )
        }
    }

    SectionCard(stringResource(R.string.settings_phone_gps_title)) {
        Text(
            stringResource(R.string.settings_phone_gps_caption),
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
        )
        Spacer(Modifier.height(8.dp))
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(
                stringResource(R.string.settings_phone_gps_toggle),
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
                stringResource(R.string.settings_phone_gps_off),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.outline,
            )
            fix != null -> Text(
                stringResource(
                    R.string.settings_phone_gps_fix,
                    String.format(Locale.US, "%.5f, %.5f", fix.latitude, fix.longitude),
                    fix.accuracy,
                ),
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.primary,
            )
            else -> Text(
                stringResource(R.string.settings_phone_gps_waiting),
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
    SectionCard(stringResource(R.string.settings_appearance)) {
        Text(stringResource(R.string.settings_theme), fontSize = 13.sp, color = MaterialTheme.colorScheme.secondary)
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
                    Text(stringResource(t.labelRes), fontSize = 12.sp)
                }
            }
        }
        Spacer(Modifier.height(4.dp))
        Text(
            stringResource(R.string.settings_theme_system_caption),
            fontSize = 11.sp,
            color = MaterialTheme.colorScheme.outline,
        )
    }
}

// ---- Секция: язык ----

/**
 * Выбор языка UI (0.16.0 §3; зеркало macOS L10n.Preference): Системный /
 * Русский / English. Выбор сохраняется (LanguageStore → SharedPreferences)
 * и применяется через пересоздание Activity (обёртка локали —
 * attachBaseContext). Названия языков пишутся на своём языке (стандартная
 * практика — пользователь находит свой язык независимо от текущего языка
 * UI). Ключи — strings.xml (дефолт ru + values-en en).
 */
@Composable
private fun LanguageSection() {
    val context = LocalContext.current
    val current = LanguageStore.get(context)
    SectionCard(stringResource(R.string.settings_language_title)) {
        Text(stringResource(R.string.settings_language_title), fontSize = 13.sp,
             color = MaterialTheme.colorScheme.secondary)
        Spacer(Modifier.height(4.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            val options = listOf(
                "" to stringResource(R.string.settings_language_system),
                "ru" to "Русский",
                "en" to "English",
            )
            options.forEach { (value, label) ->
                val selected = current == value
                OutlinedButton(
                    onClick = {
                        LanguageStore.set(context, value)
                        LanguageStore.recreate(context)
                    },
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
                    Text(label, fontSize = 12.sp)
                }
            }
        }
        Spacer(Modifier.height(4.dp))
        Text(
            stringResource(R.string.settings_language_caption),
            fontSize = 11.sp,
            color = MaterialTheme.colorScheme.outline,
        )
    }
}
