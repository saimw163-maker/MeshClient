package org.meshtastic.meshclient.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.background
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Send
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.foundation.layout.Box
import androidx.compose.ui.draw.clip
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.tween
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.BuildConfig
import org.meshtastic.meshclient.ChatExport
import org.meshtastic.meshclient.ChatMessage
import org.meshtastic.meshclient.Diagnostics
import org.meshtastic.meshclient.GeoMath
import org.meshtastic.meshclient.MeshtasticService
import org.meshtastic.meshclient.MessageStatus
import org.meshtastic.meshclient.MeshNode
import org.meshtastic.meshclient.MeshSession
import org.meshtastic.meshclient.ReactionChip
import org.meshtastic.meshclient.R
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.cos
import kotlin.math.sin

/** Быстрые реакции (как в macOS-версии) */
private val quickReactionEmojis = listOf("👍", "👎", "❤️", "😂", "🎉", "🔥", "✅", "❌", "❓", "🙏")

/// Дата и время сообщения (dd.MM.yyyy HH:mm): сообщение могло прийти в
/// прошедший день (store-and-forward / отложенная доставка) — одного
/// времени недостаточно; формат совпадает с MessageBubble macOS ChatView
private val timeFormat = SimpleDateFormat("dd.MM.yyyy HH:mm", Locale.getDefault())

// ---- Экраны-обёртки ----

/** Личный чат с нодой */
@Composable
fun PersonalChatScreen(
    nodeNum: UInt,
    version: Int,
    onShowOnMap: (UInt) -> Unit,
    onShowPointOnMap: (Double, Double) -> Unit,
    onBack: () -> Unit,
) {
    MeshtasticService.uiTick.value // подписка на тик в своём scope (см. NodesScreen)
    val service = MeshtasticService.instance ?: run {
        ServiceNotReadyPlaceholder()
        return
    }
    val session = service.session
    // Открытый чат: входящие в него не считаются непрочитанными;
    // при открытии счётчик сбрасывается (порт macOS selection-sink)
    LaunchedEffect(nodeNum) {
        session.setActiveConversation("node:$nodeNum")
        session.markConversationRead("node:$nodeNum")
    }
    DisposableEffect(nodeNum) {
        onDispose {
            // Снимаем только если это всё ещё наш разговор (могли уже
            // переключиться на другой чат)
            if (session.activeConvKey == "node:$nodeNum") {
                session.setActiveConversation(null)
            }
        }
    }
    val node = session.node(nodeNum)
    ChatScreenScaffold(
        title = node?.displayName ?: String.format("!%08x", nodeNum.toLong()),
        messages = session.conversation(nodeNum),
        groupMode = false,
        senderNameFor = { null },
        hopsAwayFor = { session.node(it)?.hopsAway },
        chipsFor = { targetID -> session.reactionChips("node:$nodeNum", targetID) },
        onSend = { text, replyToID -> session.sendText(nodeNum, text, replyToID) },
        onSendPosition = { session.sendPosition(nodeNum) },
        onOpenPointOnMap = { lat, lon -> onShowPointOnMap(lat, lon) },
        onQuickReact = { targetID, emoji -> session.sendReaction(nodeNum, emoji, targetID) },
        onToggleMine = { targetID, emoji ->
            session.removeMyReaction("node:$nodeNum", targetID, emoji)
        },
        onDeleteMessage = { session.deleteMessage(it, nodeNum) },
        onClearHistory = { session.clearConversation(nodeNum) },
        hasMoreHistoryFor = { session.hasMoreHistory(nodeNum) },
        onLoadOlderMessages = { session.loadOlderMessages(nodeNum) },
        // Экспорт — полная выборка из БД (оконная загрузка сессии, 0.16.0 §1,
        // на экспорт не влияет; паритет с ChatExportUI.snapshot macOS)
        buildExportSnapshot = { nodeExportSnapshot(session, nodeNum, session.allMessages(nodeNum)) },
        // Панель информации о ноде (порт macOS ChatView NodeInfoPanel)
        nodeInfo = node,
        nodeInfoManualLocked = node != null && node.num == session.myNodeNum &&
            session.manualPosition != null,
        onShowOnMap = { onShowOnMap(nodeNum) },
        onBack = onBack,
        session = session,
        forwardDestinations = buildForwardDestinations(session),
        onForwardSend = { dest, text ->
            when (dest) {
                is ForwardDest.Node -> session.sendText(dest.num, text)
                is ForwardDest.Channel -> session.sendText(dest.index, text)
            }
        },
    )
}

/** Групповой чат канала */
@Composable
fun GroupChatScreen(
    channelIndex: Int,
    version: Int,
    onShowPointOnMap: (Double, Double) -> Unit,
    onBack: () -> Unit,
) {
    MeshtasticService.uiTick.value // подписка на тик в своём scope (см. NodesScreen)
    val service = MeshtasticService.instance ?: run {
        ServiceNotReadyPlaceholder()
        return
    }
    val session = service.session
    // Открытый чат канала: входящие не считаются непрочитанными
    LaunchedEffect(channelIndex) {
        session.setActiveConversation("chan:$channelIndex")
        session.markConversationRead("chan:$channelIndex")
    }
    DisposableEffect(channelIndex) {
        onDispose {
            if (session.activeConvKey == "chan:$channelIndex") {
                session.setActiveConversation(null)
            }
        }
    }
    val channel = session.channelsSnapshot().firstOrNull { it.index == channelIndex }
    ChatScreenScaffold(
        title = channel?.name ?: stringResource(R.string.channel_fallback_name, channelIndex),
        messages = session.channelConversation(channelIndex),
        groupMode = true,
        senderNameFor = { session.node(it)?.displayName ?: "!%08x".format(it.toLong()) },
        hopsAwayFor = { session.node(it)?.hopsAway },
        chipsFor = { targetID -> session.reactionChips("chan:$channelIndex", targetID) },
        onSend = { text, replyToID -> session.sendText(channelIndex, text, replyToID) },
        onSendPosition = { session.sendPosition(channelIndex) },
        onOpenPointOnMap = { lat, lon -> onShowPointOnMap(lat, lon) },
        onQuickReact = { targetID, emoji -> session.sendReaction(channelIndex, emoji, targetID) },
        onToggleMine = { targetID, emoji ->
            session.removeMyReaction("chan:$channelIndex", targetID, emoji)
        },
        onDeleteMessage = { session.deleteMessage(it, channelIndex) },
        onClearHistory = { session.clearConversation(channelIndex) },
        hasMoreHistoryFor = { session.hasMoreHistory(channelIndex) },
        onLoadOlderMessages = { session.loadOlderMessages(channelIndex) },
        // Экспорт — полная выборка из БД (0.16.0 §1; паритет с ChatExportUI.snapshot macOS)
        buildExportSnapshot = { channelExportSnapshot(session, channelIndex, session.allMessages(channelIndex)) },
        isChannelMuted = session.isChannelMuted(channelIndex),
        onToggleChannelMute = { session.toggleChannelMuted(channelIndex) },
        onBack = onBack,
        session = session,
        forwardDestinations = buildForwardDestinations(session),
        onForwardSend = { dest, text ->
            when (dest) {
                is ForwardDest.Node -> session.sendText(dest.num, text)
                is ForwardDest.Channel -> session.sendText(dest.index, text)
            }
        },
    )
}

@Composable
private fun ServiceNotReadyPlaceholder() {
    Column(
        Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(stringResource(R.string.common_ble_starting), color = MaterialTheme.colorScheme.secondary)
    }
}

