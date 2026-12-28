package org.meshtastic.meshclient

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.content.pm.PackageManager
import android.os.Build
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.location.LocationManager
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.ParcelUuid
import java.util.UUID

/**
 * BLE-транспорт Meshtastic для Android (порт MeshtasticBLE.swift).
 *
 * GATT (сервис 6ba1b218-15a8-461f-9fa8-5dcae273eafd):
 *  - ToRadio   f75c76d2-…  write (withResponse)
 *  - FromRadio 2c55e69e-…  read (новая прошивка); legacy 8ba2bcc2-… с notify
 *  - FromNum   ed9da18c-…  notify (сигнал «есть новые пакеты»)
 *
 * Отличия от macOS-варианта (CoreBluetooth):
 *  - MTU: Android по умолчанию 23 → requestMtu(517), чанки = MTU−3;
 *  - notify: двухшагово (setCharacteristicNotification + CCCD descriptor);
 *  - колбэки GATT → собственный HandlerThread (аналог bleQueue);
 *  - скан: BluetoothLeScanner с фильтром по сервису, авто-стоп 20с.
 *
 * Логика дренажа/пробника/watchdog — 1:1 как в Swift-версии (проверена
 * на firmware 2.7: прошивка может блокировать onRead до ~20с при пустой
 * очереди, поэтому первый read не запускается сразу, а работает пробник).
 */
@Suppress("DEPRECATION")
class MeshtasticBle(private val context: Context) {

    companion object {
        val SERVICE_UUID: UUID = UUID.fromString("6ba1b218-15a8-461f-9fa8-5dcae273eafd")
        val TO_RADIO_UUID: UUID = UUID.fromString("f75c76d2-129e-4dad-a1dd-7866124401e7")
        val FROM_RADIO_UUID: UUID = UUID.fromString("2c55e69e-4993-11ed-b878-0242ac120002")
        val FROM_RADIO_LEGACY_UUID: UUID = UUID.fromString("8ba2bcc2-ee02-4a96-9796-8f374aa2b4b3")
        val FROM_NUM_UUID: UUID = UUID.fromString("ed9da18c-a800-4f66-a670-aa7547e34453")
        private const val CCCD_UUID = "00002902-0000-1000-8000-00805f9b34fb"
        private const val READ_TIMEOUT_MS = 8_000L
        private const val PROBE_INTERVAL_MS = 4_000L
        private const val SCAN_TIMEOUT_MS = 20_000L
        // Android GATT-клиент допускает только ОДНУ незавершённую ATT-операцию:
        // запись во время активного read (пробник) или во время CCCD-записи при
        // подключении отклоняется (writeCharacteristic → false). Раньше чанк
        // при false отбрасывался — want_config_id терялся и рация молчала.
        // Теперь чанк переживает занятость: пауза + повтор, отбрасываем только
        // после исчерпания попыток.
        private const val WRITE_RETRY_MS = 200L
        private const val WRITE_MAX_RETRIES = 60 // 60 × 200мс = 12с > read-watchdog (8с)
        // Коды ошибок спаривания — тот же набор, что в macOS MeshtasticBLE:
        // 133 — знаменитый generic-статус pairing-ошибок Android BLE
        // (именованной константы в SDK нет: GATT_FAILURE = 257),
        // 2/8/9 — сбой соединения/аутентификации/шифрования
        private val PAIRING_ERROR_CODES = setOf(133, 2, 8, 9)
        private const val AUTO_RECONNECT_DELAY_MS = 10_000L
        private const val AUTO_RECONNECT_MAX = 5
        // Копии кодов ScanCallback (ScanCallback.SCAN_FAILED_* — internal)
        private const val SCAN_FAILED_ALREADY_STARTED = 1
        private const val SCAN_FAILED_APPLICATION_REGISTRATION_FAILED = 2
        private const val SCAN_FAILED_INTERNAL_ERROR = 3
        private const val SCAN_FAILED_FEATURE_UNSUPPORTED = 4
    }

    // MARK: Callbacks (posted на main)

