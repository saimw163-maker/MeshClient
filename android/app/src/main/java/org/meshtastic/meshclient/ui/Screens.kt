package org.meshtastic.meshclient.ui

import androidx.annotation.StringRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.ChatMessage
import org.meshtastic.meshclient.ChatStore
import org.meshtastic.meshclient.ChannelInfo
import org.meshtastic.meshclient.ChannelRole
import org.meshtastic.meshclient.MeshtasticService
import org.meshtastic.meshclient.MeshNode
import org.meshtastic.meshclient.MeshSession
import org.meshtastic.meshclient.pskWarning
import org.meshtastic.meshclient.R
import java.text.SimpleDateFormat
import java.util.Locale

private val timeFormat = SimpleDateFormat("HH:mm", Locale.getDefault())

@Composable
internal fun NotReadyPlaceholder() {
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Text(stringResource(R.string.common_ble_starting), color = MaterialTheme.colorScheme.secondary)
    }
}

@Composable
internal fun EmptyPlaceholder(text: String) {
    Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
        Text(text, color = MaterialTheme.colorScheme.secondary)
    }
}

// ---- Экран узлов ----

@Composable
fun NodesScreen(version: Int, onOpenChat: (UInt) -> Unit, onOpenChannel: (Int) -> Unit) {
    // Прямая подписка на тик сервиса в своём scope (чтение uiTick): экран
    // гарантированно перерисовывается на каждое обновление сервиса. Параметр
    // version от родителя scope надёжно не инвалидирует (content-lambda
    // Scaffold / strong skipping) — баг «список нод замер на заглушке».
    MeshtasticService.uiTick.value
    val service = MeshtasticService.instance ?: run {
        NotReadyPlaceholder()
        return
    }
    val session = service.session
    // Потеря связи с рацией: главный экран очищает список нод — устаревшие
    // ноды отключённой рации вводили в заблуждение (запрос 28.12). Сессия
    // данные при обрыве НЕ очищает (карта/чаты продолжают использовать
    // последние известные позиции; сессия чистит ноды только при новом
    // подключении — состояние другой рации не наследуем). Список
    // восстанавливается после переподключения (дамп node_info); имя рации
    // в шапке при обрыве — красным (MeshClientApp topBar). Перерисовка —
    // по тику сервиса (подписка выше + poll 1с).
    if (!session.connected) {
        EmptyPlaceholder(stringResource(R.string.node_list_disconnected))
        return
    }
    val allNodes = session.nodesSnapshot()
    if (allNodes.isEmpty()) {
        EmptyPlaceholder(stringResource(R.string.node_list_empty))
        return
    }
    // Быстрый фильтр списка нод (порт NodeFilter macOS): все / избранное /
    // слышимые за час; комбинируется с поиском. Логика — в чистой функции
    // filterNodesForList (юнит-тест NodeFilterTest)
    var nodeFilter by remember { mutableStateOf(NodeFilter.All) }
    var searchQuery by remember { mutableStateOf("") }
    // Глобальный поиск по всем чатам (0.13.0 §4; порт SidebarView macOS):
    // ChatStore FTS5/LIKE — синхронный запрос к локальной SQLite; пересчёт
    // на смену запроса (результаты зависят только от БД и запроса)
    val messageHits = remember(searchQuery) {
        if (searchQuery.isBlank()) emptyList()
        else session.searchMessages(searchQuery, 30)
    }
    /// Сортировка списка по расстоянию от нашей позиции (переключается
    /// чипом в строке фильтров; порт sortNearby macOS)
    var sortNearby by remember { mutableStateOf(false) }
    // Своя нода с валидной позицией (GPS-фикс или координаты из настроек
    // «Фиксированные координаты») — первой в списке: тап открывает карточку
    // ноды с кнопкой «На карте». Без этого при отсутствии данных о спутнике
    // заданные в настройках координаты в списке не были видны вообще
    // (своя нода раньше исключалась из nodesSnapshot)
    val ownNode = session.node(session.myNodeNum)
    val ownInList = ownNode?.takeIf {
        session.myNodeNum != 0u && it.hasValidPosition
    }
    val nodes = filterNodesForList(
        nodes = listOfNotNull(ownInList) + allNodes,
        filter = nodeFilter,
        query = searchQuery,
        isFavorite = { session.isFavorite(it.num) },
    )
    // Порядок: обычный (избранные → слышимые → имя) или по расстоянию
    // (ноды без координат — в конце)
    val sortedNodes = if (sortNearby) {
        nodes.sortedWith { a, b ->
            val da = session.distanceKm(a.num)
            val db = session.distanceKm(b.num)
            when {
                da != null && db != null -> da.compareTo(db)
                da != null -> -1
                db != null -> 1
                else -> 0
            }
        }
    } else {
        nodes
    }
    // Меню действий над нодой (долгий тап) и подтверждение удаления
    var actionNode by remember { mutableStateOf<MeshNode?>(null) }
    var deleteNode by remember { mutableStateOf<MeshNode?>(null) }

    Column(Modifier.fillMaxSize()) {
        OutlinedTextField(
            value = searchQuery,
            onValueChange = { searchQuery = it },
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
            placeholder = { Text(stringResource(R.string.search_nodes_placeholder)) },
            singleLine = true,
        )
        // Быстрые фильтры списка нод (Material3 FilterChip; видны и для
        // пустого списка — чтобы можно было переключить фильтр обратно)
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 12.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            NodeFilter.entries.forEach { filter ->
                FilterChip(
                    selected = nodeFilter == filter,
                    onClick = { nodeFilter = filter },
                    label = { Text(stringResource(filter.labelRes), fontSize = 12.sp) },
                )
            }
            FilterChip(
                selected = sortNearby,
                onClick = { sortNearby = sortNearby.not() },
                // Компактное имя + maxLines=1: раньше «По расстоянию»
                // переносилось на две строки, и чип становился выше соседних
                // фильтров («Все» / «Избранные» / «Слышимые»)
                label = { Text(stringResource(R.string.node_list_sort_by_km), fontSize = 12.sp, maxLines = 1) },
            )
        }
        // Сводка «Слышу за час: X из Y» (порт сводки sidebar macOS)
        // Y — размер всей базы (как в macOS: сводка описывает mesh-сеть,
        // X — слышимые среди показанных). Своя нода не считается (она не
        // «слышимая нода mesh-сети», а наша рация — иначе X мог превышать Y)
        val recentCount = nodes.count { it.num != session.myNodeNum && it.isRecentlyHeard() }
        Surface(color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f)) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (session.refreshingNodes) {
                    // Индикация обновления базы узлов (порт строки «Идет
                    // обновление» sidebar macOS): крутящийся индикатор +
                    // надпись видны, пока рация присылает дамп node_info;
                    // по завершении — обычная сводка «Слышу за час»
                    CircularProgressIndicator(
                        Modifier.size(14.dp),
                        strokeWidth = 2.dp,
                        color = MaterialTheme.colorScheme.primary,
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        stringResource(R.string.node_list_refreshing),
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.secondary,
                    )
                } else {
                    Text(
                        stringResource(R.string.node_list_heard_summary, recentCount, allNodes.size),
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.secondary,
                    )
                }
                Spacer(Modifier.weight(1f))
                // Принудительный перезапрос базы узлов с рации (полный дамп
                // node_info; порт кнопки «Обновить список нод» из sidebar macOS)
                IconButton(
                    onClick = { session.refreshNodes() },
                    enabled = session.connected && !session.refreshingNodes,
                ) {
                    Icon(
                        Icons.Default.Refresh,
                        contentDescription = stringResource(R.string.node_list_refresh),
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
        if (nodes.isEmpty()) {
            Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                val filterLabel = stringResource(nodeFilter.labelRes)
                Text(
                    text = when {
                        nodeFilter != NodeFilter.All && searchQuery.isBlank() ->
                            stringResource(R.string.node_list_empty_filter, filterLabel)
                        nodeFilter != NodeFilter.All ->
                            stringResource(R.string.node_list_empty_filter_search, filterLabel, searchQuery)
                        searchQuery.isBlank() -> stringResource(R.string.search_nothing_found)
                        else -> stringResource(R.string.search_nothing_found_query, searchQuery)
                    },
                    color = MaterialTheme.colorScheme.secondary,
                )
            }
        } else {
            LazyColumn(Modifier.weight(1f)) {
                // Результаты глобального поиска сообщений (0.13.0 §4) —
                // над списком нод; тап открывает чат (нода/канал)
                if (messageHits.isNotEmpty()) {
                    item {
                        Text(
                            stringResource(R.string.search_messages_header, messageHits.size),
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.secondary,
                            modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                        )
                    }
                    items(messageHits) { hit ->
                        MessageHitRow(hit = hit, session = session) {
                            if (hit.convKey.startsWith("node:")) {
                                hit.convKey.removePrefix("node:").toUIntOrNull()
                                    ?.let(onOpenChat)
                            } else {
                                hit.convKey.removePrefix("chan:").toIntOrNull()
                                    ?.let(onOpenChannel)
                            }
                        }
                    }
                }
                items(sortedNodes, key = { it.num.toLong() }) { node ->
                    NodeRow(
                        node = node,
                        lastMessage = session.conversation(node.num).lastOrNull(),
                        unread = session.unreadCount("node:${node.num}"),
                        isFavorite = session.isFavorite(node.num),
                        isMuted = session.isMuted(node.num),
                        isIgnored = session.isIgnored(node.num),
                        note = session.nodeNote(node.num),
                        // Своей ноде расстояние не показываем (0 км до себя)
                        distance = if (node.num == session.myNodeNum) null
                            else session.distanceShortText(node.num),
                        onClick = { onOpenChat(node.num) },
                        onLongClick = { actionNode = node },
                    )
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                }
            }
        }
    }

    actionNode?.let { node ->
        NodeActionDialog(
            node = node,
            isFavorite = session.isFavorite(node.num),
            isMuted = session.isMuted(node.num),
            isIgnored = session.isIgnored(node.num),
            onDismiss = { actionNode = null },
            onFavorite = { session.toggleFavorite(node.num); actionNode = null },
            onMute = { session.toggleMuted(node.num); actionNode = null },
            onIgnore = { session.toggleIgnored(node.num); actionNode = null },
            onDelete = { actionNode = null; deleteNode = node },
        )
    }
    deleteNode?.let { node ->
        AlertDialog(
            onDismissRequest = { deleteNode = null },
            title = { Text(stringResource(R.string.node_delete_title)) },
            text = {
                Text(stringResource(R.string.node_delete_caption))
            },
            confirmButton = {
                TextButton(onClick = { session.removeNode(node.num); deleteNode = null }) {
                    Text(stringResource(R.string.common_delete), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { deleteNode = null }) { Text(stringResource(R.string.common_cancel)) }
            },
        )
    }
}

