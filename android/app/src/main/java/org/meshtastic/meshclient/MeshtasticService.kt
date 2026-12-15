package org.meshtastic.meshclient

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import java.io.File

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

        const val CHANNEL_SERVICE = "meshtastic_service"
        const val CHANNEL_MESSAGES = "meshtastic_messages"
        const val NOTIF_ID_SERVICE = 1

        private const val PREFS = "meshtastic"
        private const val KEY_LAST_ADDRESS = "last_device_address"
    }

    lateinit var ble: MeshtasticBle
        private set
    lateinit var session: MeshSession
        private set

    private val prefs by lazy { getSharedPreferences(PREFS, Context.MODE_PRIVATE) }

    override fun onCreate() {
        super.onCreate()
        instance = this
        createNotificationChannels()

        ble = MeshtasticBle(this)
        val store = ChatStore(File(filesDir, "chats.json"))
        session = MeshSession(
            transport = MeshSession.Transport { data -> ble.send(data) },
            store = store,
        )

        // Уведомления о входящих сообщениях
        session.onIncomingMessage = { message, _ -> onIncomingMessage(message) }

        ble.onFromRadioData = { data -> session.handleFromRadioBytes(data) }
        ble.onConnectionChanged = { connected ->
            session.handleConnectionChanged(connected)
            if (connected) updateServiceNotification("Подключено к рации")
        }
        ble.onError = { message ->
            Diagnostics.log("service: BLE error: $message")
            updateServiceNotification("Ошибка BLE: $message")
        }
        ble.onStateChanged = { state ->
            Diagnostics.log("service: BLE state = $state")
        }
        ble.start()

        // Авто-подключение к последней рации (пережидаем смерть процесса)
        val lastAddress = prefs.getString(KEY_LAST_ADDRESS, null)
        if (lastAddress != null) {
            Diagnostics.log("service: авто-подключение к $lastAddress")
            ble.connectByAddress(lastAddress)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundInternal()
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        super.onDestroy()
        Diagnostics.log("service: onDestroy")
        ble.dispose()
        instance = null
    }

    /** Подключиться к рации по адресу (сохраняет адрес для авто-reconnect) */
    fun connectTo(address: String) {
        prefs.edit().putString(KEY_LAST_ADDRESS, address).apply()
        ble.connectByAddress(address)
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
            startForeground(
                NOTIF_ID_SERVICE, notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } else {
            startForeground(NOTIF_ID_SERVICE, notification)
        }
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

    private fun updateServiceNotification(text: String) {
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.notify(NOTIF_ID_SERVICE, buildServiceNotification(text))
        } catch (_: Exception) {
            // уведомления не должны ронять сервис
        }
    }

    private fun onIncomingMessage(message: ChatMessage) {
        if (!message.isIncoming) return
        try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !nm.areNotificationsEnabled()) {
                return // разрешения на уведомления нет — молча пропускаем
            }
            val senderName = session.node(message.fromNode)?.displayName
                ?: ("!%08x".format(message.fromNode.toLong()))
            val channelText = if (message.channelIndex > 0) "канал ${message.channelIndex}" else "личный чат"
            val notification = Notification.Builder(this, CHANNEL_MESSAGES)
                .setContentTitle("Meshtastic · $senderName ($channelText)")
                .setContentText(message.text.take(120))
                .setAutoCancel(true)
                .setSmallIcon(android.R.drawable.stat_notify_chat)
                .setContentIntent(mainActivityPendingIntent())
                .build()
            nm.notify(message.packetID.toInt(), notification)
            Diagnostics.log("service: notification for message from $senderName")
        } catch (e: Exception) {
            Diagnostics.log("service: notification error: ${e.message}")
        }
    }
}