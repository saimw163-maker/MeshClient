package org.meshtastic.meshclient.ui

import androidx.annotation.StringRes
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Face
import androidx.compose.material.icons.filled.List
import androidx.compose.material.icons.filled.Place
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import kotlinx.coroutines.delay
import androidx.compose.ui.Alignment
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.meshtastic.meshclient.BuildConfig
import org.meshtastic.meshclient.Diagnostics
import org.meshtastic.meshclient.MeshtasticService
import org.meshtastic.meshclient.R

/** Экраны-чаты (стек поверх вкладок) */
private sealed class ChatScreen {
    data class Personal(val nodeNum: UInt) : ChatScreen()
    data class Group(val channelIndex: Int) : ChatScreen()
}

private enum class Tab(@StringRes val labelRes: Int) {
    Nodes(R.string.nav_nodes), Channels(R.string.nav_channels),
    Map(R.string.nav_map), Settings(R.string.nav_settings),
}

/**
 * Корневой экран: нижняя навигация (Узлы/Каналы/Карта/Настройки) +
 * стек чатов поверх вкладок (как sidebar→деталь в macOS-версии).
 */
@OptIn(ExperimentalMaterial3Api::class) // TopAppBar в шапке вкладок
@Composable
fun MeshClientApp() {
    // Мост состояния: тик сервиса — Compose snapshot state (MeshtasticService.uiTick),
    // ЧИТАЕТСЯ напрямую в теле MeshClientApp: чтение регистрируется в scope именно
    // этого композиable, поэтому любой бамп тика (poll 1с / изменения сессии /
    // результаты скана) гарантированно перерисовывает его и все экраны
    // (version — параметр экранов).
    val version = MeshtasticService.uiTick.value

    // Диагностика: корневой экран жив и перерисовывается (каждый 5-й тик)
    LaunchedEffect(version) {
        if (version % 5 == 0) Diagnostics.log("app: version=$version")
    }

    var tab by remember { mutableStateOf(Tab.Nodes) }
    var chatStack by remember { mutableStateOf(listOf<ChatScreen>()) }
    // Фокус-нода карты («На карте» из панели информации о ноде)
    var mapFocusNodeNum by remember { mutableStateOf<UInt?>(null) }
    // Точка геопозиции карты (тап по пузырю сообщения POSITION_APP в чате):
    // карта центрируется на ней и рисует маркер «Геопозиция»; фокус-нода
    // при этом сбрасывается
    var mapFocusPoint by remember { mutableStateOf<Pair<Double, Double>?>(null) }

    // Системная кнопка «назад»: сначала закрыть верхний чат (переход на
    // предыдущий экран — вкладку под чатом), на корневом экране — выход
    // двойным нажатием с всплывающим сообщением (стандартный паттерн
    // Android). BackHandler регистрируется ДО ранних return — работает и
    // при открытом чате, и на экране загрузки сервиса.
    val activityContext = LocalContext.current
    var lastBackAt by remember { mutableStateOf(0L) }
    BackHandler {
        if (chatStack.isNotEmpty()) {
            chatStack = chatStack.dropLast(1)
        } else {
            val now = System.currentTimeMillis()
            if (now - lastBackAt < 2_000) {
                // Второе нажатие за 2 секунды — выход из приложения
                activityContext.findActivity()?.finish()
            } else {
                lastBackAt = now
                Toast.makeText(
                    activityContext,
                    activityContext.getString(R.string.nav_exit_hint),
                    Toast.LENGTH_SHORT,
                ).show()
            }
        }
    }

    // Открытый чат — поверх навигации
    val currentChat = chatStack.lastOrNull()
    if (currentChat != null) {
        when (currentChat) {
            is ChatScreen.Personal -> PersonalChatScreen(
                currentChat.nodeNum, version,
                onShowOnMap = { num ->
                    chatStack = emptyList()
                    mapFocusNodeNum = num
                    mapFocusPoint = null
                    tab = Tab.Map
                },
                onShowPointOnMap = { lat, lon ->
                    chatStack = emptyList()
                    mapFocusNodeNum = null
                    mapFocusPoint = lat to lon
                    tab = Tab.Map
                },
            ) {
                chatStack = chatStack.dropLast(1)
            }
            is ChatScreen.Group -> GroupChatScreen(
                currentChat.channelIndex, version,
                onShowPointOnMap = { lat, lon ->
                    chatStack = emptyList()
                    mapFocusNodeNum = null
                    mapFocusPoint = lat to lon
                    tab = Tab.Map
                },
            ) {
                chatStack = chatStack.dropLast(1)
            }
        }
        return
    }

    // Сервис ещё поднимается
    if (MeshtasticService.instance == null) {
        // 0.15.1: разрешения не выданы — сервис не стартует (гейт Android
        // 14+): объясняем и даём путь восстановления (находка 29.12,
        // Samsung M55 / Android 16 — бесконечный экран загрузки без
        // подсказки). Выдача из системных настроек → возврат в приложение
        // → onResume запускает сервис (гейт MainActivity).
        val context = LocalContext.current
        val permsDenied = !org.meshtastic.meshclient.blePermissionsGranted(context)
        // Локальная анимация точек: живой экран загрузки, пока сервис стартует
        // (не зависит от тика сервиса — его poll ещё не запущен).
        var dots by remember { mutableStateOf(1) }
        LaunchedEffect(Unit) {
            while (MeshtasticService.instance == null) {
                delay(500)
                dots = (dots % 3) + 1
            }
        }
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
                modifier = Modifier.padding(horizontal = 32.dp),
            ) {
                if (permsDenied) {
                    Text(
                        stringResource(R.string.nav_ble_permissions_title),
                        color = MaterialTheme.colorScheme.onSurface,
                        fontWeight = FontWeight.Medium,
                        textAlign = TextAlign.Center,
                    )
                    Spacer(Modifier.height(8.dp))
                    Text(
                        stringResource(R.string.nav_ble_permissions_caption),
                        color = MaterialTheme.colorScheme.secondary,
                        fontSize = 13.sp,
                        textAlign = TextAlign.Center,
                    )
                    Spacer(Modifier.height(16.dp))
                    Button(onClick = { org.meshtastic.meshclient.openAppSettings(context) }) {
                        Text(stringResource(R.string.nav_open_settings))
                    }
                } else {
                    CircularProgressIndicator()
                    Spacer(Modifier.height(12.dp))
                    Text(
                        stringResource(R.string.nav_ble_starting) + ".".repeat(dots),
                        color = androidx.compose.material3.MaterialTheme.colorScheme.secondary,
                    )
                }
            }
        }
        return
    }

    // Имя владельца своей ноды для шапки вкладок — вычисляется в теле
    // (пересобирается каждый тик через uiTick в начале MeshClientApp) и
    // ПЕРЕХВАТЫВАЕТ topBar-lambda: при изменении имени экземпляр lambda
    // становится новым, и Compose (strong skipping) гарантированно
    // перекомпоновывает шапку. Чтение session только внутри lambda давало
    // singleton-lambda без подписок — имя не появлялось после подключения.
    val session = MeshtasticService.instance?.session
    // Имя рации показывается всегда, если своя нода известна (раньше —
    // только при подключении); при потере связи — КРАСНЫМ (индикатор
    // состояния, запрос 28.12). Скрывается только пока своя нода не
    // известна (первое подключение). Данные имени берутся из сессии —
    // при обрыве сессия ноды НЕ очищает (чистятся только при новом
    // подключении — состояние другой рации не наследуем).
    val ownerName = session?.let { s ->
        val my = s.node(s.myNodeNum)
        my?.longName?.takeIf { it.isNotBlank() }
            ?: my?.shortName?.takeIf { it.isNotBlank() }
    }
    val ownerConnected = session?.connected == true

    Scaffold(
        // Шапка вкладок: «MeshClient» + имя рации своей ноды справа (тот же
        // источник, что у секции «Имя владельца (set_owner)» в настройках —
        // база узлов); при потере связи — красным. Системный ActionBar
        // скрыт (NoActionBar-тема) — у чатов своя шапка с именем ноды.
        topBar = {
            TopAppBar(
                // «MeshClient <версия>» — постоянно (паритет заголовка окна
                // macOS, видимого на любом экране); за ней — раздел, где
                // находишься (0.15.0 UI: версия + навигация в одном заголовке)
                title = { Text("MeshClient ${BuildConfig.VERSION_NAME} · ${stringResource(tab.labelRes)}") },
                actions = {
                    ownerName?.let { name ->
                        // Заголовок «MeshClient» рендерится стилем titleTextStyle
                        // самого TopAppBar (по умолчанию titleLarge — провайдер
                        // LocalTextStyle вокруг title-слота). Слот actions этот
                        // провайдер не получает, поэтому обычному Text здесь
                        // шрифт мельче — задаём тот же titleLarge, чтобы шрифт
                        // имени совпадал с заголовком
                        Text(
                            name,
                            style = MaterialTheme.typography.titleLarge,
                            // При подключении цвет не задаём (наследование как
                            // раньше); при обрыве связи — красный (error)
                            color = if (ownerConnected) Color.Unspecified
                            else MaterialTheme.colorScheme.error,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.padding(end = 16.dp).widthIn(max = 160.dp),
                        )
                    }
                },
            )
        },
        bottomBar = {
            NavigationBar {
                NavigationBarItem(
                    selected = tab == Tab.Nodes,
                    onClick = { tab = Tab.Nodes },
                    icon = { Icon(Icons.Default.Face, stringResource(R.string.nav_nodes)) },
                    label = { Text(stringResource(Tab.Nodes.labelRes)) },
                )
                NavigationBarItem(
                    selected = tab == Tab.Channels,
                    onClick = { tab = Tab.Channels },
                    icon = { Icon(Icons.Default.List, stringResource(R.string.nav_channels)) },
                    label = { Text(stringResource(Tab.Channels.labelRes)) },
                )
                NavigationBarItem(
                    selected = tab == Tab.Map,
                    onClick = { tab = Tab.Map },
                    icon = { Icon(Icons.Default.Place, stringResource(R.string.nav_map)) },
                    label = { Text(stringResource(Tab.Map.labelRes)) },
                )
                NavigationBarItem(
                    selected = tab == Tab.Settings,
                    onClick = { tab = Tab.Settings },
                    icon = { Icon(Icons.Default.Settings, stringResource(R.string.nav_settings)) },
                    label = { Text(stringResource(Tab.Settings.labelRes)) },
                )
            }
        },
    ) { padding ->
        Box(Modifier.padding(padding).fillMaxSize()) {
            when (tab) {
                Tab.Nodes -> NodesScreen(
                    version = version,
                    onOpenChat = { nodeNum ->
                        chatStack = chatStack + ChatScreen.Personal(nodeNum)
                    },
                    // Глобальный поиск сообщений (0.13.0 §4): hit канала
                    // открывает групповой чат (как вкладка «Каналы»)
                    onOpenChannel = { channelIndex ->
                        chatStack = chatStack + ChatScreen.Group(channelIndex)
                    },
                )
                Tab.Channels -> ChannelsScreen(version) { channelIndex ->
                    chatStack = chatStack + ChatScreen.Group(channelIndex)
                }
                Tab.Map -> MapScreen(version, mapFocusNodeNum, mapFocusPoint) { nodeNum ->
                    // Тап по маркеру: подсветить ноду красным + открыть чат
                    // (паритет с macOS: тап по аннотации → mapFocusNodeNum
                    // + selection .node)
                    mapFocusNodeNum = nodeNum
                    mapFocusPoint = null
                    chatStack = chatStack + ChatScreen.Personal(nodeNum)
                }
                Tab.Settings -> SettingsScreen(version)
            }
        }
    }
}

/** Activity из любого Context (в т.ч. обёрток) — для выхода по двойному «назад» */
private fun Context.findActivity(): Activity? {
    var ctx = this
    while (ctx is ContextWrapper) {
        if (ctx is Activity) return ctx
        ctx = ctx.baseContext
    }
    return null
}