/** Меню действий над нодой (порт контекст-меня ConversationRow macOS) */
@Composable
private fun NodeActionDialog(
    node: MeshNode,
    isFavorite: Boolean,
    isMuted: Boolean,
    isIgnored: Boolean,
    onDismiss: () -> Unit,
    onFavorite: () -> Unit,
    onMute: () -> Unit,
    onIgnore: () -> Unit,
    onDelete: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(node.displayName, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        text = {
            Column {
                TextButton(onClick = onFavorite) {
                    Text(stringResource(
                        if (isFavorite) R.string.node_action_unfavorite else R.string.node_action_favorite,
                    ))
                }
                TextButton(onClick = onMute) {
                    Text(stringResource(
                        if (isMuted) R.string.node_action_unmute_notifications else R.string.node_action_mute_notifications,
                    ))
                }
                TextButton(onClick = onIgnore) {
                    Text(stringResource(
                        if (isIgnored) R.string.node_action_unignore else R.string.node_action_ignore,
                    ))
                }
                TextButton(onClick = onDelete) {
                    Text(stringResource(R.string.node_action_delete), color = MaterialTheme.colorScheme.error)
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_close)) }
        },
    )
}

@Composable
@OptIn(ExperimentalFoundationApi::class)
private fun NodeRow(
    node: MeshNode,
    lastMessage: ChatMessage?,
    unread: Int,
    isFavorite: Boolean,
    isMuted: Boolean,
    isIgnored: Boolean,
    note: String? = null,
    distance: String? = null,
    onClick: () -> Unit,
    onLongClick: () -> Unit,
) {
    Row(
        Modifier
            .fillMaxWidth()
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
            .alpha(if (isIgnored) 0.55f else 1f)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        // Индикатор «в эфире» (порт зелёной точки macOS ConversationRow).
        // Порядок модификаторов важен: padding СНАРУЖИ, size ВНУТРИ — иначе
        // отступ вычитался бы из 9dp-блока и точка схлопалась бы в 1-2px
        Surface(
            shape = CircleShape,
            color = if (node.isRecentlyHeard()) Color(0xFF4CAF50) else Color.Transparent,
            modifier = Modifier.padding(end = 8.dp).size(9.dp),
        ) {}
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    node.displayName,
                    fontWeight = if (unread > 0) FontWeight.SemiBold else FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                // Локальная заметка ноды («чья это нода» в большой сети;
                // порт ConversationRow macOS)
                if (!note.isNullOrEmpty()) {
                    Text(
                        "«$note»",
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.secondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
                // Маркеры: избранное / mute / игнор (порт ConversationRow macOS)
                if (isFavorite) Text("⭐", fontSize = 11.sp)
                if (isMuted) Text("🔕", fontSize = 11.sp)
                if (isIgnored) Text("🚫", fontSize = 11.sp)
                if (node.hopsAway != null) {
                    Text(
                        "  " + LocalContext.current.resources.getQuantityString(
                            R.plurals.common_hops, node.hopsAway!!.toInt(), node.hopsAway!!.toInt(),
                        ),
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.outline,
                    )
                }
                // 📍 только при реальной геопозиции ((0,0) = GPS без фикса)
                if (node.hasValidPosition) {
                    Text("  📍", fontSize = 11.sp)
                }
                // Географическое расстояние до ноды (haversine; порт
                // ConversationRow macOS)
                if (distance != null) {
                    Text(" $distance", fontSize = 11.sp, color = MaterialTheme.colorScheme.outline)
                }
            }
            if (lastMessage != null) {
                Text(
                    lastMessage.text,
                    fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.secondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            } else {
                Text(
                    stringResource(R.string.node_list_no_messages),
                    fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.outline,
                )
            }
        }
        Column(
            horizontalAlignment = Alignment.End,
            modifier = Modifier.padding(start = 8.dp),
        ) {
            // Бейдж непрочитанных (порт UnreadBadge macOS)
            if (unread > 0) {
                Surface(
                    shape = CircleShape,
                    color = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.padding(bottom = 2.dp),
                ) {
                    Text(
                        if (unread > 99) "99+" else "$unread",
                        color = Color.White,
                        fontSize = 10.sp,
                        modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
                    )
                }
            }
            lastMessage?.let {
                Text(
                    timeFormat.format(it.date),
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.outline,
                )
            }
        }
    }
}

// ---- Экран каналов ----

@Composable
fun ChannelsScreen(version: Int, onOpenChat: (Int) -> Unit) {
    MeshtasticService.uiTick.value // подписка на тик в своём scope (см. NodesScreen)
    val service = MeshtasticService.instance ?: run {
        NotReadyPlaceholder()
        return
    }
    val session = service.session
    // Как visibleChannels в macOS (ContentView.swift): из конфигурации —
    // только включённые каналы (прошивка шлёт 8 слотов, пустые приходят
    // с role=disabled и дефолтными именами «channel N» — они не показываются);
    // + каналы-заглушки для истории, которой нет в конфигурации вообще
    val allConfigChannels = session.channelsSnapshot()
    val configChannels = allConfigChannels.filter { it.roleRaw != 0 }
    val historyOnly = session.channelsWithHistory().filter { idx ->
        allConfigChannels.none { it.index == idx }
    }
    val channels = (configChannels + historyOnly.map { idx ->
        ChannelInfo(
            index = idx,
            name = stringResource(R.string.channel_fallback_name, idx),
            uplinkEnabled = false,
            roleRaw = 2,
            pskSize = 0,
            psk = ByteArray(0),
        )
    }).sortedBy { it.index }
    var showCreate by remember { mutableStateOf(false) }
    var editingChannel by remember { mutableStateOf<ChannelInfo?>(null) }
    // Поиск каналов по имени (порт .searchable sidebar macOS)
    var searchQuery by remember { mutableStateOf("") }
    val filteredChannels = if (searchQuery.isBlank()) channels else {
        val q = searchQuery.trim().lowercase()
        channels.filter { it.name.lowercase().contains(q) }
    }

    Column(Modifier.fillMaxSize()) {
        OutlinedTextField(
            value = searchQuery,
            onValueChange = { searchQuery = it },
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
            placeholder = { Text(stringResource(R.string.search_channels_placeholder)) },
            singleLine = true,
        )
        if (channels.isEmpty()) {
            EmptyPlaceholder(stringResource(R.string.channels_empty))
        } else if (filteredChannels.isEmpty()) {
            Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                Text(
                    stringResource(R.string.search_nothing_found_query, searchQuery),
                    color = MaterialTheme.colorScheme.secondary,
                )
            }
        } else {
            LazyColumn(Modifier.weight(1f)) {
                items(filteredChannels, key = { it.index.toLong() }) { channel ->
                    ChannelRow(
                        name = channel.name,
                        roleLabel = when (channel.roleRaw) {
                            0 -> stringResource(R.string.channel_role_disabled_label)
                            1 -> stringResource(R.string.channel_role_primary_label)
                            else -> "secondary"
                        },
                        lastMessage = session.channelConversation(channel.index).lastOrNull(),
                        unread = session.unreadCount("chan:${channel.index}"),
                        muted = session.isChannelMuted(channel.index),
                        onToggleMute = { session.toggleChannelMuted(channel.index) },
                        onClick = { if (channel.roleRaw != 0) onOpenChat(channel.index) },
                        // Долгий тап — редактирование канала (порт macOS
                        // ChannelEditorView через pencil в GroupChatView)
                        onLongClick = { editingChannel = channel },
                    )
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                }
            }
        }
        Button(
            onClick = { showCreate = true },
            modifier = Modifier.fillMaxWidth().padding(12.dp),
        ) {
            Text(stringResource(R.string.channel_create))
        }
    }

    if (showCreate) {
        ChannelEditorDialog(
            initial = null, // создание
            onDismiss = { showCreate = false },
            onSave = { name, psk, _ ->
                session.createChannel(name, psk)
                showCreate = false
            },
        )
    }
    editingChannel?.let { channel ->
        ChannelEditorDialog(
            initial = channel,
            onDismiss = { editingChannel = null },
            onSave = { name, psk, role ->
                session.setChannel(channel.index, name, psk, role)
                editingChannel = null
            },
        )
    }
}

