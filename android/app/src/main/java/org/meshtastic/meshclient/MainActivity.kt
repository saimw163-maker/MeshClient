package org.meshtastic.meshclient

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/**
 * Debug-консоль этапа 5: UI работает через [MeshtasticService]
 * (foreground-сервис держит BLE и сессию в фоне). Состояние
 * опрашивается раз в секунду — для отладочной консоли этого достаточно;
 * полноценный реактивный UI — этап 6 (Compose + StateFlow).
 */
class MainActivity : Activity() {

    private val service: MeshtasticService? get() = MeshtasticService.instance

    private lateinit var statusView: TextView
    private lateinit var devicesLayout: LinearLayout
    private lateinit var nodesView: TextView
    private lateinit var logView: TextView
    private lateinit var messageInput: EditText
    private val logLines = ArrayDeque<String>()
    private val uiHandler = Handler(Looper.getMainLooper())

    private val pollRunnable = object : Runnable {
        override fun run() {
            refreshFromService()
            uiHandler.postDelayed(this, 1_000)
        }
    }

    @SuppressLint("MissingPermission")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Diagnostics.init(this)

        // Foreground-сервис: BLE + сессия живут независимо от Activity
        startForegroundService(Intent(this, MeshtasticService::class.java))
        requestNeededPermissions()

        setContentView(buildUi())
        Diagnostics.addListener { line ->
            runOnUiThread { appendLog(line) }
        }
        Diagnostics.log("MainActivity: onCreate")
    }

    override fun onStart() {
        super.onStart()
        uiHandler.post(pollRunnable)
    }

    override fun onStop() {
        super.onStop()
        uiHandler.removeCallbacks(pollRunnable)
    }

    // MARK: UI (программная верстка; этап 6 заменит на Compose)

    private fun buildUi(): View {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(32, 48, 32, 24)
        }

        statusView = TextView(this).apply {
            textSize = 15f
            setPadding(0, 0, 0, 16)
            text = "Запуск BLE-сервиса…"
        }
        root.addView(statusView)

        val scanButton = Button(this).apply {
            text = "Сканировать рации"
            setOnClickListener {
                val svc = service
                if (svc == null) {
                    appendLog("Сервис ещё не запущен — повторите")
                } else {
                    svc.ble.startScanning()
                }
            }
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
                val svc = service
                if (text.isNotBlank() && svc != null) {
                    val channel = svc.session.channelsSnapshot()
                        .firstOrNull { it.isPrimary && !it.isDisabled }?.index ?: 0
                    svc.session.sendText(channel, text)
                    messageInput.setText("")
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
        scrollContent.addView(devicesLayout)
        scrollContent.addView(nodesView)
        scrollContent.addView(messageRow)
        logView = TextView(this).apply {
            textSize = 10f
            typeface = Typeface.MONOSPACE
            setPadding(0, 16, 0, 0)
        }
        scrollContent.addView(logView)
        scroll.addView(scrollContent)
        root.addView(scroll)
        return root
    }

    // MARK: Опрос состояния сервиса

    private fun refreshFromService() {
        val svc = service
        if (svc == null) {
            statusView.text = "BLE-сервис запускается…"
            return
        }
        renderDevices(svc.ble.discoveredSnapshot())

        val session = svc.session
        val nodes = session.nodesSnapshot()
        val recent = nodes.count { it.isRecentlyHeard() }
        statusView.text = buildString {
            appendLine("Подключено: ${session.connected} · конфиг: ${if (session.configReady) "загружен" else "…"}")
            appendLine("Моя нода: ${session.myNodeNum} · прошивка: ${session.firmwareVersion ?: "—"}")
            appendLine("Узлы: ${nodes.size} · в эфире: $recent · каналы: ${session.channelsSnapshot().size}")
            if (session.statusText.isNotEmpty()) appendLine(session.statusText)
            session.lastError?.let { appendLine("Ошибка: $it") }
        }
        nodesView.text = nodes.take(30).joinToString("\n") { node ->
            val dot = if (node.isRecentlyHeard()) "● " else "○ "
            val hops = node.hopsAway?.let { " · $it хоп." } ?: ""
            val geo = if (node.latitude != null) " · 📍" else ""
            "$dot${node.displayName}$hops$geo"
        }
    }

    private fun renderDevices(devices: List<DiscoveredDevice>) {
        devicesLayout.removeAllViews()
        if (devices.isEmpty()) {
            devicesLayout.addView(TextView(this).apply {
                text = "Устройства не найдены — нажмите «Сканировать рации»"
                textSize = 13f
            })
            return
        }
        for (device in devices) {
            val button = Button(this).apply {
                text = "${device.name}  (${device.rssi} dBm)"
                textSize = 13f
                setOnClickListener {
                    Diagnostics.log("UI: connect ${device.name} (${device.address})")
                    service?.connectTo(device.address)
                }
            }
            devicesLayout.addView(button)
        }
    }

    private fun appendLog(line: String) {
        logLines.addLast(line)
        while (logLines.size > 100) logLines.removeFirst()
        logView.text = logLines.joinToString("\n")
    }

    // MARK: Разрешения

    private fun requestNeededPermissions() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = checkSelfPermission(
                android.Manifest.permission.POST_NOTIFICATIONS
            ) == android.content.pm.PackageManager.PERMISSION_GRANTED
            if (!granted) {
                requestPermissions(
                    arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 2
                )
            }
        }
        // BLE: scan/connect (API 31+) или location (API ≤ 30)
        val blePerms = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            blePerms += android.Manifest.permission.BLUETOOTH_SCAN
            blePerms += android.Manifest.permission.BLUETOOTH_CONNECT
        } else {
            blePerms += android.Manifest.permission.ACCESS_FINE_LOCATION
        }
        val allGranted = blePerms.all {
            checkSelfPermission(it) == android.content.pm.PackageManager.PERMISSION_GRANTED
        }
        if (!allGranted) {
            requestPermissions(blePerms.toTypedArray(), 1)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1) {
            // BLE-разрешения запрашиваются здесь же (requestCode 1)
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == android.content.pm.PackageManager.PERMISSION_GRANTED }
            Diagnostics.log("MainActivity: BLE-разрешения: ${if (granted) "выданы" else "НЕ выданы"}")
        }
    }
}