    /** Полный пакет FromRadio */
    var onFromRadioData: ((ByteArray) -> Unit)? = null

    /** true = соединение установлено и GATT готов */
    var onConnectionChanged: ((Boolean) -> Unit)? = null

    /** Список найденных устройств (отсортирован по RSSI) */
    var onDiscovered: ((List<DiscoveredDevice>) -> Unit)? = null

    /** Смена состояния */
    var onStateChanged: ((BLEState) -> Unit)? = null

    /** Ошибка BLE-операции с человекочитаемым описанием */
    var onError: ((String) -> Unit)? = null

    // MARK: State

    private val handlerThread = HandlerThread("meshclient.ble").apply { start() }
    private val bleHandler = Handler(handlerThread.looper)
    private val mainHandler = Handler(Looper.getMainLooper())

    @get:SuppressLint("MissingPermission")
    private val bluetoothManager =
        context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager

    private val adapter get() = bluetoothManager.adapter

    // Единственный экземпляр сканера: на части устройств (Samsung)
    // adapter.bluetoothLeScanner при каждом вызове отдаёт НОВЫЙ экземпляр,
    // и stopScan через другой экземпляр не останавливает скан →
    // следующий startScan получает SCAN_FAILED_ALREADY_STARTED (code=1)
    private var cachedScanner: BluetoothLeScanner? = null

    private fun scanner(): BluetoothLeScanner? {
        val existing = cachedScanner
        if (existing != null) return existing
        val created = adapter?.bluetoothLeScanner
        cachedScanner = created
        return created
    }

    private var gatt: BluetoothGatt? = null
    private var toRadioChar: BluetoothGattCharacteristic? = null
    private var fromRadioChar: BluetoothGattCharacteristic? = null
    private var fromRadioLegacy = false
    private var fromNumChar: BluetoothGattCharacteristic? = null
    private var negotiatedMtu = 23

    private var state: BLEState = BLEState.Off
    private val discovered = LinkedHashMap<String, DiscoveredDevice>()

    // Очередь записи ToRadio: чанки <= MTU−3, один за раз (withResponse)
    private val writeQueue = ArrayDeque<ByteArray>()
    private val pendingChunks = ArrayDeque<ByteArray>()
    private var isWriting = false
    private var writeRetryCount = 0

    // Авто-reconnect: адрес последней цели подключения и счётчик попыток
    private var lastConnectedAddress: String? = null
    private var autoReconnectAttempts = 0

    // Ручное отключение: приостанавливает авто-reconnect до следующего
    // подключения (семантика macOS: ручной disconnect отменяет reconnect)
    private var manualDisconnect = false

    /** Имя подключённой рации (для UI: к какой рации подключено приложение —
        порт connectedDeviceName из sidebar macOS) */
    @Volatile
    var connectedDeviceName: String? = null
        private set

    // Цикл чтения FromRadio: читаем, пока не получим пустой ответ
    private var wantDrain = false
    private var readInFlight = false
    private var readStartedAt = 0L
    private var probeScheduled = false

    // MARK: Public API