@Composable
@OptIn(ExperimentalFoundationApi::class)
private fun ChannelRow(
    name: String,
    roleLabel: String,
    lastMessage: ChatMessage?,
    unread: Int,
    muted: Boolean,
    onToggleMute: () -> Unit,
    onClick: () -> Unit,
    onLongClick: () -> Unit,
) {
    Row(
        Modifier
            .fillMaxWidth()
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(name, fontWeight = if (unread > 0) FontWeight.SemiBold else FontWeight.Medium)
            Text(
                lastMessage?.text ?: "—",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.secondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        // Mute канала: локальная настройка (порт контекст-меню ChannelRow
        // macOS); сообщения остаются в истории и непрочитанных. Долгий тап —
        // редактирование канала
        IconButton(onClick = onToggleMute) {
            Text(if (muted) "🔕" else "🔔", fontSize = 14.sp)
        }
        Column(horizontalAlignment = Alignment.End) {
            // Бейдж непрочитанных (порт UnreadBadge macOS)
            if (unread > 0) {
                Surface(
                    shape = CircleShape,
                    color = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.padding(bottom = 2.dp),
                ) {
                    Text(
                        if (unread > 99) "99+" else "$unread",
                        color = Color.White,
                        fontSize = 10.sp,
                        modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp),
                    )
                }
            }
            Text(
                roleLabel,
                fontSize = 11.sp,
                color = MaterialTheme.colorScheme.outline,
            )
            // Время последнего сообщения (порт ChannelRow macOS)
            lastMessage?.let {
                Text(
                    timeFormat.format(it.date),
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.outline,
                )
            }
        }
    }
}

