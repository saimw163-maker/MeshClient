package org.meshtastic.meshclient

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.compose.runtime.mutableStateOf
import kotlinx.coroutines.flow.MutableStateFlow
import java.io.File
import java.util.concurrent.Executors

/**
 * Foreground-сервис Meshtastic (этап 5 Android-порта).
 *
 * Держит BLE-соединение и сессию живыми, когда Activity в фоне/убита:
 * Android разрешает фоновый BLE только foreground-сервису с типом
 * connectedDevice (API 34+; тип объявлен в manifest).
 *
 * Уведомления:
 *  - ongoing-уведомление сервиса (важность LOW, не мешает);
 *  - уведомление о входящем сообщении (тап → MainActivity).
 *
 * Авто-reconnect: адрес последней рации хранится в SharedPreferences;
 * при пересоздании сервиса (START_STICKY / смерть процесса) подключение
 * восстанавливается без сканирования (BluetoothDevice из кэша адаптера).
 */
class MeshtasticService : Service() {

    companion object {
        /** Текущий экземпляр (один процесс; Activity работает напрямую) */
        var instance: MeshtasticService? = null
            private set

        /**
         * Тик UI (Compose snapshot state): пишется из главного потока сервиса
         * (pollRunnable / session.onChange / колбэки BLE), читается в
         * MeshClientApp напрямую из тела композиable. Прямой снимок вместо
         * StateFlow+collectAsState: меньше движущихся частей моста —
         * подписка регистрируется гарантированно (чтение в scope композиable).
         */
        val uiTick = mutableStateOf(0)

        const val CHANNEL_SERVICE = "meshtastic_service"
        const val CHANNEL_MESSAGES = "meshtastic_messages"
        /** Канал уведомлений о завершении трассировки маршрута */
        const val CHANNEL_ROUTES = "meshtastic_routes"
        /** Канал уведомлений об алертах нод (батарея / не слышна) */
        const val CHANNEL_ALERTS = "meshtastic_alerts"
        const val NOTIF_ID_SERVICE = 1
        const val NOTIF_ID_TRACEROUTE = 2
        const val NOTIF_ID_ALERT = 3

        /** Действие «быстрый ответ из уведомления» (RemoteInput → onStartCommand) */
        const val ACTION_QUICK_REPLY = "org.meshtastic.meshclient.QUICK_REPLY"
        /** Ключ текста ответа в RemoteInput-результатах */
        const val EXTRA_REPLY_TEXT = "reply_text"
        /** Ключи разговора в интенте ответа: "node:N" / "chan:N" + состав */
        const val EXTRA_CONV_KEY = "conv_key"
        const val EXTRA_NODE_NUM = "node_num"
        const val EXTRA_CHANNEL_INDEX = "channel_index"

        private const val PREFS = "meshtastic"
        private const val KEY_LAST_ADDRESS = "last_device_address"
    }

    lateinit var ble: MeshtasticBle
        private set
    lateinit var session: MeshSession
        private set

    /** ChatStore — close() при уничтожении сервиса: flush отложенной
        (дебаунс) записи + закрытие БД (ROADMAP техдолг, ревью 0.11.0 f.4). */
    private var chatStore: ChatStore? = null

