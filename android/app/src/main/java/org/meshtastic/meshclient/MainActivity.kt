package org.meshtastic.meshclient

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.io.File

/**
 * Debug-консоль этапа 4: подключение к рации, загрузка базы узлов,
 * отправка broadcast-сообщения, лог событий.
 *
 * Полноценный UI (чаты, каналы, настройки, карта) — этап 6 (Compose).
 */
class MainActivity : Activity() {

    private lateinit var ble: MeshtasticBle
    private lateinit var session: MeshSession
    private lateinit var statusView: TextView
    private lateinit var devicesLayout: LinearLayout
    private lateinit var nodesView: TextView
    private lateinit var logView: TextView
    private lateinit var messageInput: EditText
    private val logLines = ArrayDeque<String>()

    @SuppressLint("MissingPermission")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Diagnostics.init(this)

        ble = MeshtasticBle(this)
        val store = ChatStore(File(filesDir, "chats.json"))
        session = MeshSession(
            transport = MeshSession.Transport { data -> ble.send(data) },
            store = store,
        )
        wireCallbacks()
        setContentView(buildUi())
        requestNeededPermissions()

        Diagnostics.addListener { line ->
            runOnUiThread { appendLog(line) }
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        Diagnostics.log("MainActivity: onDestroy")
        ble.dispose()
    }

    @SuppressLint("MissingPermission")
    private fun wireCallbacks() {
        ble.onDiscovered = { devices ->
            runOnUiThread { renderDevices(devices) }
        }
        ble.onStateChanged = { state ->
            runOnUiThread { refreshStatus("BLE: $state") }
        }
        ble.onConnectionChanged = { connected ->
            session.handleConnectionChanged(connected)
            runOnUiThread { refreshStatus() }
        }
        ble.onFromRadioData = { data ->
            // Колбэки уже на main-потоке (MeshtasticBle постит на main)
            session.handleFromRadioBytes(data)
            refreshStatus()
        }
        ble.onError = { message ->
            runOnUiThread {
                statusView.text = message
                appendLog("ERROR: $message")
            }
        }
    }

    // MARK: UI (программная верстка — без зависимостей, этап 6 заменит на Compose)

    private fun buildUi(): View {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(32, 48, 32, 24)
        }

        statusView = TextView(this).apply {
            textSize = 15f
            setPadding(0, 0, 0, 16)
            text = "Bluetooth не инициализирован"
        }
        root.addView(statusView)

        val scanButton = Button(this).apply {
            text = "Сканировать рации"
            setOnClickListener { ble.startScanning() }
        }
        root.addView(scanButton)

        devicesLayout = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        root.addView(devicesLayout)

        nodesView = TextView(this).apply {
            textSize = 13f
            setPadding(0, 16, 0, 16)
        }
        root.addView(nodesView)

        val messageRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        messageInput = EditText(this).apply {
            hint = "Сообщение в канал…"
            textSize = 14f
        }
        val sendButton = Button(this).apply {
            text = "Отправить"
            setOnClickListener {
                val text = messageInput.text.toString()
                if (text.isNotBlank()) {
                    val channel = session.channelsSnapshot()
                        .firstOrNull { it.isPrimary && !it.isDisabled }?.index ?: 0
                    session.sendText(channel, text)
                    messageInput.setText("")
                    refreshStatus()
                }
            }
        }
        messageRow.addView(messageInput, LinearLayout.LayoutParams(0, -2, 1f))
        messageRow.addView(sendButton)
        root.addView(messageRow)

        val scroll = ScrollView(this)
        val scrollContent = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        // Переносим всё в скролл (status — первым)
        root.removeAllViews()
        root.addView(statusView)
        root.addView(scanButton)
        scrollContent.addView(devicesLayout)
        scrollContent.addView(nodesView)
        scrollContent.addView(messageRow)
        logView = TextView(this).apply {
            textSize = 10f
            typeface = Typeface.MONOSPACE
            setPadding(0, 16, 0, 0)
            setTextIsSelectable(false)
        }
        scrollContent.addView(logView)
        scroll.addView(scrollContent)
        root.addView(scroll)
        return root
    }

    private fun renderDevices(devices: List<DiscoveredDevice>) {
        devicesLayout.removeAllViews()
        for (device in devices) {
            val button = Button(this).apply {
                text = "${device.name}  (${device.rssi} dBm)"
                textSize = 13f
                setOnClickListener {
                    Diagnostics.log("UI: connect ${device.name}")
                    ble.connect(device)
                    refreshStatus("Подключение к ${device.name}…")
                }
            }
            devicesLayout.addView(button)
        }
        if (devices.isEmpty()) {
            devicesLayout.addView(TextView(this).apply {
                text = "Устройства не найдены"
                textSize = 13f
            })
        }
    }

    private fun refreshStatus(extra: String? = null) {
        val nodes = session.nodesSnapshot()
        val recent = nodes.count { it.isRecentlyHeard() }
        statusView.text = buildString {
            if (extra != null) appendLine(extra)
            appendLine("Подключено: ${session.connected} · конфиг: ${if (session.configReady) "загружен" else "…"}")
            appendLine("Моя нода: ${session.myNodeNum} · прошивка: ${session.firmwareVersion ?: "—"}")
            appendLine("Узлы: ${nodes.size} · в эфире: $recent · каналы: ${session.channelsSnapshot().size}")
            if (session.statusText.isNotEmpty()) appendLine(session.statusText)
            session.lastError?.let { appendLine("Ошибка: $it") }
        }
    }

    private fun appendLog(line: String) {
        logLines.addLast(line)
        while (logLines.size > 100) logLines.removeFirst()
        logView.text = logLines.joinToString("\n")
    }

    // MARK: Разрешения

    private fun requestNeededPermissions() {
        val perms = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            perms += android.Manifest.permission.BLUETOOTH_SCAN
            perms += android.Manifest.permission.BLUETOOTH_CONNECT
        } else {
            perms += android.Manifest.permission.ACCESS_FINE_LOCATION
        }
        if (perms.all { checkSelfPermission(it) == android.content.pm.PackageManager.PERMISSION_GRANTED }) {
            ble.start()
            return
        }
        requestPermissions(perms.toTypedArray(), 1)
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        val allGranted = grantResults.isNotEmpty() &&
            grantResults.all { it == android.content.pm.PackageManager.PERMISSION_GRANTED }
        if (allGranted) {
            ble.start()
        } else {
            statusView.text = "Разрешения BLE не выданы — приложение не может работать"
            Diagnostics.log("MainActivity: BLE-разрешения не выданы")
        }
    }
}