@Composable
private fun ChannelEditorDialog(
    initial: ChannelInfo?, // null — создание канала
    onDismiss: () -> Unit,
    onSave: (name: String, psk: ByteArray, role: ChannelRole) -> Unit,
) {
    val isEdit = initial != null
    val context = LocalContext.current
    var name by remember {
        mutableStateOf(initial?.name?.takeIf { it != "channel ${initial.index}" }.orEmpty())
    }
    var pskText by remember {
        mutableStateOf(
            initial?.psk?.takeIf { it.isNotEmpty() }
                ?.let { android.util.Base64.encodeToString(it, android.util.Base64.NO_WRAP) }
                .orEmpty()
        )
    }
    // PSK маскирован по умолчанию (ROADMAP 1.5): ключ не виден на экране
    // (защита от подглядывания); «глаз» — разовый показ для проверки/копирования.
    var showPsk by remember { mutableStateOf(false) }
    var role by remember {
        mutableStateOf(
            initial?.let { info -> ChannelRole.entries.firstOrNull { it.raw == info.roleRaw } }
                ?: ChannelRole.Secondary
        )
    }
    var error by remember { mutableStateOf<String?>(null) }
    var warning by remember { mutableStateOf<String?>(null) }
    // Тип ключа (порт keyKindText macOS)
    val keyHint = if (isEdit && initial != null) {
        when {
            initial.pskSize == 0 -> stringResource(R.string.channel_editor_key_none)
            initial.pskSize == 1 -> stringResource(R.string.channel_editor_key_default)
            else -> stringResource(R.string.channel_editor_key_custom, initial.pskSize)
        }
    } else null
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                if (isEdit) stringResource(R.string.channel_editor_edit_title, initial?.name.orEmpty())
                else stringResource(R.string.channel_editor_new_title),
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text(stringResource(R.string.channel_editor_name_label)) },
                    singleLine = true,
                )
                OutlinedTextField(
                    value = pskText,
                    onValueChange = { pskText = it },
                    label = {
                        Text(
                            stringResource(
                                if (isEdit) R.string.channel_editor_psk_label
                                else R.string.channel_editor_psk_label_create,
                            )
                        )
                    },
                    singleLine = true,
                    visualTransformation = if (showPsk) {
                        VisualTransformation.None
                    } else {
                        PasswordVisualTransformation()
                    },
                    trailingIcon = {
                        IconButton(onClick = { showPsk = !showPsk }) {
                            Text(
                                stringResource(
                                    if (showPsk) R.string.channel_editor_psk_hide
                                    else R.string.channel_editor_psk_show,
                                ),
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.primary,
                                maxLines = 1,
                                softWrap = false,
                            )
                        }
                    },
                )
                keyHint?.let {
                    Text(it, fontSize = 12.sp, color = MaterialTheme.colorScheme.secondary)
                }
                // PSK-аудит (0.13.0 §1): предупреждение о публичном/слабом
                // ключе канала (порт ChannelEditorView macOS)
                if (isEdit) {
                    initial?.pskWarning()?.let { w ->
                        Text("⚠️ $w", fontSize = 12.sp,
                             color = MaterialTheme.colorScheme.error)
                    }
                }
                if (isEdit) {
                    // Роль редактируется (в режиме создания канал всегда
                    // secondary — порт disabled-пикера macOS); выбранная
                    // роль — залитая кнопка (как режимы Bluetooth ниже)
                    Text(stringResource(R.string.channel_editor_role), fontSize = 12.sp, color = MaterialTheme.colorScheme.secondary)
                    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        ChannelRole.entries.forEach { r ->
                            val label = when (r) {
                                ChannelRole.Disabled -> stringResource(R.string.channel_editor_role_disabled)
                                ChannelRole.Primary -> "Primary"
                                ChannelRole.Secondary -> "Secondary"
                            }
                            if (role == r) {
                                Button(
                                    onClick = { role = r },
                                    modifier = Modifier.weight(1f),
                                    // Компактные отступы + одна строка: на
                                    // узком диалоге «Secondary»/«Отключён»
                                    // не переносятся (ручной тест 25.12)
                                    contentPadding = PaddingValues(
                                        horizontal = 8.dp, vertical = 6.dp),
                                ) {
                                    Text(label, fontSize = 12.sp, maxLines = 1,
                                         softWrap = false,
                                         overflow = TextOverflow.Ellipsis)
                                }
                            } else {
                                OutlinedButton(
                                    onClick = { role = r },
                                    modifier = Modifier.weight(1f),
                                    contentPadding = PaddingValues(
                                        horizontal = 8.dp, vertical = 6.dp),
                                ) {
                                    Text(label, fontSize = 12.sp, maxLines = 1,
                                         softWrap = false,
                                         overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    }
                }
                error?.let {
                    Text(it, fontSize = 12.sp, color = MaterialTheme.colorScheme.error)
                }
                warning?.let {
                    Text(it, fontSize = 12.sp, color = Color(0xFFE65100))
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val trimmed = name.trim()
                    if (trimmed.isEmpty()) {
                        error = context.getString(R.string.channel_editor_error_name)
                        return@TextButton
                    }
                    val psk = parsePsk(pskText)
                    if (psk == null) {
                        error = context.getString(R.string.channel_editor_error_psk)
                        return@TextButton
                    }
                    if (psk.isNotEmpty() && psk.size !in setOf(1, 16, 32)) {
                        // Нестандартный размер — сохраняем, но предупреждаем
                        // (порт ChannelEditorView macOS)
                        warning = context.getString(R.string.channel_editor_warning_psk_size, psk.size)
                    }
                    onSave(trimmed, psk, role)
                },
            ) {
                Text(stringResource(if (isEdit) R.string.common_save else R.string.channel_editor_create))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_cancel)) }
        },
    )
}