// ---- Общий экран чата ----

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChatScreenScaffold(
    title: String,
    messages: List<ChatMessage>,
    groupMode: Boolean,
    senderNameFor: (UInt) -> String?,
    hopsAwayFor: (UInt) -> UInt?,
    chipsFor: (UInt) -> List<ReactionChip>,
    onSend: (String, UInt?) -> Unit,
    onSendPosition: () -> Unit,
    onOpenPointOnMap: (Double, Double) -> Unit,
    onQuickReact: (UInt, String) -> Unit,
    onToggleMine: (UInt, String) -> Unit,
    /** Удалить сообщение из локальной истории (после подтверждения) */
    onDeleteMessage: (ChatMessage) -> Unit,
    /** Очистить историю чата/канала (локально, после подтверждения) */
    onClearHistory: () -> Unit,
    /** Пагинация истории (0.16.0 §1): есть ли более старые сообщения вне
        загруженного окна (кнопка «Загрузить более старые» в начале списка) */
    hasMoreHistoryFor: () -> Boolean,
    /** Загрузить следующую страницу более старых сообщений (преппенд в
        историю чата) */
    onLoadOlderMessages: () -> Unit,
    /** «Экспорт истории…»: построение снапшота чата (вызывающий знает цель —
        номер узла или индекс канала); null — кнопка экспорта не показывается */
    buildExportSnapshot: ((List<ChatMessage>) -> ChatExport.Snapshot)? = null,
    nodeInfo: MeshNode? = null,
    nodeInfoManualLocked: Boolean = false,
    onShowOnMap: (() -> Unit)? = null,
    /** Заглушено ли уведомление канала (порт GroupChatView macOS):
        только групповой чат (в личном чате — null у onToggleChannelMute) */
    isChannelMuted: Boolean = false,
    onToggleChannelMute: (() -> Unit)? = null,
    session: MeshSession,
    forwardDestinations: List<ForwardDest>,
    onForwardSend: (ForwardDest, String) -> Unit,
    onBack: () -> Unit,
) {
    var draft by remember { mutableStateOf("") }
    var replyTarget by remember { mutableStateOf<ChatMessage?>(null) }
    var showEmoji by remember { mutableStateOf(false) }
    var reactTarget by remember { mutableStateOf<ChatMessage?>(null) }
    // Сообщение, для которого ждём выбор эмодзи в полном пикере (реакция)
    var reactionEmojiTarget by remember { mutableStateOf<ChatMessage?>(null) }
    // Поиск по сообщениям открытого чата (порт MessageSearchBar macOS)
    var showSearch by remember { mutableStateOf(false) }
    var searchQuery by remember { mutableStateOf("") }
    // Пересылка: сообщение, для которого открыт sheet выбора назначения
    var forwardTarget by remember { mutableStateOf<ChatMessage?>(null) }
    // Удаление сообщения из локальной истории (подтверждение диалогом)
    var deleteTarget by remember { mutableStateOf<ChatMessage?>(null) }
    // Очистка всей истории чата/канала (локально; подтверждение диалогом)
    var showClearConfirm by remember { mutableStateOf(false) }
    // Подтверждение отправки геопозиции (📍 в строке ввода)
    var showSendPositionConfirm by remember { mutableStateOf(false) }
    // Пагинация истории (0.16.0 §1): есть ли более старые сообщения вне
    // загруженного окна — обновляется при появлении экрана и после загрузки
    // страницы; кнопка «Загрузить более старые» в начале списка
    var hasMoreHistory by remember { mutableStateOf(false) }
    // Быстрый ответ: список заготовок сообщений рации (⚡ в строке ввода;
    // порт CannedMessagesPicker macOS)
    var showCanned by remember { mutableStateOf(false) }
    // Экспорт истории (JSON/CSV/HTML; порт ChatExportUI ExportMenu macOS):
    // диалог выбора формата → SAF-ланчер → запись байтов в выбранный файл
    var showExportMenu by remember { mutableStateOf(false) }
    var pendingExport by remember { mutableStateOf<ChatExport.Snapshot?>(null) }
    // Вкладки личного чата: 0 = «Информация» (панель о ноде + кнопки),
    // 1 = «Чат» (лента + ввод). Групповой канал (nodeInfo == null) — без
    // вкладок, привычный единый экран
    var selectedTab by remember { mutableStateOf(0) }
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current

    // SAF-ланчеры экспорта: по одному на формат (CreateDocument фиксирует
    // MIME при создании ланчера). pendingExport расходуется один раз и
    // сбрасывается в любом исходе (P3-хвост ревью 06: после отмены SAF
    // снимок «залипал» — следующий выбор формата писал бы устаревшие данные)
    val exportJsonLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("application/json")) { uri ->
        val snapshot = pendingExport
        pendingExport = null
        if (uri != null && snapshot != null) {
            scope.launch { writeExportBytes(context, uri, snapshot, ChatExport.Format.JSON, title) }
        }
    }
    val exportCsvLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("text/csv")) { uri ->
        val snapshot = pendingExport
        pendingExport = null
        if (uri != null && snapshot != null) {
            scope.launch { writeExportBytes(context, uri, snapshot, ChatExport.Format.CSV, title) }
        }
    }
    val exportHtmlLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("text/html")) { uri ->
        val snapshot = pendingExport
        pendingExport = null
        if (uri != null && snapshot != null) {
            scope.launch { writeExportBytes(context, uri, snapshot, ChatExport.Format.HTML, title) }
        }
    }

    // Сообщения с учётом поиска (пустой запрос — полная история)
    val displayedMessages = if (searchQuery.isBlank()) messages else {
        val q = searchQuery.trim()
        messages.filter { it.text.contains(q, ignoreCase = true) }
    }

    // Пагинация истории: актуализируем при появлении экрана И при смене
    // последнего сообщения (новое/очистка — паритет с macOS onChange(last?.id);
    // устаревший флаг после clearConversation самолечился тапом, но здесь
    // мёртвая кнопка на пустом чате исключена — ревью 30.12, P3)
    LaunchedEffect(messages.lastOrNull()?.id) {
        hasMoreHistory = hasMoreHistoryFor()
    }

    // Автопрокрутка вниз при новых сообщениях (триггер — id последнего
    // сообщения, а не размер списка: пагинация истории (0.16.0 §1) добавляет
    // старые сообщения в НАЧАЛО — размер меняется, но «дёргать» ленту вниз
    // не нужно; паритет с macOS — отслеживание messages.last)
    LaunchedEffect(messages.lastOrNull()?.id) {
        // Только вне режима поиска (иначе прокрутка мешает фильтру)
        if (searchQuery.isBlank() && messages.isNotEmpty()) {
            listState.animateScrollToItem(messages.size - 1)
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                // «MeshClient <версия>» — постоянно (паритет заголовка окна
                // macOS; раньше шапка чата прятала версию); за ней — нод/канал,
                // где находишься (0.15.0 UI)
                title = {
                    Text("MeshClient ${BuildConfig.VERSION_NAME} · $title",
                         maxLines = 1, overflow = TextOverflow.Ellipsis)
                },
                navigationIcon = {
                    IconButton(onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, stringResource(R.string.chat_back))
                    }
                },
                actions = {
                    // Экспорт истории (JSON/CSV/HTML; фича 0.10.0; порт
                    // ChatView macOS «Экспорт истории…»)
                    if (buildExportSnapshot != null) {
                        IconButton(onClick = { showExportMenu = true },
                                   enabled = messages.isNotEmpty()) {
                            Text("📤", fontSize = 16.sp)
                        }
                    }
                    // Очистка истории (локально; подтверждение диалогом)
                    IconButton(onClick = { showClearConfirm = true },
                               enabled = messages.isNotEmpty()) {
                        Text("🗑", fontSize = 16.sp)
                    }
                    // Поиск по сообщениям чата
                    IconButton(onClick = {
                        showSearch = !showSearch
                        if (!showSearch) searchQuery = ""
                        // Поиск — по сообщениям: переключаемся на вкладку
                        // «Чат» (в личном чате с вкладками)
                        if (showSearch && nodeInfo != null) selectedTab = 1
                    }) {
                        Text(if (showSearch) "🔍✕" else "🔍", fontSize = 16.sp)
                    }
                    // Mute канала (порт кнопки GroupChatView macOS): локальная
                    // настройка, персист в ChatStore; сообщения остаются в истории
                    onToggleChannelMute?.let { toggleMute ->
                        IconButton(onClick = toggleMute) {
                            Text(if (isChannelMuted) "🔕" else "🔔", fontSize = 16.sp)
                        }
                    }
                },
            )
        },
    ) { padding ->
        // Фон в стиле Telegram: по ЭФФЕКТИВНОЙ теме приложения (LocalDarkTheme
        // учитывает выбор «Внешний вид»), а не по системной — иначе при
        // «Светлая» в приложении и ночном режиме телефона фон расходился
        // с цветовой схемой, и текст ввода становился невидим
        val (bgBase, motifColor) = if (LocalDarkTheme.current) {
            Color(0xFF1C2B3A) to Color.White.copy(alpha = 0.07f)
        } else {
            Color(0xFFE7EEF5) to Color.White.copy(alpha = 0.40f)
        }
        Column(
            Modifier
                .padding(padding)
                .fillMaxSize()
                .background(bgBase)
                .drawBehind { drawTelegramPattern(motifColor) },
        ) {
            // Личный чат с нодой — две вкладки: «Информация» (панель о ноде
            // и удобные кнопки) и «Чат» (лента + ввод). Групповой канал
            // (nodeInfo == null) — без вкладок, привычный единый экран
            val showTabs = nodeInfo != null
            if (showTabs) {
                NodeCardTabs(selected = selectedTab, onSelect = { selectedTab = it })
            }
            if (showTabs && selectedTab == 0) {
                // Вкладка «Информация»: панель о ноде + кнопки (скроллится;
                // заголовок-сворачиватель не нужен — панель всегда развёрнута).
                // Состояние ноды читается в scope родителя (подписанного на
                // uiTick) и передаётся параметрами: NodeInfoPanel с
                // неизменными параметрами пропускается Compose (strong
                // skipping), и её внутренние чтения session не выполняются
                // повторно — ярлыки кнопок «замерли» бы (тот же грабли, что
                // описаны в комментарии NodesScreen про подписку на тик)
                Column(
                    Modifier.fillMaxWidth().weight(1f).verticalScroll(rememberScrollState()),
                ) {
                    nodeInfo?.let { node ->
                        NodeInfoPanel(
                            node = node,
                            manualLocked = nodeInfoManualLocked,
                            onShowOnMap = onShowOnMap,
                            session = session,
                            isFavorite = session.isFavorite(node.num),
                            isMuted = session.isMuted(node.num),
                            isIgnored = session.isIgnored(node.num),
                            collapsible = false,
                        )
                    }
                }
            } else {
                // Вкладка «Чат» (или весь групповой канал)
                // Баннер ответа
                replyTarget?.let { target ->
                    ReplyBanner(target = target, onCancel = { replyTarget = null })
                }

            // Полоса поиска по сообщениям: фильтр + счётчик совпадений
            if (showSearch) {
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text("🔍", fontSize = 14.sp)
                    OutlinedTextField(
                        value = searchQuery,
                        onValueChange = { searchQuery = it },
                        modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                        placeholder = { Text(stringResource(R.string.search_messages_placeholder)) },
                        singleLine = true,
                    )
                    if (searchQuery.isNotBlank()) {
                        Text(
                            context.resources.getQuantityString(
                                R.plurals.chat_search_matches, displayedMessages.size, displayedMessages.size,
                            ),
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.secondary,
                        )
                    }
                    IconButton(onClick = {
                        showSearch = false
                        searchQuery = ""
                    }) {
                        Text("✕", fontSize = 14.sp)
                    }
                }
            }

            Box(
                modifier = Modifier.weight(1f).fillMaxWidth(),
            ) {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize().padding(horizontal = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    // Пагинация истории (0.16.0 §1): кнопка в начале списка —
                    // подгружает страницу более старых сообщений
                    if (hasMoreHistory) {
                        item {
                            TextButton(
                                onClick = {
                                    onLoadOlderMessages()
                                    hasMoreHistory = hasMoreHistoryFor()
                                },
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Text(stringResource(R.string.chat_load_older), fontSize = 14.sp)
                            }
                        }
                    }
                    items(displayedMessages, key = { it.packetID.toLong() }) { message ->
                        MessageBubble(
                            message = message,
                            senderName = if (groupMode && message.isIncoming) {
                                senderNameFor(message.fromNode)
                            } else {
                                null
                            },
                            replyExcerpt = message.replyID?.let { rid ->
                                messages.firstOrNull { it.packetID == rid }?.text?.take(60)
                            },
                            // Дистанция до второй стороны: входящие — от
                            // отправителя; исходящие личного чата — до
                            // получателя (nodeInfo); исходящие канала —
                            // broadcast, без хопов
                            hopsAway = when {
                                message.isIncoming -> hopsAwayFor(message.fromNode)
                                !groupMode -> nodeInfo?.let { hopsAwayFor(it.num) }
                                else -> null
                            },
                            chips = chipsFor(message.packetID),
                            onToggleMine = { emoji -> onToggleMine(message.packetID, emoji) },
                            // Тап и долгий тап — меню действий сообщения
                            onOpenMenu = { reactTarget = message },
                        )
                    }
                }
                // Круглая кнопка «в конец» как в Telegram — появляется при
                // прокрутке вверх, тап возвращает к последним сообщениям
                if (listState.canScrollForward && displayedMessages.isNotEmpty()) {
                    Box(
                        modifier = Modifier
                            .align(Alignment.BottomEnd)
                            .padding(16.dp)
                            .size(48.dp)
                            .clip(CircleShape)
                            .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.92f))
                            .clickable {
                                scope.launch {
                                    listState.animateScrollToItem(displayedMessages.size - 1)
                                }
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            Icons.Filled.KeyboardArrowDown,
                            contentDescription = stringResource(R.string.chat_scroll_to_latest),
                            tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
            } // закрытие вкладки «Чат» (else) — диалоги ниже общие для вкладок

            // Попап реакции (долгий тап по пузырю)
            reactTarget?.let { target ->
                AlertDialog(
                    onDismissRequest = { reactTarget = null },
                    title = { Text(stringResource(R.string.chat_message_actions)) },
                    text = {
                        Column {
                            @OptIn(ExperimentalLayoutApi::class)
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                                verticalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                quickReactionEmojis.forEach { emoji ->
                                    Surface(
                                        shape = CircleShape,
                                        color = MaterialTheme.colorScheme.surfaceVariant,
                                        modifier = Modifier.clickable {
                                            onQuickReact(target.packetID, emoji)
                                            reactTarget = null
                                        },
                                    ) {
                                        Text(emoji, fontSize = 20.sp, modifier = Modifier.padding(6.dp))
                                    }
                                }
                            }
                            Spacer(Modifier.height(8.dp))
                            // Геопозиция: переход на карту с точкой сообщения
                            // (POSITION_APP) — первым пунктом, это основное действие
                            if (target.isLocation) {
                                TextButton(onClick = {
                                    reactTarget = null
                                    onOpenPointOnMap(target.latitude!!, target.longitude!!)
                                }) {
                                    Text(stringResource(R.string.chat_show_on_map))
                                }
                            }
                            // Полный пикер эмодзи: любая реакция, а не только 10 быстрых
                            TextButton(onClick = {
                                reactionEmojiTarget = target
                                reactTarget = null
                            }) {
                                Text(stringResource(R.string.chat_custom_reaction))
                            }
                            TextButton(onClick = {
                                replyTarget = target
                                reactTarget = null
                            }) {
                                Text(stringResource(R.string.chat_reply))
                            }
                            TextButton(onClick = {
                                clipboard.setText(AnnotatedString(target.text))
                                reactTarget = null
                            }) {
                                Text(stringResource(R.string.chat_copy))
                            }
                            TextButton(onClick = {
                                forwardTarget = target
                                reactTarget = null
                            }) {
                                Text(stringResource(R.string.chat_forward))
                            }
                            TextButton(onClick = {
                                reactTarget = null
                                // Системный шеринг (порт ShareLink macOS)
                                val intent = Intent(Intent.ACTION_SEND).apply {
                                    type = "text/plain"
                                    putExtra(Intent.EXTRA_TEXT, target.text)
                                }
                                context.startActivity(
                                    Intent.createChooser(
                                        intent, context.getString(R.string.chat_share_chooser),
                                    ),
                                )
                            }) {
                                Text(stringResource(R.string.chat_share))
                            }
                            TextButton(onClick = {
                                deleteTarget = target
                                reactTarget = null
                            }) {
                                Text(stringResource(R.string.chat_delete), color = MaterialTheme.colorScheme.error)
                            }
                        }
                    },
                    confirmButton = {
                        TextButton(onClick = { reactTarget = null }) { Text(stringResource(R.string.common_close)) }
                    },
                )
            }

            // Подтверждение удаления сообщения (локальная история)
            deleteTarget?.let { target ->
                AlertDialog(
                    onDismissRequest = { deleteTarget = null },
                    title = { Text(stringResource(R.string.chat_delete_title)) },
                    text = {
                        Text(stringResource(R.string.chat_delete_caption))
                    },
                    confirmButton = {
                        TextButton(onClick = {
                            onDeleteMessage(target)
                            deleteTarget = null
                        }) {
                            Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error)
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = { deleteTarget = null }) { Text(stringResource(R.string.common_cancel)) }
                    },
                )
            }

            // Подтверждение очистки истории (локально)
            if (showClearConfirm) {
                AlertDialog(
                    onDismissRequest = { showClearConfirm = false },
                    title = { Text(stringResource(R.string.chat_clear_title)) },
                    text = {
                        Text(stringResource(
                            if (groupMode) R.string.chat_clear_channel_caption
                            else R.string.chat_clear_chat_caption,
                        ))
                    },
                    confirmButton = {
                        TextButton(onClick = {
                            onClearHistory()
                            showClearConfirm = false
                        }) {
                            Text(stringResource(R.string.chat_clear), color = MaterialTheme.colorScheme.error)
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = { showClearConfirm = false }) { Text(stringResource(R.string.common_cancel)) }
                    },
                )
            }

            // Выбор формата экспорта истории (порт ChatExportUI ExportMenu macOS):
            // снапшот строится в момент выбора формата (актуальная история)
            if (showExportMenu && buildExportSnapshot != null) {
                val buildExport = buildExportSnapshot!!
                AlertDialog(
                    onDismissRequest = { showExportMenu = false },
                    title = { Text(stringResource(R.string.chat_export_title)) },
                    text = {
                        Column {
                            Text(stringResource(R.string.chat_export_prompt, title), fontSize = 13.sp)
                            Spacer(Modifier.height(8.dp))
                            TextButton(onClick = {
                                showExportMenu = false
                                pendingExport = buildExport(messages)
                                exportJsonLauncher.launch(
                                    ChatExport.suggestedFilename(title, ChatExport.Format.JSON))
                            }) { Text("JSON") }
                            TextButton(onClick = {
                                showExportMenu = false
                                pendingExport = buildExport(messages)
                                exportCsvLauncher.launch(
                                    ChatExport.suggestedFilename(title, ChatExport.Format.CSV))
                            }) { Text("CSV") }
                            TextButton(onClick = {
                                showExportMenu = false
                                pendingExport = buildExport(messages)
                                exportHtmlLauncher.launch(
                                    ChatExport.suggestedFilename(title, ChatExport.Format.HTML))
                            }) { Text("HTML") }
                        }
                    },
                    confirmButton = {
                        TextButton(onClick = { showExportMenu = false }) { Text(stringResource(R.string.common_cancel)) }
                    },
                )
            }

            // Подтверждение отправки геопозиции (приватность: явное согласие)
            if (showSendPositionConfirm) {
                val pos = session.effectivePosition()
                AlertDialog(
                    onDismissRequest = { showSendPositionConfirm = false },
                    title = { Text(stringResource(R.string.chat_send_position_title)) },
                    text = {
                        Column {
                            Text(stringResource(R.string.chat_send_position_prompt))
                            if (pos != null) {
                                Text(
                                    stringResource(
                                        R.string.chat_send_position_coords,
                                        "%.5f, %.5f".format(java.util.Locale.US, pos.first, pos.second),
                                    )
                                )
                            }
                            Text(
                                stringResource(
                                    if (groupMode) R.string.chat_send_position_group
                                    else R.string.chat_send_position_personal,
                                )
                            )
                        }
                    },
                    confirmButton = {
                        TextButton(onClick = {
                            onSendPosition()
                            showSendPositionConfirm = false
                        }) {
                            Text(stringResource(R.string.common_send))
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = { showSendPositionConfirm = false }) { Text(stringResource(R.string.common_cancel)) }
                    },
                )
            }

            // Быстрый ответ: заготовки сообщений рации (порт CannedMessagesPicker
            // macOS): тап отправляет текст как обычное сообщение чата
            if (showCanned) {
                val canned = session.cannedMessages
                AlertDialog(
                    onDismissRequest = { showCanned = false },
                    title = { Text(stringResource(R.string.canned_title)) },
                    text = {
                        when {
                            session.cannedMessagesBusy -> Text(stringResource(R.string.chat_canned_busy))
                            canned.isEmpty() -> Text(
                                stringResource(R.string.chat_canned_empty)
                            )
                            else -> Column(
                                // Прокрутка как у macOS CannedMessagesPicker
                                // (ScrollView maxHeight 220): длинные списки
                                // не обрезаются на маленьких экранах (P2.6)
                                modifier = Modifier
                                    .heightIn(max = 320.dp)
                                    .verticalScroll(rememberScrollState())
                            ) {
                                canned.forEach { msg ->
                                    TextButton(
                                        onClick = {
                                            onSend(msg, null)
                                            showCanned = false
                                        },
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Text(msg, modifier = Modifier.fillMaxWidth())
                                    }
                                }
                            }
                        }
                    },
                    confirmButton = {
                        TextButton(onClick = { showCanned = false }) { Text(stringResource(R.string.common_close)) }
                    },
                )
            }

            // Поле ввода — только на вкладке «Чат» (или в групповом канале,
            // где вкладок нет): на вкладке «Информация» ввод не нужен
            if (!showTabs || selectedTab == 1) {
                val draftBytes = draft.toByteArray(Charsets.UTF_8).size
                Row(
                    Modifier.fillMaxWidth().padding(8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                // TalkBack-описания резолвятся ВНЕ clearAndSetSemantics
                // (его лямбда — не @Composable-контекст)
                val sendPositionDesc = stringResource(R.string.chat_send_position_icon)
                // Отправить свою геопозицию сообщением (POSITION_APP)
                // С подтверждением: «Вы хотите отправить своё местонахождение?»
                // (без позиции диалог не показываем — ошибка в статусе).
                // Disabled вне подключения (паритет с macOS .disabled) +
                // TalkBack-описание (P3-хвост ревью 06)
                IconButton(onClick = {
                    if (session.effectivePosition() != null) {
                        showSendPositionConfirm = true
                    } else {
                        onSendPosition()
                    }
                }, enabled = session.connected) {
                    Text("📍", fontSize = 18.sp,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = sendPositionDesc
                        })
                }
                // Быстрый ответ: заготовки сообщений рации (CannedMessageModule).
                // Тап по заготовке отправляет её текст как обычное сообщение чата;
                // если заготовки не загружены — грузим по требованию (get-запрос).
                // Disabled вне подключения (паритет с macOS) + TalkBack-описание
                IconButton(onClick = {
                    showCanned = true
                    if (session.cannedMessages.isEmpty()) {
                        session.refreshCannedMessages()
                    }
                }, enabled = session.connected) {
                    val cannedDesc = stringResource(R.string.chat_canned_icon)
                    Text("⚡", fontSize = 18.sp,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = cannedDesc
                        })
                }
                IconButton(onClick = { showEmoji = true }, enabled = session.connected) {
                    val emojiDesc = stringResource(R.string.emoji_title)
                    Text("☺", fontSize = 22.sp,
                        modifier = Modifier.clearAndSetSemantics {
                            contentDescription = emojiDesc
                        })
                }
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    modifier = Modifier.weight(1f),
                    placeholder = { Text(stringResource(R.string.chat_input_placeholder)) },
                    maxLines = 4,
                )
                // Счётчик байт: показываем при приближении к лимиту LoRa (3/4
                // от 200), красный при превышении — oversized-пакет прошивка
                // проигнорирует (живая находка 2026-12-23). Отправка блокируется.
                if (draftBytes > MeshSession.MAX_TEXT_BYTES * 3 / 4) {
                    Text(
                        "$draftBytes/${MeshSession.MAX_TEXT_BYTES}",
                        fontSize = 11.sp,
                        color = if (draftBytes > MeshSession.MAX_TEXT_BYTES) Color.Red else Color.Gray,
                    )
                }
                IconButton(
                    onClick = {
                        val trimmed = draft.trim()
                        if (trimmed.isNotEmpty()) {
                            onSend(trimmed, replyTarget?.packetID)
                            draft = ""
                            replyTarget = null
                        }
                    },
                    enabled = draft.isNotBlank() && draftBytes <= MeshSession.MAX_TEXT_BYTES,
                ) {
                    Icon(Icons.Default.Send, stringResource(R.string.common_send))
                }
            }
            } // закрытие условия «поле ввода — только на вкладке Чат»
        }
    }

    if (showEmoji) {
        EmojiPickerSheet(
            onPick = { draft += it },
            onDismiss = { showEmoji = false },
        )
    }

    // Пикер эмодзи в режиме реакции: выбранный эмодзи уходит как tapback
    reactionEmojiTarget?.let { target ->
        EmojiPickerSheet(
            title = stringResource(R.string.chat_reaction_title),
            onPick = { emoji ->
                onQuickReact(target.packetID, emoji)
                reactionEmojiTarget = null
            },
            onDismiss = { reactionEmojiTarget = null },
        )
    }

    // Пересылка: выбор назначения + редактируемый текст
    forwardTarget?.let { msg ->
        ForwardDialog(
            message = msg,
            destinations = forwardDestinations,
            onDismiss = { forwardTarget = null },
            onSend = { dest, text ->
                onForwardSend(dest, text)
                forwardTarget = null
            },
        )
    }
}