    @SuppressLint("MissingPermission")
    fun start() {
        bleHandler.post {
            // API 31+: без BLUETOOTH_CONNECT доступ к состоянию адаптера
            // бросает SecurityException — старт откладываем до выдачи разрешения
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                context.checkSelfPermission(android.Manifest.permission.BLUETOOTH_CONNECT) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                Diagnostics.log("BLE: нет разрешения BLUETOOTH_CONNECT — старт отложен")
                setState(BLEState.Off)
                return@post
            }
            val ad = adapter
            if (ad == null) {
                setState(BLEState.Off)
                return@post
            }
            val enabled = try {
                ad.isEnabled
            } catch (e: SecurityException) {
                Diagnostics.log("BLE: isEnabled без разрешения: ${e.message}")
                false
            }
            setState(if (enabled) BLEState.PoweredOn else BLEState.Off)
        }
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        bleHandler.post {
            stopScanInternal()
            gatt?.disconnect()
            try {
                gatt?.close()
            } catch (_: Exception) {
            }
            gatt = null
            resetConnectionState()
            setState(BLEState.Off)
        }
    }

    @SuppressLint("MissingPermission")
    fun startScanning() {
        bleHandler.post {
            try {
                // API 31+: без BLUETOOTH_SCAN доступ к адаптеру/скану бросает
                // SecurityException (ранние сборки падали FATAL здесь) —
                // старт откладываем до выдачи разрешения, как в start()
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    context.checkSelfPermission(android.Manifest.permission.BLUETOOTH_SCAN) !=
                    PackageManager.PERMISSION_GRANTED
                ) {
                    reportError("Нет разрешения на скан BLE (BLUETOOTH_SCAN)")
                    setState(BLEState.PoweredOn)
                    return@post
                }
                val ad = adapter
                if (ad == null) {
                    Diagnostics.log("BLE: startScanning: адаптер недоступен")
                    return@post
                }
                val enabled = try {
                    ad.isEnabled
                } catch (e: SecurityException) {
                    Diagnostics.log("BLE: startScanning: isEnabled без разрешения: ${e.message}")
                    false
                }
                if (!enabled) {
                    Diagnostics.log("BLE: startScanning: Bluetooth ВЫКЛЮЧЕН на телефоне")
                    setState(BLEState.Off)
                    return@post
                }
                if (state == BLEState.Scanning) {
                    Diagnostics.log("BLE: сканирование уже идёт — пропуск")
                    return@post
                }
                // Android 8–11: BLE-скан не возвращает результатов, пока
                // системный переключатель геолокации выключен (даже при
                // выданном ACCESS_FINE_LOCATION); на 12+ геолокация не
                // нужна (BLUETOOTH_SCAN с neverForLocation)
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
                    val lm = context.getSystemService(Context.LOCATION_SERVICE)
                        as? LocationManager
                    val locOn = when {
                        lm == null -> true
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.P -> lm.isLocationEnabled
                        else -> lm.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                            lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
                    }
                    if (!locOn) {
                        reportError(
                            "Для поиска раций на этом Android включите геолокацию " +
                                "(Настройки → Геолокация/Местоположение)"
                        )
                        setState(BLEState.PoweredOn)
                        return@post
                    }
                }
                Diagnostics.log("BLE: scanning started")
                discovered.clear()
                // UI чистим сразу (иначе старый список виден до первого результата)
                onDiscovered?.invoke(emptyList())
                setState(BLEState.Scanning)
                val scan = scanner() ?: return@post
                // ДИАГНОСТИКА: скан без фильтра — visible все BLE-устройства;
                // каждый результат логируется (имя/адрес/RSSI/UUID), в UI — все найденные.
                // После того как увидим, что именно вещает рация, вернём точный фильтр.
                val filters = emptyList<ScanFilter>()
                val settings = ScanSettings.Builder()
                    .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                    .build()
                try {
                    scan.startScan(filters, settings, scanCallback)
                } catch (e: SecurityException) {
                    reportError("Разрешение на скан BLE: ${e.message}")
                    setState(BLEState.PoweredOn)
                }
                // Не сканируем вечно — через 20 секунд останавливаем
                bleHandler.postDelayed({
                    if (state == BLEState.Scanning) {
                        stopScanInternal()
                        setState(BLEState.PoweredOn)
                    }
                }, SCAN_TIMEOUT_MS)
            } catch (e: SecurityException) {
                // Любое обращение к адаптеру без разрешения (API 31+)
                reportError("Разрешение на BLE-скан: ${e.message}")
                setState(BLEState.PoweredOn)
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun stopScanning() {
        bleHandler.post {
            stopScanInternal()
            if (state == BLEState.Scanning) setState(BLEState.PoweredOn)
        }
    }

    @SuppressLint("MissingPermission")
    fun connect(device: DiscoveredDevice) {
        connectInternal(device.device, device.name, resetRetries = true)
    }

    /**
     * Подключение по адресу (авто-reconnect сервиса после пересоздания):
     * BluetoothDevice берётся из кэша адаптера, скан не нужен.
     */
    @SuppressLint("MissingPermission")
    fun connectByAddress(address: String) {
        bleHandler.post {
            val device = try {
                adapter?.getRemoteDevice(address)
            } catch (e: SecurityException) {
                Diagnostics.log("BLE: connectByAddress: нет разрешения: ${e.message}")
                null
            }
            if (device == null) {
                Diagnostics.log("BLE: connectByAddress: устройство $address недоступно")
                return@post
            }
            connectInternal(device, device.name ?: address, resetRetries = true)
        }
    }

    @SuppressLint("MissingPermission")
    private fun connectInternal(
        device: android.bluetooth.BluetoothDevice,
        name: String,
        resetRetries: Boolean,
    ) {
        bleHandler.post {
            try {
                // Явное подключение пользователя сбрасывает счётчик авто-reconnect;
                // адрес цели — для авто-reconnect при разрыве
                if (resetRetries) autoReconnectAttempts = 0
                manualDisconnect = false
                lastConnectedAddress = device.address
                stopScanInternal()
                // Предыдущий GATT закрываем ДО нового подключения: иначе старая
                // сессия живёт зомби (рация перестала advertise, UI показывает
                // «подключено» без данных), а два одновременных GATT-клиента
                // в одном приложении дают гонки ATT (write/read → false).
                val old = gatt
                if (old != null) {
                    Diagnostics.log("BLE: закрываю предыдущее GATT-соединение")
                    try {
                        old.disconnect()
                    } catch (_: Exception) {
                    }
                    try {
                        old.close()
                    } catch (_: Exception) {
                    }
                    gatt = null
                }
                resetConnectionState()
                gatt = device.connectGatt(
                    context, false, gattCallback, android.bluetooth.BluetoothDevice.TRANSPORT_LE
                )
                setState(BLEState.Connecting)
                Diagnostics.log("BLE: connecting to $name (${device.address})")
                connectedDeviceName = name
            } catch (e: SecurityException) {
                reportError("Разрешение на BLE: ${e.message}")
            }
        }
    }

    /** Снимок найденных устройств (для poll-based UI) */
    fun discoveredSnapshot(): List<DiscoveredDevice> = synchronized(discovered) {
        discovered.values.sortedByDescending { it.rssi }
    }

    @SuppressLint("MissingPermission")
    fun disconnect() {
        bleHandler.post {
            manualDisconnect = true
            stopScanInternal()
            gatt?.disconnect()
        }
    }

    /** Отправка сериализованного ToRadio */
    fun send(data: ByteArray) {
        bleHandler.post {
            if (toRadioChar == null) {
                Diagnostics.log("MeshClient: ToRadio dropped (gatt not ready), ${data.size} bytes")
                return@post
            }
            Diagnostics.log("MeshClient: ToRadio queued, ${data.size} bytes")
            writeQueue.addLast(data)
            pumpWriteQueue()
            kickReadLoop()
        }
    }

    fun dispose() {
        handlerThread.quitSafely()
    }

    // MARK: Write path

    private fun pumpWriteQueue() {
        if (isWriting || writeQueue.isEmpty()) return
        if (toRadioChar == null || gatt == null) return
        isWriting = true
        val chunkSize = maxOf(20, negotiatedMtu - 3)
        while (writeQueue.isNotEmpty()) {
            val next = writeQueue.removeFirst()
            var offset = 0
            while (offset < next.size) {
                val end = minOf(offset + chunkSize, next.size)
                pendingChunks.addLast(next.copyOfRange(offset, end))
                offset = end
            }
        }
        writePendingChunk()
    }

    @SuppressLint("MissingPermission")
    private fun writePendingChunk() {
        if (!isWriting) return
        val char = toRadioChar
        val g = gatt
        if (char == null || g == null) {
            isWriting = false
            pendingChunks.clear()
            return
        }
        if (pendingChunks.isEmpty()) {
            isWriting = false
            if (writeQueue.isNotEmpty()) pumpWriteQueue()
            return
        }
        // Занятый GATT (read-пробник в полёте / CCCD-запись) — ждём и пробуем
        // снова, НЕ отбрасывая чанк (иначе пакет теряется молча)
        if (readInFlight) {
            bleHandler.postDelayed({ writePendingChunk() }, WRITE_RETRY_MS)
            return
        }
        val chunk = pendingChunks.first()
        char.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        char.value = chunk
        val ok = g.writeCharacteristic(char)
        if (!ok) {
            writeRetryCount += 1
            if (writeRetryCount >= WRITE_MAX_RETRIES) {
                Diagnostics.log(
                    "BLE: writeCharacteristic false ×$writeRetryCount — " +
                        "пакет отброшен (${pendingChunks.size} чанков)"
                )
                isWriting = false
                pendingChunks.clear()
                writeRetryCount = 0
            } else {
                bleHandler.postDelayed({ writePendingChunk() }, WRITE_RETRY_MS)
            }
        } else {
            writeRetryCount = 0
            // Чанк удаляется из очереди в onCharacteristicWrite(SUCCESS)
        }
    }

    // MARK: Read path

    /** Запустить/продолжить цикл чтения FromRadio */
    private fun kickReadLoop() {
        wantDrain = true
        drainStep()
    }

    private fun drainStep() {
        // Watchdog: если read завис (Android GATT мог молча отбросить
        // таймаутнувшуюся ATT-операцию), сбрасываем флаг, иначе поток умирает
        if (readInFlight && readStartedAt > 0 &&
            System.currentTimeMillis() - readStartedAt > READ_TIMEOUT_MS
        ) {
            Diagnostics.log("BLE: read watchdog — сбрасываю зависший readInFlight")
            readInFlight = false
        }
        val char = fromRadioChar ?: return
        val g = gatt ?: return
        // Read-цикл только для новой прошивки (2c55e69e…); legacy — notify
        if (!wantDrain || readInFlight || fromRadioLegacy) return
        readInFlight = true
        readStartedAt = System.currentTimeMillis()
        val ok = g.readCharacteristic(char)
        if (!ok) {
            readInFlight = false
            Diagnostics.log("BLE: readCharacteristic returned false")
        }
    }

    private fun finishDrain() {
        wantDrain = false
        readInFlight = false
    }

    /** Периодический пробник (раз в 4с), пока соединение живо:
        подхватывает пакеты, даже если notify FromNum потерялся */
    private fun scheduleProbe() {
        if (probeScheduled) return
        probeScheduled = true
        bleHandler.postDelayed({
            probeScheduled = false
            if (gatt == null) return@postDelayed
            if (state == BLEState.Connected && !fromRadioLegacy) {
                kickReadLoop()
            }
            scheduleProbe() // цепочка живёт, пока жив gatt
        }, PROBE_INTERVAL_MS)
    }

    private fun reportError(message: String) {
        Diagnostics.log("MeshClient BLE error — $message")
        mainHandler.post { onError?.invoke(message) }
    }

    /**
     * Добавляет подсказку про спаривание для известных кодов ошибок (133/2/8/9)
     * или эвристики по тексту (pairing/authentication/encryption) — та же
     * классификация, что в macOS MeshtasticBLE.reportError.
     */
    private fun withPairingHint(text: String, statusCode: Int?): String {
        val pairingLike = (statusCode != null && statusCode in PAIRING_ERROR_CODES) ||
            text.contains("pairing", ignoreCase = true) ||
            text.contains("authentication", ignoreCase = true) ||
            text.contains("encryption", ignoreCase = true)
        return if (pairingLike && !text.contains("настройках Bluetooth")) {
            "$text. Похоже на ошибку спаривания: удалите рацию из настроек " +
                "Bluetooth телефона и подключитесь заново"
        } else {
            text
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopScanInternal() {
        try {
            scanner()?.stopScan(scanCallback)
        } catch (e: Exception) {
            Diagnostics.log("BLE: stopScan: ${e.message}")
        }
    }

    private fun setState(newState: BLEState) {
        if (state == newState) return
        state = newState
        mainHandler.post { onStateChanged?.invoke(newState) }
    }

    private fun resetConnectionState() {
        wantDrain = false
        readInFlight = false
        readStartedAt = 0
        isWriting = false
        writeRetryCount = 0
        writeQueue.clear()
        pendingChunks.clear()
        toRadioChar = null
        fromRadioChar = null
        fromNumChar = null
        fromRadioLegacy = false
        negotiatedMtu = 23
    }

    // MARK: Scan callback

    private val scanCallback = object : ScanCallback() {
        @SuppressLint("MissingPermission")
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            bleHandler.post {
                val device = result.device
                val record = result.scanRecord
                val rawName = (device.name ?: record?.deviceName ?: "").trim()
                val name = rawName.ifEmpty { "?? ${device.address.takeLast(6)}" }
                // Диагностика: что именно вещает устройство
                val uuids = record?.serviceUuids
                    ?.joinToString(",") { it.uuid.toString().take(8) } ?: "-"
                val mfg = record?.manufacturerSpecificData
                val mfgInfo = if (mfg != null && mfg.size() > 0) {
                    val key = mfg.keyAt(0)
                    val data = mfg.valueAt(0)
                    "mfg=$key:${data.joinToString("") { "%02x".format(it) }.take(24)}"
                } else "-"
                Diagnostics.log(
                    "BLE scan: '$name' [${device.address}] rssi=${result.rssi} " +
                        "uuids=[$uuids] $mfgInfo type=${result.device.type}"
                )
                // В UI — только Meshtastic-устройства (ручная фильтрация по UUID
                // надёжнее Android ScanFilter: тот на этом устройстве не срабатывал,
                // хотя UUID 6ba1b218 в эфире присутствует)
                val fullUuids = record?.serviceUuids
                    ?.joinToString(",") { it.uuid.toString() } ?: "-"
                val isMeshtastic = record?.serviceUuids?.any {
                    it.uuid.toString().replace("-", "").lowercase()
                        .startsWith("6ba1b218")
                } == true
                // Диагностика всей цепочки: решение фильтра + полный UUID
                Diagnostics.log("BLE filter '$name': ${if (isMeshtastic) "YES" else "no"} uuids=[$fullUuids]")
                if (!isMeshtastic) return@post
                val discoveredDevice =
                    DiscoveredDevice(device.address, name, result.rssi, device)
                val total = synchronized(discovered) {
                    discovered[device.address] = discoveredDevice
                    discovered.size
                }
                Diagnostics.log("BLE discovered += '$name' (всего $total)")
                val sorted = synchronized(discovered) {
                    discovered.values.sortedByDescending { it.rssi }
                }
                mainHandler.post { onDiscovered?.invoke(sorted) }
            }
        }

        override fun onScanFailed(errorCode: Int) {
            bleHandler.post {
                val reason = when (errorCode) {
                    SCAN_FAILED_ALREADY_STARTED -> "скан уже запущен"
                    SCAN_FAILED_APPLICATION_REGISTRATION_FAILED -> "регистрация приложения не удалась"
                    SCAN_FAILED_INTERNAL_ERROR -> "внутренняя ошибка"
                    SCAN_FAILED_FEATURE_UNSUPPORTED -> "функция не поддерживается"
                    else -> "неизвестная ошибка"
                }
                Diagnostics.log("BLE: scan failed code=$errorCode ($reason)")
                // Причина показывается пользователю (раньше только лог):
                // здесь всплывают троттлинг сканов Android 7+ (не более 5
                // за 30 секунд) и ошибки BLE-стека
                reportError("Скан BLE не стартовал: $reason (код $errorCode)")
                if (state == BLEState.Scanning) setState(BLEState.PoweredOn)
            }
        }
    }

    // MARK: GATT callback

    private val gattCallback = object : BluetoothGattCallback() {

        @SuppressLint("MissingPermission")
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            bleHandler.post {
                if (newState == BluetoothProfile.STATE_CONNECTED &&
                    status == BluetoothGatt.GATT_SUCCESS
                ) {
                    autoReconnectAttempts = 0
                    Diagnostics.log("BLE: connected, requesting MTU…")
                    g.requestMtu(517)
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    Diagnostics.log("BLE: disconnected (status=$status)")
                    // Классификация pairing-ошибок как в macOS-версии:
                    // коды 133/2/8/9 → подсказка про удаление из Bluetooth
                    if (status in PAIRING_ERROR_CODES) {
                        reportError(
                            withPairingHint("Соединение разорвано (BLE status=$status)", status)
                        )
                    }
                    resetConnectionState()
                    try {
                        g.close()
                    } catch (_: Exception) {
                    }
                    if (gatt === g) gatt = null
                    setState(BLEState.Disconnected)
                    connectedDeviceName = null
                    mainHandler.post { onConnectionChanged?.invoke(false) }
                    scheduleAutoReconnect()
                }
            }
        }

    /**
     * Авто-reconnect после разрыва: ограниченное число попыток (раз в 10с).
     * НЕ срабатывает, если пользователь уже подключился вручную к другой рации
     * (gatt != null / состояние Connecting) — в т.ч. при переключении раций:
     * колбэк разрыва старого gatt приходит, пока новое подключение уже идёт.
     */
    @SuppressLint("MissingPermission")
    private fun scheduleAutoReconnect() {
        if (manualDisconnect) return // ручное отключение — без авто-reconnect
        val address = lastConnectedAddress ?: return
        if (autoReconnectAttempts >= AUTO_RECONNECT_MAX) {
            Diagnostics.log(
                "BLE: авто-reconnect: попытки исчерпаны ($AUTO_RECONNECT_MAX) — " +
                    "подключитесь вручную (скан → тап по рации)"
            )
            return
        }
        autoReconnectAttempts += 1
        val attempt = autoReconnectAttempts
        Diagnostics.log(
            "BLE: авто-reconnect к $address через 10с (попытка $attempt/$AUTO_RECONNECT_MAX)"
        )
        bleHandler.postDelayed({
            if (gatt != null || state == BLEState.Connecting) return@postDelayed
            val device = try {
                adapter?.getRemoteDevice(address)
            } catch (e: SecurityException) {
                null
            }
            if (device == null) return@postDelayed
            Diagnostics.log("BLE: авто-reconnect попытка $attempt → $address")
            connectInternal(device, device.name ?: address, resetRetries = false)
        }, AUTO_RECONNECT_DELAY_MS)
    }

        @SuppressLint("MissingPermission")
        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            bleHandler.post {
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    negotiatedMtu = mtu
                    Diagnostics.log("BLE: MTU=$mtu, discovering services…")
                }
                g.discoverServices()
            }
        }

        @SuppressLint("MissingPermission")
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            bleHandler.post {
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    reportError(withPairingHint("Ошибка поиска сервисов (status=$status)", status))
                    setState(BLEState.Disconnected)
                    mainHandler.post { onConnectionChanged?.invoke(false) }
                    return@post
                }
                val service = g.getService(SERVICE_UUID)
                if (service == null) {
                    Diagnostics.log("MeshClient: Meshtastic service not found")
                    setState(BLEState.Disconnected)
                    mainHandler.post { onConnectionChanged?.invoke(false) }
                    return@post
                }
                val chars = service.characteristics
                toRadioChar = chars?.find { it.uuid == TO_RADIO_UUID }
                val newChar = chars?.find { it.uuid == FROM_RADIO_UUID }
                val legacyChar = chars?.find { it.uuid == FROM_RADIO_LEGACY_UUID }
                fromRadioChar = newChar ?: legacyChar
                fromRadioLegacy = newChar == null && legacyChar != null
                fromNumChar = chars?.find { it.uuid == FROM_NUM_UUID }

                if (toRadioChar == null || fromRadioChar == null) {
                    Diagnostics.log(
                        "MeshClient: required characteristics not found " +
                            "(toradio=${toRadioChar != null}, fromradio=${fromRadioChar != null}, " +
                            "fromnum=${fromNumChar != null})"
                    )
                    setState(BLEState.Disconnected)
                    mainHandler.post { onConnectionChanged?.invoke(false) }
                    return@post
                }
                Diagnostics.log(
                    "MeshClient: GATT ready (fromradio=" +
                        "${if (fromRadioLegacy) "legacy/notify" else "new/read"}, " +
                        "fromnum=${fromNumChar != null})"
                )

                // FromNum: notify-сигнал о новых пакетах
                fromNumChar?.let { enableNotifications(g, it) }
                // Старая прошивка: notify на самом FromRadio
                if (fromRadioLegacy) fromRadioChar?.let { enableNotifications(g, it) }

                setState(BLEState.Connected)
                mainHandler.post { onConnectionChanged?.invoke(true) }
                // Первый read намеренно НЕ запускаем сразу: прошивка блокирует
                // onRead до ~20с при пустой очереди; дамп подхватим по notify
                // FromNum или пробником (раз в 4с).
                scheduleProbe()
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicRead(
            g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int,
        ) {
            bleHandler.post {
                if (characteristic.uuid == FROM_RADIO_UUID) {
                    readInFlight = false
                    readStartedAt = 0
                }
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    // Обычно это разрыв соединения; останавливаем цикл чтения
                    reportError(withPairingHint("Ошибка чтения FromRadio (status=$status)", status))
                    wantDrain = false
                    return@post
                }
                val data = characteristic.value ?: return@post
                if (data.isEmpty()) {
                    // Очередь FromRadio пуста
                    Diagnostics.log("MeshClient: FromRadio read: empty (queue drained)")
                    finishDrain()
                    return@post
                }
                if (data.size <= 24) {
                    // Маленькие чтения — аномальные (NONE-события/спецпакеты):
                    // логируем hex для диагностики
                    val hex = data.take(24).joinToString(" ") { String.format("%02x", it) }
                    Diagnostics.log("MeshClient: FromRadio read: ${data.size} bytes: $hex")
                } else {
                    Diagnostics.log("MeshClient: FromRadio read: ${data.size} bytes")
                }
                mainHandler.post { onFromRadioData?.invoke(data) }
                // Читаем дальше, пока не получим пустой пакет
                drainStep()
            }
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt, characteristic: BluetoothGattCharacteristic,
        ) {
            bleHandler.post {
                if (characteristic.uuid == FROM_NUM_UUID) {
                    // Сигнал «есть данные» — продолжаем дренаж
                    kickReadLoop()
                    return@post
                }
                if (fromRadioLegacy && characteristic.uuid == FROM_RADIO_LEGACY_UUID) {
                    val data = characteristic.value ?: return@post
                    if (data.isEmpty()) return@post
                    Diagnostics.log("MeshClient: FromRadio notify: ${data.size} bytes")
                    mainHandler.post { onFromRadioData?.invoke(data) }
                }
            }
        }

        @SuppressLint("MissingPermission")
        override fun onCharacteristicWrite(
            g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int,
        ) {
            bleHandler.post {
                if (status == BluetoothGatt.GATT_SUCCESS &&
                    characteristic.uuid == TO_RADIO_UUID
                ) {
                    Diagnostics.log("MeshClient: ToRadio chunk written OK")
                    // Успешно записанный чанк убираем из очереди (при false
                    // чанк оставался на месте — повтор через WRITE_RETRY_MS)
                    if (pendingChunks.isNotEmpty()) pendingChunks.removeFirst()
                    writePendingChunk()
                } else {
                    reportError(withPairingHint("Ошибка записи ToRadio (status=$status)", status))
                    isWriting = false
                    pendingChunks.clear()
                    writeRetryCount = 0
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun enableNotifications(g: BluetoothGatt, char: BluetoothGattCharacteristic) {
        try {
            g.setCharacteristicNotification(char, true)
            val cccd = char.getDescriptor(UUID.fromString(CCCD_UUID)) ?: return
            cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            g.writeDescriptor(cccd)
        } catch (e: Exception) {
            Diagnostics.log("BLE: enableNotifications failed: ${e.message}")
        }
    }
}