/**
 * Разбор PSK (порт ChannelEditorView macOS): base64 → hex (с необязательным
 * префиксом 0x) → null (ошибка). Пустая строка = default-ключ (пустой PSK).
 */
private fun parsePsk(text: String): ByteArray? {
    val t = text.trim()
    if (t.isEmpty()) return ByteArray(0)
    if (t.startsWith("0x") || t.startsWith("0X")) {
        return runCatching { hexToBytes(t.substring(2)) }.getOrNull()
    }
    // base64 — первым (порядок как в macOS-версии)
    val fromBase64 = runCatching {
        android.util.Base64.decode(t, android.util.Base64.DEFAULT)
    }.getOrNull()
    if (fromBase64 != null && fromBase64.isNotEmpty()) return fromBase64
    // hex без префикса
    val clean = t.replace(" ", "")
    if (clean.matches(Regex("[0-9a-fA-F]+")) && clean.length % 2 == 0) {
        return runCatching { hexToBytes(clean) }.getOrNull()
    }
    return null
}

internal fun hexToBytes(hex: String): ByteArray {
    val clean = hex.replace(" ", "")
    require(clean.length % 2 == 0) { "нечётная hex-строка" }
    return ByteArray(clean.length / 2) { i ->
        ((Character.digit(clean[2 * i], 16) shl 4) + Character.digit(clean[2 * i + 1], 16)).toByte()
    }
}