// ---- Пузырь сообщения ----

@Composable
private fun MessageBubble(
    message: ChatMessage,
    senderName: String?,
    replyExcerpt: String?,
    hopsAway: UInt?,
    chips: List<ReactionChip>,
    onToggleMine: (String) -> Unit,
    /** Открыть меню действий сообщения (тап или долгий тап) */
    onOpenMenu: () -> Unit,
) {
    val incoming = message.isIncoming
    Column(
        Modifier
            .fillMaxWidth()
            .pointerInput(onOpenMenu) {
                // Тап открывает меню действий (паритет с долгим тапом);
                // переход на карту для геопозиции — пункт «Показать на карте»
                // в самом меню
                detectTapGestures(
                    onTap = { onOpenMenu() },
                    onLongPress = { onOpenMenu() },
                )
            },
        horizontalAlignment = if (incoming) Alignment.Start else Alignment.End,
    ) {
        if (senderName != null) {
            // Имя ноды — яркий контрастный шрифт (запрос 28.12): onSurface
            // + SemiBold + 12.sp (раньше 11.sp secondary — сливалось)
            Text(
                senderName,
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.padding(start = 12.dp, end = 12.dp, bottom = 2.dp),
            )
        }
        Surface(
            color = if (incoming) {
                MaterialTheme.colorScheme.surfaceVariant
            } else {
                MaterialTheme.colorScheme.primaryContainer
            },
            shape = RoundedCornerShape(12.dp),
            modifier = Modifier.widthIn(max = 320.dp),
        ) {
            Column(Modifier.padding(horizontal = 10.dp, vertical = 6.dp)) {
                if (replyExcerpt != null) {
                    Text(
                        "↳ $replyExcerpt",
                        fontSize = 11.sp,
                        fontStyle = FontStyle.Italic,
                        color = MaterialTheme.colorScheme.secondary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Text(message.text, fontSize = 15.sp)

                // Чипы реакций
                if (chips.isNotEmpty()) {
                    Row(
                        Modifier.padding(top = 4.dp),
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        chips.forEach { chip ->
                            ReactionChipView(
                                chip = chip,
                                onClick = { if (chip.mine) onToggleMine(chip.emoji) },
                            )
                        }
                    }
                }

                // Мета-строка: дата + время, хопы, статус
                Row(
                    Modifier.padding(top = 2.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    // Дата/время и хопы — ярче меты (запрос 28.12):
                    // onSurfaceVariant + Medium + 11.sp (раньше 10.sp
                    // outline — самый тусклый уровень M3)
                    Text(
                        timeFormat.format(message.date),
                        fontSize = 11.sp,
                        fontWeight = FontWeight.Medium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    // Хопы: на всех сообщениях, где известна дистанция до
                    // второй стороны (входящие — от отправителя, исходящие —
                    // до получателя)
                    if (hopsAway != null) {
                        Text(
                            LocalContext.current.resources.getQuantityString(
                                R.plurals.common_hops, hopsAway.toInt(), hopsAway.toInt(),
                            ),
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Medium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    if (!incoming) {
                        StatusMark(message.status)
                    }
                }
            }
        }
    }
}

@Composable
private fun ReactionChipView(chip: ReactionChip, onClick: () -> Unit) {
    Surface(
        shape = CircleShape,
        color = if (chip.mine) {
            MaterialTheme.colorScheme.primary.copy(alpha = 0.25f)
        } else {
            MaterialTheme.colorScheme.secondary.copy(alpha = 0.12f)
        },
        modifier = Modifier.clickable(onClick = onClick),
    ) {
        Row(
            Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(chip.emoji, fontSize = 13.sp)
            if (chip.count > 1) {
                Text(
                    "${chip.count}",
                    fontSize = 10.sp,
                    color = MaterialTheme.colorScheme.secondary,
                )
            }
        }
    }
}

@Composable
private fun StatusMark(status: MessageStatus) {
    when (status) {
        MessageStatus.Sending -> Text("⏳", fontSize = 10.sp, color = MaterialTheme.colorScheme.outline)
        MessageStatus.Delivered -> Text("✓", fontSize = 10.sp, color = MaterialTheme.colorScheme.primary)
        MessageStatus.Failed -> Text("✗", fontSize = 10.sp, color = MaterialTheme.colorScheme.error)
    }
}

// ---- Баннер ответа ----

@Composable
private fun ReplyBanner(target: ChatMessage, onCancel: () -> Unit) {
    Surface(color = MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text(
                    stringResource(R.string.chat_reply_banner),
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.primary,
                )
                Text(
                    target.text.take(80),
                    fontSize = 12.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            IconButton(onCancel) {
                Text("✕", fontSize = 14.sp)
            }
        }
    }
}

// ---- Панель информации о ноде (порт macOS ChatView NodeInfoPanel) ----

/**
 * Раскрывающаяся панель «Информация о ноде» над лентой личного чата:
 * ID, User ID, имена, аппаратное обеспечение, роль, позиция (+ «На карте»),
 * время в сети, SNR, хопы, канал, MQTT, телеметрия (батарея, напряжение,
 * загрузка канала, эфирное время, аптайм, окружение/питание из
 * TELEMETRY_APP). Каждая строка опциональна — показывается
 * только при наличии данных.
 */
@Composable
private fun NodeInfoPanel(
    node: MeshNode,
    manualLocked: Boolean,
    onShowOnMap: (() -> Unit)?,
    session: MeshSession? = null,
    // Состояние передаётся родителем параметрами (см. комментарий у вызова):
    // внутренние чтения session в пропускаемой панели не переинвалидируются
    isFavorite: Boolean = false,
    isMuted: Boolean = false,
    isIgnored: Boolean = false,
    // Заголовок-сворачиватель «Информация о ноде»: в отдельной вкладке
    // «Информация» он не нужен (панель и так развёрнута) — collapsible=false
    collapsible: Boolean = true,
) {
    var expanded by remember { mutableStateOf(true) }
    var deleteConfirm by remember { mutableStateOf(false) }
    val context = LocalContext.current
    Surface(color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp)) {
            if (collapsible) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .clickable { expanded = !expanded }
                        .padding(vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        stringResource(R.string.node_card_title),
                        fontWeight = FontWeight.Medium,
                        fontSize = 13.sp,
                        modifier = Modifier.weight(1f),
                    )
                    Text(
                        if (expanded) "▾" else "▸",
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.secondary,
                    )
                }
            }
            if (expanded || !collapsible) {
                val nodeIdString = "!%08x".format(node.num.toLong())
                InfoLine(stringResource(R.string.node_card_id), "$nodeIdString (${node.num})")
                if (node.userID.isNotEmpty() && node.userID != nodeIdString) {
                    InfoLine("User ID", node.userID)
                }
                if (node.longName.isNotEmpty()) InfoLine(stringResource(R.string.node_card_name), node.longName)
                if (node.shortName.isNotEmpty()) InfoLine(stringResource(R.string.node_card_short_name), node.shortName)
                node.hwModelText?.let { InfoLine(stringResource(R.string.node_card_hardware), it) }
                node.roleText?.let { InfoLine(stringResource(R.string.node_card_role), it) }
                // (0,0) = GPS без фикса / позиция не задана: не показываем
                // как реальную (паритет с картой, списком и расстояниями macOS)
                if (node.hasValidPosition) {
                    val posText = String.format(
                        Locale.US, "%.5f, %.5f", node.latitude!!, node.longitude!!,
                    ) + (node.altitude?.let { " · " + stringResource(R.string.node_card_altitude_value, it) } ?: "")
                    Row(
                        Modifier.fillMaxWidth().padding(vertical = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            stringResource(R.string.node_card_position),
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.secondary,
                            modifier = Modifier.weight(1f),
                        )
                        Text(posText, fontSize = 12.sp, fontWeight = FontWeight.Medium)
                        if (onShowOnMap != null) {
                            TextButton(onClick = onShowOnMap) {
                                Text(stringResource(R.string.node_card_show_on_map), fontSize = 12.sp)
                            }
                        }
                    }
                    if (manualLocked) {
                        Text(
                            stringResource(R.string.node_card_manual_lock),
                            fontSize = 11.sp,
                            color = MaterialTheme.colorScheme.primary,
                        )
                    }
                }
                node.lastHeard?.let { InfoLine(stringResource(R.string.node_card_online), formatLastHeard(it, context)) }
                // Расстояние и пеленг до ноды (порт NodeInfoPanel macOS)
                session?.distanceText(node.num)?.let { InfoLine(stringResource(R.string.node_card_distance), it) }
                // Локальная заметка ноды: метка «чья это нода» в сети на
                // сотни нод (персистится в ChatStore, показывается в списке)
                var noteDraft by remember(node.num) {
                    mutableStateOf(session?.nodeNote(node.num) ?: "")
                }
                Row(
                    Modifier.fillMaxWidth().padding(vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OutlinedTextField(
                        value = noteDraft,
                        onValueChange = { noteDraft = it },
                        label = { Text(stringResource(R.string.node_card_note), fontSize = 12.sp) },
                        placeholder = { Text(stringResource(R.string.node_card_note_placeholder), fontSize = 12.sp) },
                        singleLine = true,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(onClick = { session?.setNodeNote(noteDraft, node.num) }) {
                        Text(stringResource(R.string.common_save), fontSize = 12.sp)
                    }
                }
                node.snr?.let {
                    InfoLine("SNR", String.format(Locale.US, "%.1f dB", it))
                }
                node.hopsAway?.let { InfoLine(stringResource(R.string.node_card_hops_to_us), "$it") }
                if (node.channel > 0u) InfoLine(stringResource(R.string.node_card_channel), "${node.channel}")
                // Телеметрия: батарея, напряжение, загрузка канала, эфирное
                // время, аптайм, окружение/питание (TELEMETRY_APP), время
                // последнего пакета (порт TelemetryInfoGrid.swift)
                TelemetryInfoRows(node)
                // Активность (0.15.0 §2): таймлайн heard-событий + почасовая
                // гистограмма за 24 ч (порт NodeActivitySection.swift)
                NodeActivitySection(session, node.num)
                // Тренды телеметрии (0.15.0 §4): спарклайны батареи/напряжения/
                // температуры (порт TelemetryTrendsSection.swift)
                TelemetryTrendsSection(session, node.num)
                // Трассировка (TRACEROUTE_APP): маршрут до ноды через mesh
                if (node.traceroutePending) {
                    Row(
                        Modifier.fillMaxWidth().padding(vertical = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                        Text(
                            stringResource(R.string.trace_building),
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.secondary,
                        )
                    }
                }
                node.tracerouteRoute?.let { route ->
                    if (route.isNotEmpty()) {
                        val names = route.joinToString(" → ") { num ->
                            session?.node(num)?.displayName ?: "!%08x".format(num.toLong())
                        }
                        InfoLine(stringResource(R.string.trace_route), names)
                        node.tracerouteAt?.let {
                            InfoLine(stringResource(R.string.trace_route_requested), formatLastHeard(it, context))
                        }
                    }
                }
                node.tracerouteError?.let { InfoLine(stringResource(R.string.trace_route_failed), it) }
                // Подсказка свежести цели (порт NodeInfoPanel macOS): нода
                // давно не слышна — маршрут может не построиться (видна до
                // и во время запроса)
                session?.tracerouteStaleWarning(node.num)?.let { warn ->
                    Text(
                        "⚠ $warn",
                        fontSize = 11.sp,
                        color = Color(0xFFE65100),
                    )
                }
                if (session != null) {
                    TextButton(
                        onClick = { session.sendTraceroute(node.num) },
                        enabled = session.connected && !node.traceroutePending,
                    ) {
                        Text(stringResource(R.string.trace_request), fontSize = 12.sp)
                    }
                }
                // Уровень приёма («ping»): rx_snr/rx_rssi пакета-ответа ноды,
                // измеренные нашим радио (POSITION_APP + want_response/want_ack);
                // RSSI → грубая оценка дальности. Не для своей ноды (ping к себе
                // бессмысленен — рация не подтверждает эхом свои же пакеты)
                if (session != null && node.num != session.myNodeNum) {
                    if (node.rxLevelPending) {
                        Row(
                            Modifier.fillMaxWidth().padding(vertical = 2.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                            Text(
                                stringResource(R.string.node_card_rx_pending),
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.secondary,
                            )
                        }
                    }
                    session.rxLevelText(node.num)?.let { level ->
                        InfoLine(stringResource(R.string.node_card_rx_level), level)
                        node.rxLevelAt?.let { at ->
                            Text(
                                stringResource(R.string.node_card_rx_requested, formatLastHeard(at, context)),
                                fontSize = 11.sp,
                                color = MaterialTheme.colorScheme.secondary,
                            )
                        }
                    }
                    session.rxLevelDistanceKm(node.num)?.let { km ->
                        Text(
                            stringResource(R.string.node_card_rx_estimate, GeoMath.distanceText(km)),
                            fontSize = 11.sp,
                            color = MaterialTheme.colorScheme.secondary,
                        )
                    }
                    node.rxLevelError?.let { err ->
                        Text(
                            err,
                            fontSize = 11.sp,
                            color = Color(0xFFE65100),
                        )
                    }
                    TextButton(
                        onClick = { session.sendRxLevelRequest(node.num) },
                        enabled = session.connected && !node.rxLevelPending,
                    ) {
                        Text(stringResource(R.string.node_card_rx_request), fontSize = 12.sp)
                    }
                }
                if (node.viaMqtt) InfoLine("MQTT", stringResource(R.string.node_card_mqtt_via))
                // Управление нодой (порт NodeActionButtons macOS) — не для своей ноды
                if (session != null && node.num != session.myNodeNum) {
                    Spacer(Modifier.height(4.dp))
                    val isFav = isFavorite
                    val isMut = isMuted
                    val isIgn = isIgnored
                    // Два ряда по две кнопки равной ширины (4 в ряд не
                    // умещаются на экране телефона)
                    Column(
                        Modifier.fillMaxWidth(),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            TextButton(
                                onClick = { session.toggleFavorite(node.num) },
                                modifier = Modifier.weight(1f),
                            ) {
                                Text(stringResource(if (isFav) R.string.node_card_fav_off else R.string.node_card_fav_on),
                                    fontSize = 12.sp, maxLines = 1)
                            }
                            TextButton(
                                onClick = { session.toggleMuted(node.num) },
                                modifier = Modifier.weight(1f),
                            ) {
                                Text(stringResource(if (isMut) R.string.node_card_unmute else R.string.node_card_mute),
                                    fontSize = 12.sp, maxLines = 1)
                            }
                        }
                        Row(
                            Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            TextButton(
                                onClick = { session.toggleIgnored(node.num) },
                                modifier = Modifier.weight(1f),
                            ) {
                                Text(stringResource(if (isIgn) R.string.node_card_unignore else R.string.node_card_ignore),
                                    fontSize = 12.sp, maxLines = 1)
                            }
                            TextButton(
                                onClick = { deleteConfirm = true },
                                modifier = Modifier.weight(1f),
                            ) {
                                Text(stringResource(R.string.chat_delete), fontSize = 12.sp, maxLines = 1,
                                    color = MaterialTheme.colorScheme.error)
                            }
                        }
                    }
                }
                Spacer(Modifier.height(8.dp))
            }
        }
    }
    if (deleteConfirm && session != null) {
        AlertDialog(
            onDismissRequest = { deleteConfirm = false },
            title = { Text(stringResource(R.string.node_delete_title)) },
            text = {
                Text(stringResource(R.string.node_delete_caption))
            },
            confirmButton = {
                TextButton(onClick = {
                    session.removeNode(node.num)
                    deleteConfirm = false
                }) {
                    Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { deleteConfirm = false }) { Text(stringResource(R.string.common_cancel)) }
            },
        )
    }
}

@Composable
private fun InfoLine(label: String, value: String) {
    Row(
        Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(label, fontSize = 12.sp, color = MaterialTheme.colorScheme.secondary)
        Text(value, fontSize = 12.sp, fontWeight = FontWeight.Medium)
    }
}

/** «5 мин назад · 15.12, 18:20» (порт относительного+абсолютного lastHeard) */
private fun formatLastHeard(date: Date, context: Context): String {
    val diffMs = Date().time - date.time
    val abs = SimpleDateFormat("dd.MM, HH:mm", Locale.getDefault()).format(date)
    val rel = when {
        diffMs < 60_000 -> context.getString(R.string.common_just_now)
        diffMs < 3_600_000 -> context.getString(R.string.common_minutes_ago, diffMs / 60_000)
        diffMs < 86_400_000 -> context.getString(R.string.common_hours_ago, diffMs / 3_600_000)
        else -> context.getString(R.string.common_days_ago, diffMs / 86_400_000)
    }
    return "$rel · $abs"
}

// ---- Фон чата в стиле Telegram ----

/** Тонкий узор дудлов (пузыри, сердца, звёзды, три точки) — тот же мотив,
    что и в macOS-версии (TelegramBackground.swift) */
private fun DrawScope.drawTelegramPattern(motifColor: Color) {
    val spacing = 150.dp.toPx()
    val motifSize = 26.dp.toPx()
    val color = motifColor
    var row = 0
    var y = -spacing
    while (y < size.height + spacing) {
        val offsetX = if (row % 2 == 0) 0f else spacing / 2f
        var col = 0
        var x = -spacing + offsetX
        while (x < size.width + spacing) {
            drawTelegramMotif(color, x, y, motifSize, (row * 7 + col * 3) % 4)
            x += spacing
            col++
        }
        y += spacing
        row++
    }
}

/** Один мотив узора: 0 — пузырь, 1 — сердце, 2 — звезда, 3 — три точки */
private fun DrawScope.drawTelegramMotif(
    color: Color, cx: Float, cy: Float, s: Float, index: Int,
) {
    when (index) {
        0 -> {
            // Пузырь сообщения: скруглённый прямоугольник + хвостик
            val w = s
            val h = s * 0.68f
            val left = cx - w / 2f
            val top = cy - h / 2f - s * 0.06f
            drawRoundRect(
                color = color,
                topLeft = Offset(left, top),
                size = Size(w, h),
                cornerRadius = CornerRadius(s * 0.2f, s * 0.2f),
            )
            val tail = Path().apply {
                moveTo(cx - s * 0.3f, top + h - s * 0.02f)
                lineTo(cx - s * 0.38f, top + h + s * 0.24f)
                lineTo(cx - s * 0.12f, top + h - s * 0.02f)
                close()
            }
            drawPath(tail, color)
        }
        1 -> {
            // Сердце (две кубические кривые Безье)
            val path = Path().apply {
                moveTo(cx, cy + s * 0.4f)
                cubicTo(
                    cx - s * 0.5f, cy + s * 0.05f,
                    cx - s * 0.45f, cy - s * 0.4f,
                    cx, cy - s * 0.12f,
                )
                cubicTo(
                    cx + s * 0.45f, cy - s * 0.4f,
                    cx + s * 0.5f, cy + s * 0.05f,
                    cx, cy + s * 0.4f,
                )
                close()
            }
            drawPath(path, color)
        }
        2 -> {
            // Пятилучевая звезда
            val path = Path()
            val outer = s * 0.5f
            val inner = s * 0.21f
            for (i in 0 until 10) {
                val angle = Math.toRadians((-90 + i * 36).toDouble())
                val radius = if (i % 2 == 0) outer else inner
                val px = cx + radius * cos(angle).toFloat()
                val py = cy + radius * sin(angle).toFloat()
                if (i == 0) path.moveTo(px, py) else path.lineTo(px, py)
            }
            path.close()
            drawPath(path, color)
        }
        else -> {
            // «Печатает…» — три точки
            val r = s * 0.09f
            drawCircle(color, r, Offset(cx - s * 0.28f, cy))
            drawCircle(color, r, Offset(cx, cy))
            drawCircle(color, r, Offset(cx + s * 0.28f, cy))
        }
    }
}

// ---- Пересылка сообщений (порт ForwardSheet macOS) ----

/** Назначение пересылаемого сообщения: личный чат узла или канал */
private sealed class ForwardDest {
    data class Node(val num: UInt, val label: String) : ForwardDest()
    data class Channel(val index: Int, val label: String) : ForwardDest()
}

/** Назначения пересылки: известные ноды (без себя, избранные первыми —
    сортировка nodesSnapshot) + включённые каналы */
private fun buildForwardDestinations(session: MeshSession): List<ForwardDest> {
    val result = mutableListOf<ForwardDest>()
    for (node in session.nodesSnapshot()) {
        result.add(ForwardDest.Node(node.num, node.displayName))
    }
    for (chan in session.channelsSnapshot()) {
        if (!chan.isDisabled) result.add(ForwardDest.Channel(chan.index, chan.name))
    }
    return result
}

/** Dialog «Переслать сообщение»: превью оригинала, выбор назначения
    и редактируемый текст (по умолчанию — текст оригинала; в протоколе
    Meshtastic нет семантики forward — сообщение уходит как новое) */
@Composable
private fun ForwardDialog(
    message: ChatMessage,
    destinations: List<ForwardDest>,
    onDismiss: () -> Unit,
    onSend: (ForwardDest, String) -> Unit,
) {
    var text by remember { mutableStateOf(message.text) }
    var selected by remember { mutableStateOf<ForwardDest?>(null) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.chat_forward_title)) },
        text = {
            Column(Modifier.heightIn(max = 440.dp)) {
                // Превью оригинала
                Surface(
                    color = MaterialTheme.colorScheme.surfaceVariant,
                    shape = RoundedCornerShape(8.dp),
                ) {
                    Text(
                        message.text.take(140),
                        fontSize = 12.sp,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(8.dp),
                    )
                }
                Spacer(Modifier.height(8.dp))
                Text(stringResource(R.string.chat_forward_destination), fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.secondary)
                LazyColumn(
                    Modifier.weight(1f, fill = false).heightIn(max = 180.dp),
                ) {
                    items(destinations) { dest ->
                        val label = when (dest) {
                            is ForwardDest.Node -> "👤 ${dest.label}"
                            is ForwardDest.Channel -> "👥 ${dest.label}"
                        }
                        Surface(
                            color = if (selected == dest) {
                                MaterialTheme.colorScheme.primary.copy(alpha = 0.15f)
                            } else {
                                Color.Transparent
                            },
                            shape = RoundedCornerShape(6.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { selected = dest },
                        ) {
                            Text(
                                label,
                                fontSize = 13.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 6.dp),
                            )
                        }
                    }
                }
                Spacer(Modifier.height(8.dp))
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text(stringResource(R.string.chat_forward_text)) },
                    maxLines = 4,
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val dest = selected
                    val trimmed = text.trim()
                    if (dest != null && trimmed.isNotEmpty()) {
                        onSend(dest, trimmed)
                    }
                },
                enabled = selected != null && text.isNotBlank(),
            ) {
                Text(stringResource(R.string.chat_forward_action))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_cancel)) }
        },
    )
}

