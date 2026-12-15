package org.meshtastic.meshclient

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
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

    // Цикл чтения FromRadio: читаем, пока не получим пустой ответ
    private var wantDrain = false
    private var readInFlight = false
    private var readStartedAt = 0L
    private var probeScheduled = false

    // MARK: Public API

    @SuppressLint("MissingPermission")
    fun start() {
        bleHandler.post {
            val ad = adapter
            if (ad == null) {
                setState(BLEState.Off)
                return@post
            }
            setState(if (ad.isEnabled) BLEState.PoweredOn else BLEState.Off)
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
            val ad = adapter ?: return@post
            if (!ad.isEnabled) return@post
            Diagnostics.log("BLE: scanning started")
            discovered.clear()
            setState(BLEState.Scanning)
            val scanner = ad.bluetoothLeScanner ?: return@post
            val filters = listOf(
                ScanFilter.Builder().setServiceUuid(ParcelUuid(SERVICE_UUID)).build()
            )
            val settings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                .build()
            try {
                scanner.startScan(filters, settings, scanCallback)
            } catch (e: SecurityException) {
                reportError("Разрешение на скан BLE: ${e.message}")
            }
            // Не сканируем вечно — через 20 секунд останавливаем
            bleHandler.postDelayed({
                if (state == BLEState.Scanning) {
                    stopScanInternal()
                    setState(BLEState.PoweredOn)
                }
            }, SCAN_TIMEOUT_MS)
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
        connectInternal(device.device, device.name)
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
            connectInternal(device, device.name ?: address)
        }
    }

    @SuppressLint("MissingPermission")
    private fun connectInternal(device: android.bluetooth.BluetoothDevice, name: String) {
        bleHandler.post {
            try {
                stopScanInternal()
                resetConnectionState()
                gatt = device.connectGatt(
                    context, false, gattCallback, android.bluetooth.BluetoothDevice.TRANSPORT_LE
                )
                setState(BLEState.Connecting)
                Diagnostics.log("BLE: connecting to $name (${device.address})")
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
        bleHandler.post { gatt?.disconnect() }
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
        val chunk = pendingChunks.removeFirst()
        char.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        char.value = chunk
        val ok = g.writeCharacteristic(char)
        if (!ok) {
            Diagnostics.log("BLE: writeCharacteristic returned false")
            isWriting = false
            pendingChunks.clear()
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

    @SuppressLint("MissingPermission")
    private fun stopScanInternal() {
        try {
            adapter?.bluetoothLeScanner?.stopScan(scanCallback)
        } catch (_: Exception) {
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
                val rawName = (device.name ?: result.scanRecord?.deviceName ?: "").trim()
                val name = rawName.ifEmpty { "Meshtastic ${device.address.takeLast(8)}" }
                val discoveredDevice =
                    DiscoveredDevice(device.address, name, result.rssi, device)
                discovered[device.address] = discoveredDevice
                val sorted = discovered.values.sortedByDescending { it.rssi }
                mainHandler.post { onDiscovered?.invoke(sorted) }
            }
        }

        override fun onScanFailed(errorCode: Int) {
            Diagnostics.log("BLE: scan failed code=$errorCode")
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
                    Diagnostics.log("BLE: connected, requesting MTU…")
                    g.requestMtu(517)
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    Diagnostics.log("BLE: disconnected (status=$status)")
                    resetConnectionState()
                    try {
                        g.close()
                    } catch (_: Exception) {
                    }
                    if (gatt === g) gatt = null
                    setState(BLEState.Disconnected)
                    mainHandler.post { onConnectionChanged?.invoke(false) }
                }
            }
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
                    reportError("Ошибка поиска сервисов (status=$status)")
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
                    reportError("Ошибка чтения FromRadio (status=$status)")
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
                Diagnostics.log("MeshClient: FromRadio read: ${data.size} bytes")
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
                    writePendingChunk()
                } else {
                    reportError("Ошибка записи ToRadio (status=$status)")
                    isWriting = false
                    pendingChunks.clear()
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