/// Быстрый («жёсткий») фильтр списка нод (порт NodeFilter macOS) —
/// комбинируется с поиском по строке
internal enum class NodeFilter(@StringRes val labelRes: Int) {
    All(R.string.node_list_filter_all),
    Favorite(R.string.node_list_filter_favorite),
    Heard(R.string.node_list_filter_heard),
}

/// Фильтрация списка нод: пресет (все / избранное / слышимые за час) +
/// поисковая строка (имя / сокращение / user ID / !hex / номер / модель
/// железа / роль — «tbeam», «heltec», «router»…). Чистая функция —
/// покрыта юнит-тестами. Регрессия, от которой страхует тест: пресет
/// обязан применяться и при пустой строке поиска.
internal fun filterNodesForList(
    nodes: List<MeshNode>,
    filter: NodeFilter,
    query: String,
    isFavorite: (MeshNode) -> Boolean,
): List<MeshNode> {
    val preset = when (filter) {
        NodeFilter.All -> nodes
        NodeFilter.Favorite -> nodes.filter(isFavorite)
        NodeFilter.Heard -> nodes.filter { it.isRecentlyHeard() }
    }
    val q = query.trim().lowercase()
    if (q.isEmpty()) return preset
    return preset.filter { node ->
        node.displayName.lowercase().contains(q) ||
            node.shortName.lowercase().contains(q) ||
            node.userID.lowercase().contains(q) ||
            ("!" + "%08x".format(node.num.toLong())).contains(q) ||
            node.num.toString().contains(q) ||
            node.hwModelText?.lowercase()?.contains(q) == true ||
            node.roleText?.lowercase()?.contains(q) == true
    }
}

/**
 * Строка результата глобального поиска сообщений (0.13.0 §4; порт секции
 * «Сообщения» SidebarView macOS): заголовок чата (имя ноды/канала или !hex)
 * + сниппет сообщения; тап открывает чат.
 */
@Composable
private fun MessageHitRow(hit: ChatStore.SearchHit, session: MeshSession, onOpen: () -> Unit) {
    val title = if (hit.convKey.startsWith("node:")) {
        val num = hit.convKey.removePrefix("node:").toUIntOrNull() ?: 0u
        session.node(num)?.displayName ?: "!%08x".format(num.toLong())
    } else {
        val idx = hit.convKey.removePrefix("chan:").toIntOrNull() ?: 0
        session.channelsSnapshot().firstOrNull { it.index == idx }?.name
            ?: stringResource(R.string.channel_fallback_name, idx)
    }
    Column(
        Modifier
            .fillMaxWidth()
            .clickable(onClick = onOpen)
            .padding(horizontal = 16.dp, vertical = 6.dp),
    ) {
        Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium)
        Text(
            hit.snippet,
            fontSize = 12.sp,
            color = MaterialTheme.colorScheme.secondary,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
