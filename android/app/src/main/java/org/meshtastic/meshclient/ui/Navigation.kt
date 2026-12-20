package org.meshtastic.meshclient.ui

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
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Face
import androidx.compose.material.icons.filled.List
import androidx.compose.material.icons.filled.Place
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import kotlinx.coroutines.delay
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import org.meshtastic.meshclient.Diagnostics
import org.meshtastic.meshclient.MeshtasticService

/** Экраны-чаты (стек поверх вкладок) */
private sealed class ChatScreen {
    data class Personal(val nodeNum: UInt) : ChatScreen()
    data class Group(val channelIndex: Int) : ChatScreen()
}

private enum class Tab { Nodes, Channels, Map, Settings }

/**
 * Корневой экран: нижняя навигация (Узлы/Каналы/Карта/Настройки) +
 * стек чатов поверх вкладок (как sidebar→деталь в macOS-версии).
 */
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
                    "Для выхода из программы нажмите кнопку «назад» ещё раз",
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
            ) {
                CircularProgressIndicator()
                Spacer(Modifier.height(12.dp))
                Text(
                    "Запуск BLE-сервиса${".".repeat(dots)}",
                    color = androidx.compose.material3.MaterialTheme.colorScheme.secondary,
                )
            }
        }
        return
    }

    Scaffold(
        bottomBar = {
            NavigationBar {
                NavigationBarItem(
                    selected = tab == Tab.Nodes,
                    onClick = { tab = Tab.Nodes },
                    icon = { Icon(Icons.Default.Face, "Узлы") },
                    label = { Text("Узлы") },
                )
                NavigationBarItem(
                    selected = tab == Tab.Channels,
                    onClick = { tab = Tab.Channels },
                    icon = { Icon(Icons.Default.List, "Каналы") },
                    label = { Text("Каналы") },
                )
                NavigationBarItem(
                    selected = tab == Tab.Map,
                    onClick = { tab = Tab.Map },
                    icon = { Icon(Icons.Default.Place, "Карта") },
                    label = { Text("Карта") },
                )
                NavigationBarItem(
                    selected = tab == Tab.Settings,
                    onClick = { tab = Tab.Settings },
                    icon = { Icon(Icons.Default.Settings, "Настройки") },
                    label = { Text("Настройки") },
                )
            }
        },
    ) { padding ->
        Box(Modifier.padding(padding).fillMaxSize()) {
            when (tab) {
                Tab.Nodes -> NodesScreen(version) { nodeNum ->
                    chatStack = chatStack + ChatScreen.Personal(nodeNum)
                }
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