// ---- Экспорт истории (фича 0.10.0; порт ChatExportUI.swift macOS) ----

/** Версия приложения для шапки экспорта (versionName пакета; паритет
    с CFBundleShortVersionString в macOS) */
internal fun appVersionName(context: Context): String = try {
    @Suppress("DEPRECATION")
    context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "0.0.0"
} catch (e: Exception) {
    "0.0.0"
}

/** Имена нод для экспорта: известные ноды по номерам (неизвестные опустятся
    на !hex-фолбэк ChatExport.nodeName) */
internal fun exportNodeNames(session: MeshSession, nums: Collection<UInt>): Map<UInt, String> =
    nums.mapNotNull { num -> session.node(num)?.let { node -> num to node.displayName } }.toMap()

/** Запись байтов экспорта в выбранный файл (SAF) + подтверждение/ошибка
    через Toast и Diagnostics (паттерны остального UI) */
/**
 * Сегментированные вкладки карточки ноды («Информация»/«Чат») — pill-стиль
 * (сегмент-контрол): скруглённый контейнер surfaceVariant, активная пилюля
 * залита primary (onPrimary-текст), плавная цветовая анимация переключения
 * (200 мс). Раньше — дефолтный TabRow с чёрточкой-индикатором. Android-
 *-only: на macOS у карточки нод вкладок нет (сайдбар-модель) — правило
 * паритета к декоративному контролю не применяется.
 */