    /** Поток старта (ROADMAP техдолг: «load() при старте вне main-потока»):
        открытие ChatStore + схема + миграции + load() выполняются ЗДЕСЬ —
        на большой БД main-поток onCreate больше не блокируется записью/
        чтением истории. Сборка сессии и обвязка BLE — в main-потоке после
        load (posted). */
    private val startupExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "mesh-startup").apply { isDaemon = true }
    }

    /** Quick-reply, полученный до готовности сессии (onStartCommand может
        прийти раньше завершения старта) — применяется после её создания */
    private var pendingQuickReply: Intent? = null

    /** Запрос подключения, полученный до готовности сессии (тап UI по
        найденной рации) — применяется после её создания */
    private var pendingConnectAddress: String? = null

    /** Сервис уничтожен (onDestroy) — posted-блок async-старта не строит
        сессию. ВАЖНО: не проверять здесь `instance` — instance присваивается
        в этом же posted-блоке ПОСЛЕ проверки (уничтожен-до-старта иначе
        срабатывал бы всегда и сессия не строилась бы никогда — device-баг
        28.12: UI вис на «Запуск BLE-сервиса…» */
    @Volatile
    private var destroyed = false

    /** Локатор GPS телефона («GPS телефона для своей ноды», Настройки →
        Координаты); null — GPS выключен. Запускается/останавливается через
        [setPhoneGpsEnabled] */
    private var phoneGpsLocator: PhoneGpsLocator? = null

    /** Список найденных раций: обновляется на каждом результате скана —
     *  Compose-экраны подписываются через collectAsState (мгновенно,
     *  не ждут секунднего poll) */
    val discoveredState = MutableStateFlow<List<DiscoveredDevice>>(emptyList())

    private val prefs by lazy { getSharedPreferences(PREFS, Context.MODE_PRIVATE) }

    // MARK: Мост состояния UI (этап 6)
    //
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pollCount = 0
    private val pollRunnable = object : Runnable {
        override fun run() {
            // Сессия ещё не создана (async-старт) — тик пропускаем
            if (!this@MeshtasticService::session.isInitialized) {
                mainHandler.postDelayed(this, 1_000)
                return
            }
            bumpUi()  // poll 1с: временные состояния («в эфире»)
            pollCount++
            if (pollCount % 5 == 0) {
                Diagnostics.log("poll: tick=$pollCount disc=${ble.discoveredSnapshot().size}")
            }
            // Периодическая проверка алертов «не слышна N часов» (раз в
            // минуту; алерты батареи срабатывают из событий батареи)
            if (pollCount % 60 == 0) {
                session.evaluateNodeAlerts()
            }
            mainHandler.postDelayed(this, 1_000)
        }
    }

    /** Бамп тика UI из любого потока (snapshot-запись — через главный поток) */
    private fun bumpUi() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            uiTick.value += 1
        } else {
            mainHandler.post { uiTick.value += 1 }
        }
    }

    override fun onCreate() {
        super.onCreate()
        createNotificationChannels()

        ble = MeshtasticBle(this)
        // Мост сканирования — сразу (discoveredState не зависит от сессии —
        // список найденных раций виден немедленно); запуск BLE — лёгкий,
        // без файлового I/O. Подключения до готовности сессии невозможны:
        // connectTo ставится в очередь, auto-connect — после ready
        ble.onDiscovered = { list ->
            discoveredState.value = list
            bumpUi()
        }
        ble.start()
        mainHandler.postDelayed(pollRunnable, 1_000)

        // Старт ВНЕ main-потока (ROADMAP техдолг: «load() при старте вне
        // main-потока»): открытие ChatStore + схема + миграции + load —
        // в потоке mesh-startup; сборка сессии и обвязка BLE — в main
        // после load. `instance` присваивается ТОЛЬКО после готовности
        // сессии — UI уже гейтится по instance == null («Запуск BLE-сервиса»
        // в Navigation): async-старт не требует изменений в UI. До ready
        // сессии нет — данные рации не могут прийти (обвязка BLE ниже).
        startupExecutor.execute {
            var store: ChatStore? = null
            var archive: ChatStore.Archive? = null
            try {
                val s = ChatStore(File(filesDir, "chats.json"))
                store = s
                archive = s.load() // открытие + схема + миграции + чтение
            } catch (e: Exception) {
                // Не удалось открыть БД (битый файл и т.п.): сессия работает
                // без персиста (деградация) — раньше такое уронило бы
                // onCreate в main-потоке
                Diagnostics.log("service: startup: стор не открылся: ${e.message}")
                store = null
                archive = null
            }
            val finalStore = store
            val finalArchive = archive
            mainHandler.post {
                if (destroyed) {
                    // Сервис уничтожен до завершения старта — стор закрываем
                    // здесь (onDestroy его уже не увидит: chatStore не был
                    // присвоен)
                    try {
                        finalStore?.close()
                    } catch (_: Exception) {
                    }
                    return@post
                }
                chatStore = finalStore
                session = MeshSession(
                    transport = MeshSession.Transport { data -> ble.send(data) },
                    store = finalStore,
                    preloadedArchive = finalArchive,
                )
                instance = this // UI: сессия готова

                // Уведомления о входящих сообщениях
                session.onIncomingMessage = { message, _ -> onIncomingMessage(message) }
                session.onTracerouteFinished = { name, body -> onTracerouteFinished(name, body) }
                session.onAlert = { name, body, _ -> onNodeAlert(name, body) }

                // Мост UI: любое изменение сессии → bump версии для Compose +
                // обновление уведомления подключения (заряд рации приходит через
                // nodeinfo своей ноды ПОСЛЕ подключения — текст обновляется по мере
                // поступления данных)
                session.onChange = {
                    bumpUi()
                    refreshConnectionNotification()
                }

                ble.onFromRadioData = { data -> session.handleFromRadioBytes(data) }
                ble.onConnectionChanged = { connected ->
                    session.handleConnectionChanged(connected)
                    refreshConnectionNotification()
                }
                ble.onError = { message ->
                    Diagnostics.log("service: BLE error: $message")
                    // дублируем в секцию «Устройство и подключение» («Ошибка») —
                    // видно прямо в приложении, не только в уведомлении
                    session.reportExternalError(message)
                    updateServiceNotification("Ошибка BLE: $message")
                }
                ble.onStateChanged = { state ->
                    Diagnostics.log("service: BLE state = $state")
                    bumpUi()
                }

                // Авто-подключение к последней рации (пережидаем смерть процесса)
                val lastAddress = prefs.getString(KEY_LAST_ADDRESS, null)
                if (lastAddress != null) {
                    Diagnostics.log("service: авто-подключение к $lastAddress")
                    ble.connectByAddress(lastAddress)
                }
                // GPS телефона для своей ноды: автостарт, если настройка включена
                // и разрешение на геолокацию выдано (иначе — выключаем)
                if (session.phoneGpsEnabled) {
                    val hasPerm = checkSelfPermission(
                        android.Manifest.permission.ACCESS_FINE_LOCATION
                    ) == android.content.pm.PackageManager.PERMISSION_GRANTED
                    if (hasPerm) startPhoneGpsLocator() else session.setPhoneGpsEnabled(false)
                }

                // Запросы, полученные до готовности сессии
                pendingConnectAddress?.let { address ->
                    pendingConnectAddress = null
                    connectTo(address)
                }
                pendingQuickReply?.let { intent ->
                    pendingQuickReply = null
                    handleQuickReply(intent)
                }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundInternal()
        intent?.let { handleQuickReply(it) }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        super.onDestroy()
        Diagnostics.log("service: onDestroy")
        // Флаг первым: posted-блок async-старта (main-поток) увидит его и
        // не будет строить сессию уничтоженного сервиса
        destroyed = true
        mainHandler.removeCallbacks(pollRunnable)
        stopPhoneGpsLocator()
        ble.dispose()
        // Остановить поток старта: если load ещё идёт — posted-блок увидит
        // instance !== this и закроет стор сам (chatStore сюда не попал)
        startupExecutor.shutdown()
        // Закрыть ChatStore: flush отложенной (дебаунс) записи + закрытие БД —
        // последний всплеск событий гарантированно на диске (ROADMAP техдолг,
        // ревью 0.11.0 finding 4: «ChatStore.close()»)
        chatStore?.close()
        chatStore = null
        instance = null
    }

    /** Подключиться к рации по адресу (сохраняет адрес для авто-reconnect) */
    fun connectTo(address: String) {
        prefs.edit().putString(KEY_LAST_ADDRESS, address).apply()
        if (!this::session.isInitialized) {
            // Сессия ещё не создана (async-старт) — применяем после ready
            pendingConnectAddress = address
            return
        }
        ble.connectByAddress(address)
    }

    /** Быстрый ответ из уведомления (RemoteInput): отправить текст в чат
        уведомления и сбросить непрочитанные — пользователь ответил, значит
        сообщение прочитано (порт quickReply macOS UNTextInputNotificationAction) */
    private fun handleQuickReply(intent: Intent) {
        if (intent.action != ACTION_QUICK_REPLY) return
        if (!this::session.isInitialized) {
            // Сессия ещё не создана (async-старт) — применяем после ready
            pendingQuickReply = intent
            return
        }
        val results = RemoteInput.getResultsFromIntent(intent) ?: return
        val text = results.getCharSequence(EXTRA_REPLY_TEXT)?.toString()?.trim()
        if (text.isNullOrEmpty()) return
        val convKey = intent.getStringExtra(EXTRA_CONV_KEY) ?: return
        val channelIndex = intent.getIntExtra(EXTRA_CHANNEL_INDEX, -1)
        val nodeNum = intent.getLongExtra(EXTRA_NODE_NUM, -1L)
        when {
            channelIndex >= 0 -> session.sendText(channelIndex, text)
            nodeNum >= 0 -> session.sendText(nodeNum.toUInt(), text)
            else -> return
        }
        session.markConversationRead(convKey)
        Diagnostics.log("service: quick reply → $convKey (${text.length} chars)")
    }

    // MARK: GPS телефона для своей ноды

    /** Включить/выключить GPS телефона для позиции своей ноды: запустить/
        остановить локатор. Разрешение на геолокацию проверяет UI до вызова. */
    fun setPhoneGpsEnabled(enabled: Boolean) {
        session.setPhoneGpsEnabled(enabled)
        if (enabled) startPhoneGpsLocator() else stopPhoneGpsLocator()
    }

    private fun startPhoneGpsLocator() {
        if (phoneGpsLocator != null) return
        val locator = PhoneGpsLocator(this)
        phoneGpsLocator = locator
        locator.start(
            onFix = { lat, lon, acc -> session.updatePhoneGpsFix(lat, lon, acc) },
            onError = { msg ->
                Diagnostics.log("service: PhoneGps error: $msg")
                session.setPhoneGpsEnabled(false) // выключить (сбросит ошибку)
                session.setPhoneGpsError(msg)     // затем показать причину
                stopPhoneGpsLocator()
            },
        )
    }

    private fun stopPhoneGpsLocator() {
        phoneGpsLocator?.stop()
        phoneGpsLocator = null
    }

    // MARK: Уведомления

    private fun createNotificationChannels() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_SERVICE,
                    "BLE-сервис Meshtastic",
                    NotificationManager.IMPORTANCE_LOW,
                )
            )
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_MESSAGES,
                    "Сообщения",
                    NotificationManager.IMPORTANCE_DEFAULT,
                )
            )
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ROUTES,
                    "Маршруты",
                    NotificationManager.IMPORTANCE_DEFAULT,
                )
            )
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ALERTS,
                    "Алерты нод",
                    NotificationManager.IMPORTANCE_DEFAULT,
                )
            )
        }
    }

    private fun mainActivityPendingIntent(): PendingIntent {
        val tapIntent = Intent(this, MainActivity::class.java)
        tapIntent.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP
        return PendingIntent.getActivity(
            this, 0, tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun startForegroundInternal() {
        val notification = buildServiceNotification("BLE-сервис Meshtastic запущен")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // Подстраховка (основной барьер — MainActivity: сервис стартует
            // только при выданных BLE-разрешениях). Android 14 (API 34):
            // startForeground(connectedDevice) без companion runtime-разрешения
            // (BLUETOOTH_CONNECT/SCAN) бросает SecurityException → crash-loop
            // (START_STICKY перезапускал сервис; ручной тест 25.12, M55).
            // Краевой случай — quick-reply из уведомления / отзыв разрешения:
            // лучше мягко остановить сервис, чем ронять приложение.
            if (!hasBlePermissionForFgs()) {
                Diagnostics.log("FGS: BLE-разрешение не выдано — сервис остановлен")
                stopSelf()
                return
            }
            try {
                startForeground(
                    NOTIF_ID_SERVICE, notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } catch (e: SecurityException) {
                Diagnostics.log("FGS: startForeground(connectedDevice) — SecurityException: ${e.message}")
                stopSelf()
            }
        } else {
            startForeground(NOTIF_ID_SERVICE, notification)
        }
    }

    /**
     * Для FGS connectedDevice на API 31+ система (Android 14+) требует
     * выданным хотя бы одно companion runtime-разрешение («any of» —
     * BLUETOOTH_CONNECT/SCAN и другие); API ≤ 30 таких разрешений нет.
     */
    private fun hasBlePermissionForFgs(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val granted = android.content.pm.PackageManager.PERMISSION_GRANTED
        return checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) == granted ||
            checkSelfPermission(android.Manifest.permission.BLUETOOTH_SCAN) == granted
    }

    private fun buildServiceNotification(text: String): Notification {
        return Notification.Builder(this, CHANNEL_SERVICE)
            .setContentTitle("MeshClient")
            .setContentText(text)
            .setOngoing(true)
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setContentIntent(mainActivityPendingIntent())
            .build()
    }

    /** Последний показанный текст уведомления (чтобы не спамить notify) */
    private var lastNotifText: String? = null

    /**
     * Уведомление сервиса в соответствии с состоянием подключения: при
     * подключении — с уровнем заряда рации (если уже известен); при
     * разрыве — «Отключено» (иначе оставался бы устаревший «Подключено»).
     */
    private fun refreshConnectionNotification() {
        val text = if (session.connected) {
            connectionNotificationText()
        } else {
            "Отключено"
        }
        if (text != lastNotifText) {
            updateServiceNotification(text)
        }
    }

    /** «Подключено к рации» + уровень заряда рации (если известен) */
    private fun connectionNotificationText(): String {
        val level = session.node(session.myNodeNum)?.batteryLevel
        return when {
            level == null || level == 1001u -> "Подключено к рации"
            level == 101u -> "Подключено к рации · питание USB"
            level <= 100u -> "Подключено к рации · батарея $level%"
            else -> "Подключено к рации"
        }
    }

    private fun updateServiceNotification(text: String) {
        lastNotifText = text
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(NOTIF_ID_SERVICE, buildServiceNotification(text))
        } catch (_: Exception) {
            // уведомления не должны ронять сервис
        }
    }

    private fun onIncomingMessage(message: ChatMessage) {
        if (!message.isIncoming) return
        // заглушённые/игнорируемые ноды не уведомляют (как в macOS-версии);
        // сообщения при этом остаются в истории чата
        if (session.isMuted(message.fromNode) || session.isIgnored(message.fromNode)) return
        // заглушённые каналы не уведомляют (порт mutedNodes macOS):
        // сообщения и непрочитанные остаются в истории
        if (message.channelIndex > 0 && session.isChannelMuted(message.channelIndex)) return
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !nm.areNotificationsEnabled()) {
                return // разрешения на уведомления нет — молча пропускаем
            }
            val senderName = session.node(message.fromNode)?.displayName
                ?: ("!%08x".format(message.fromNode.toLong()))
            val channelText = if (message.channelIndex > 0) "канал ${message.channelIndex}" else "личный чат"
            // Инлайн-поле «Ответить» (порт UNTextInputNotificationAction
            // macOS): ответ уходит в onStartCommand сервиса → handleQuickReply
            val convKey = if (message.channelIndex > 0) "chan:${message.channelIndex}"
                          else "node:${message.fromNode}"
            val replyIntent = Intent(this, MeshtasticService::class.java).apply {
                action = ACTION_QUICK_REPLY
                putExtra(EXTRA_CONV_KEY, convKey)
                putExtra(EXTRA_NODE_NUM, message.fromNode.toLong())
                putExtra(EXTRA_CHANNEL_INDEX, message.channelIndex)
            }
            val remoteInput = RemoteInput.Builder(EXTRA_REPLY_TEXT)
                .setLabel("Ответить")
                .build()
            val replyAction = Notification.Action.Builder(
                android.R.drawable.stat_notify_chat,
                "Ответить",
                PendingIntent.getService(
                    this, message.packetID.toInt(), replyIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ),
            ).addRemoteInput(remoteInput).build()
            val notification = Notification.Builder(this, CHANNEL_MESSAGES)
                .setContentTitle("Meshtastic · $senderName ($channelText)")
                .setContentText(message.text.take(120))
                .setAutoCancel(true)
                .setSmallIcon(android.R.drawable.stat_notify_chat)
                .setContentIntent(mainActivityPendingIntent())
                .addAction(replyAction)
                .build()
            nm.notify(message.packetID.toInt(), notification)
            Diagnostics.log("service: notification for message from $senderName")
        } catch (e: Exception) {
            Diagnostics.log("service: notification error: ${e.message}")
        }
    }

    /** Уведомление о завершении трассировки (маршрут построен /
        финальный таймаут / NAK): порт Notifier.notifyTraceroute macOS */
    private fun onTracerouteFinished(nodeName: String, body: String) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !nm.areNotificationsEnabled()) {
                return // разрешения на уведомления нет — молча пропускаем
            }
            val notification = Notification.Builder(this, CHANNEL_ROUTES)
                .setContentTitle("Meshtastic · $nodeName")
                .setContentText(body.take(120))
                .setAutoCancel(true)
                .setSmallIcon(android.R.drawable.stat_notify_chat)
                .setContentIntent(mainActivityPendingIntent())
                .build()
            nm.notify(NOTIF_ID_TRACEROUTE, notification)
            Diagnostics.log("service: traceroute notification for $nodeName")
        } catch (e: Exception) {
            Diagnostics.log("service: traceroute notification error: ${e.message}")
        }
    }

    /** Алерт ноды (батарея ниже порога / нода не слышна N часов):
        порт Notifier.notifyAlert macOS */
    private fun onNodeAlert(nodeName: String, body: String) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !nm.areNotificationsEnabled()) {
                return // разрешения на уведомления нет — молча пропускаем
            }
            val notification = Notification.Builder(this, CHANNEL_ALERTS)
                .setContentTitle("Meshtastic · $nodeName")
                .setContentText(body.take(120))
                .setAutoCancel(true)
                .setSmallIcon(android.R.drawable.stat_notify_chat)
                .setContentIntent(mainActivityPendingIntent())
                .build()
            nm.notify(NOTIF_ID_ALERT, notification)
            Diagnostics.log("service: alert notification for $nodeName")
        } catch (e: Exception) {
            Diagnostics.log("service: alert notification error: ${e.message}")
        }
    }
}