@Composable
private fun NodeCardTabs(selected: Int, onSelect: (Int) -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 6.dp)
            .clip(RoundedCornerShape(50))
            .background(MaterialTheme.colorScheme.surfaceVariant),
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        listOf(stringResource(R.string.chat_tab_info) to 0,
            stringResource(R.string.chat_tab_chat) to 1).forEach { (label, index) ->
            val isSelected = selected == index
            val pillColor by animateColorAsState(
                targetValue = if (isSelected) {
                    MaterialTheme.colorScheme.primary
                } else {
                    Color.Transparent
                },
                label = "node-card-tab-pill",
                animationSpec = tween(durationMillis = 200),
            )
            val contentColor by animateColorAsState(
                targetValue = if (isSelected) {
                    MaterialTheme.colorScheme.onPrimary
                } else {
                    MaterialTheme.colorScheme.onSurfaceVariant
                },
                label = "node-card-tab-content",
                animationSpec = tween(durationMillis = 200),
            )
            Box(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(50))
                    .background(pillColor)
                    .clickable { onSelect(index) }
                    .padding(vertical = 8.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    color = contentColor,
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    maxLines = 1,
                )
            }
        }
    }
}

internal suspend fun writeExportBytes(context: Context, uri: Uri?, snapshot: ChatExport.Snapshot,
                                      format: ChatExport.Format, chatTitle: String) {
    if (uri == null) return // пользователь отменил выбор файла
    val fileName = ChatExport.suggestedFilename(chatTitle, format)
    try {
        // Построение данных и запись — на IO (ревью P1.7: на main thread
        // большая история рисковала ANR); Toast — на main (вызов из
        // колбэка ланчера через scope.launch)
        val bytes = withContext(Dispatchers.IO) {
            val b = ChatExport.bytes(snapshot, format, appVersionName(context), Date())
            context.contentResolver.openOutputStream(uri)?.use { it.write(b) }
            b
        }
        Diagnostics.log("Экспорт истории: $fileName (${bytes.size} байт)")
        Toast.makeText(
            context,
            context.getString(R.string.export_history_done, fileName),
            Toast.LENGTH_SHORT,
        ).show()
    } catch (e: Exception) {
        Diagnostics.log("Ошибка экспорта истории: $fileName — ${e.message}")
        Toast.makeText(
            context,
            context.getString(
                R.string.common_export_error,
                e.message ?: context.getString(R.string.common_unknown_error),
            ),
            Toast.LENGTH_LONG,
        ).show()
    }
}

/** Снапшот одного личного чата для экспорта (узел + его сообщения + имена) */
internal fun nodeExportSnapshot(session: MeshSession, nodeNum: UInt,
                                messages: List<ChatMessage>): ChatExport.Snapshot {
    val senders = buildSet {
        add(nodeNum)
        messages.forEach { add(it.fromNode) }
    }
    return ChatExport.Snapshot(
        direct = mapOf(nodeNum to messages),
        nodeNames = exportNodeNames(session, senders),
        myNodeNum = session.myNodeNum,
    )
}

/** Снапшот одного группового чата (канал) для экспорта */
internal fun channelExportSnapshot(session: MeshSession, channelIndex: Int,
                                   messages: List<ChatMessage>): ChatExport.Snapshot {
    val senders = messages.map { it.fromNode }.toSet()
    return ChatExport.Snapshot(
        channels = mapOf(channelIndex to messages),
        nodeNames = exportNodeNames(session, senders),
        channelNames = session.channelsSnapshot()
            .filter { it.index == channelIndex }
            .associate { it.index to it.name.ifEmpty { "Канал ${it.index}" } },
        myNodeNum = session.myNodeNum,
    )
}
