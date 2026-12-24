import CoreBluetooth
import Foundation

/// Состояния BLE-подключения
public enum BLEState: String {
    case off          // Bluetooth выключен/недоступен
    case poweredOn    // адаптер включён, не сканируем
    case scanning
    case connecting
    case connected
    case disconnected
}

/// Найденное устройство
public struct DiscoveredDevice: Identifiable, Hashable {
    public let id: UUID            // CBPeripheral.identifier
    public let name: String
    public let rssi: Int
    public let peripheral: CBPeripheral

    public static func == (lhs: DiscoveredDevice, rhs: DiscoveredDevice) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// BLE-транспорт Meshtastic: сканирование, подключение, GATT-обмен,
/// цикл чтения FromRadio (read-based, как в актуальной прошивке 2.x).
///
/// GATT (сервис 6ba1b218-15a8-461f-9fa8-5dcae273eafd):
///  - ToRadio   f75c76d2-…  write (withResponse)
///  - FromRadio 2c55e69e-…  read (новая прошивка); legacy 8ba2bcc2-… с notify
///  - FromNum   ed9da18c-…  notify (сигнал "есть новые пакеты")
final class MeshtasticBLE: NSObject, MeshtasticTransport {

    // MARK: UUID

    static let serviceUUID = CBUUID(string: "6ba1b218-15a8-461f-9fa8-5dcae273eafd")
    static let toRadioUUID = CBUUID(string: "f75c76d2-129e-4dad-a1dd-7866124401e7")
    static let fromRadioUUID = CBUUID(string: "2c55e69e-4993-11ed-b878-0242ac120002")
    static let fromRadioLegacyUUID = CBUUID(string: "8ba2bcc2-ee02-4a96-9796-8f374aa2b4b3")
    static let fromNumUUID = CBUUID(string: "ed9da18c-a800-4f66-a670-aa7547e34453")

    // MARK: Callbacks (на bleQueue, кроме onDiscovered — на main)

    /// Полный пакет FromRadio
    var onFromRadioData: ((Data) -> Void)?
    /// true = соединение установлено и GATT готов
    var onConnectionChanged: ((Bool) -> Void)?
    /// Список найденных устройств (отсортирован по RSSI), вызывается на main
    var onDiscovered: (([DiscoveredDevice]) -> Void)?
    /// Смена состояния
    var onStateChanged: ((BLEState) -> Void)?
    /// Ошибка BLE-операции с человекочитаемым описанием ( pairing-проблемы помечаются отдельно)
    var onError: ((String) -> Void)?

    // MARK: State

    private let bleQueue = DispatchQueue(label: "meshclient.ble")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var toRadioChar: CBCharacteristic?
    private var fromRadioChar: CBCharacteristic?
    private var fromNumChar: CBCharacteristic?

    private var discovered: [UUID: DiscoveredDevice] = [:]
    private var state: BLEState = .off {
        didSet { if state != oldValue { onStateChanged?(state) } }
    }

    // Очередь записи ToRadio: один пакет за раз (writeWithResponse),
    // следующий — в didWriteValue. Пишем ЦЕЛИКОМ: прошивка трактует каждый
    // GATT write как отдельный ToRadio и не склеивает фрагменты (PhoneAPI:
    // «ignore malformed toradio»), поэтому фрагментация пакета больше лимита
    // молча теряла бы его — вместо этого сообщаем об ошибке (onFailure).
    private var writeQueue: [(data: Data, onFailure: ((String) -> Void)?)] = []
    private var isWriting = false
    /// onFailure пакета, который пишется сейчас (для didWriteValueFor)
    private var inFlightWriteFailure: ((String) -> Void)?

    // Цикл чтения FromRadio: читаем, пока не получим пустой ответ.
    private var wantDrain = false
    // Один read за раз (ATT — одна outstanding-операция)
    private var readInFlight = false
    // Момент запуска текущего read — для watchdog'а зависших операций
    private var readStartedAt: Date?
    // Если read не ответил за это время — считаем его зависшим и сбрасываем флаг
    private let readTimeout: TimeInterval = 8
    // Периодический read-пробник: восстановление потока, если notify FromNum
    // потерялся (прошивка может блокировать onRead до ~20 сек при пустой очереди)
    private var probeScheduled = false

    // MARK: Public API

    func start() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.bleQueue)
            }
        }
    }

    func stop() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central else { return }
            central.stopScan()
            if let p = self.peripheral {
                central.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.state = .off
        }
    }

    func startScanning() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central, central.state == .poweredOn else { return }
            Diagnostics.log("BLE: scanning started")
            self.discovered.removeAll()
            self.state = .scanning
            central.scanForPeripherals(withServices: [Self.serviceUUID],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            // Не сканируем вечно — через 20 секунд останавливаем
            self.bleQueue.asyncAfter(deadline: .now() + 20) { [weak self, weak central] in
                guard let self, let central, self.state == .scanning else { return }
                central.stopScan()
                self.state = .poweredOn
            }
        }
    }

    func stopScanning() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central else { return }
            central.stopScan()
            if self.state == .scanning { self.state = .poweredOn }
        }
    }

    func connect(_ device: DiscoveredDevice) {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central, central.state == .poweredOn else { return }
            central.stopScan()
            self.peripheral = device.peripheral
            device.peripheral.delegate = self
            self.failQueuedWrites("Новое подключение — очередь записи сброшена")
            self.isWriting = false
            self.inFlightWriteFailure = nil
            self.wantDrain = false
            self.state = .connecting
            central.connect(device.peripheral,
                            options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
        }
    }

    func disconnect() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central, let p = self.peripheral else { return }
            central.cancelPeripheralConnection(p)
        }
    }

    /// Отправка сериализованного ToRadio.
    /// `onFailure` (вызывается на bleQueue) — пакет не помещается в лимит
    /// BLE или запись не удалась; сессия помечает сообщение «ошибка»
    /// вместо вечного «⏳».
    func send(_ data: Data, onFailure: ((String) -> Void)? = nil) {
        bleQueue.async { [weak self] in
            guard let self, self.toRadioChar != nil else {
                Diagnostics.log("MeshClient: ToRadio dropped (toRadioChar == nil), \(data.count) bytes")
                onFailure?("Рация не подключена (BLE)")
                return
            }
            Diagnostics.log("MeshClient: ToRadio queued, \(data.count) bytes")
            self.writeQueue.append((data, onFailure))
            self.pumpWriteQueue()
            self.kickReadLoop()
        }
    }

    // MARK: Write path

    private func pumpWriteQueue() {
        guard !isWriting, !writeQueue.isEmpty,
              peripheral != nil, toRadioChar != nil else { return }
        isWriting = true
        writeNext()
    }

    private func writeNext() {
        guard isWriting else { return }
        guard let p = peripheral, let char = toRadioChar else {
            isWriting = false
            inFlightWriteFailure = nil
            failQueuedWrites("BLE-соединение закрыто")
            return
        }
        guard !writeQueue.isEmpty else {
            isWriting = false
            inFlightWriteFailure = nil
            return
        }
        let item = writeQueue.removeFirst()
        let limit = p.maximumWriteValueLength(for: .withResponse)
        guard item.data.count <= limit else {
            // Фрагментация запрещена (прошивка не склеивает write'ы) —
            // пакет не влезает: честная ошибка вместо тихой потери
            let reason = "Сообщение не помещается в BLE-пакет (\(item.data.count) > \(limit) байт) — уменьшите текст или подключитесь при большем MTU"
            Diagnostics.log("MeshClient: ToRadio rejected by size limit: \(reason)")
            emitError(reason)
            item.onFailure?(reason)
            writeNext() // остальные пакеты очереди пробуем дальше
            return
        }
        inFlightWriteFailure = item.onFailure
        p.writeValue(item.data, for: char, type: .withResponse)
    }

    /// Сообщить владельцам всех пакетов очереди (не отправленных) о сбое
    private func failQueuedWrites(_ reason: String) {
        let queued = writeQueue
        writeQueue.removeAll()
        inFlightWriteFailure = nil
        for item in queued { item.onFailure?(reason) }
    }

    // MARK: Read path

    /// Запустить/продолжить цикл чтения FromRadio
    private func kickReadLoop() {
        wantDrain = true
        drainStep()
    }

    private func drainStep() {
        // Read-цикл поддерживается только новой прошивкой (UUID 2c55e69e…);
        // legacy-характеристика работает через notify
        // Watchdog: если предыдущий read завис (CoreBluetooth молча отбросил
        // таймаутнувшуюся ATT-операцию), сбрасываем флаг, иначе поток умирает навсегда
        if readInFlight, let started = readStartedAt,
           Date().timeIntervalSince(started) > readTimeout {
            Diagnostics.log("BLE: read watchdog — сбрасываю зависший readInFlight")
            readInFlight = false
        }
        guard wantDrain, !readInFlight,
              fromRadioChar?.uuid == Self.fromRadioUUID,
              let p = peripheral, let char = fromRadioChar else { return }
        readInFlight = true
        readStartedAt = Date()
        p.readValue(for: char)
    }

    private func finishDrain() {
        wantDrain = false
        readInFlight = false
    }

    /// Периодический пробник чтения (раз в 4 сек), пока соединение живо:
    /// гарантированно подхватывает пакеты, даже если notify FromNum не пришёл
    private func scheduleProbe() {
        guard !probeScheduled else { return }
        probeScheduled = true
        bleQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            self.probeScheduled = false
            // Пробник живёт, пока жив перифериал; цепочка не обрывается
            guard self.peripheral != nil else { return }
            if self.state == .connected,
               self.fromRadioChar?.uuid == Self.fromRadioUUID {
                self.kickReadLoop()
            }
            self.scheduleProbe()
        }
    }

    /// Сообщить об ошибке наверх; типовые ошибки спаривания/шифрования
    /// (в т.ч. знаменитый код 133) помечаем подсказкой.
    private func reportError(_ error: Error, context: String) {
        let ns = error as NSError
        let text = ns.localizedDescription
        let lower = text.lowercased()
        let pairingIssue = ns.code == 133 || ns.code == 2 || ns.code == 8 || ns.code == 9
            || lower.contains("pairing")
            || lower.contains("authentication")
            || lower.contains("encryption")
        var message = "\(context): \(text) (код \(ns.code))"
        if pairingIssue {
            message += ". Похоже на ошибку спаривания: удалите устройство в настройках Bluetooth и подключитесь заново"
        }
        emitError(message)
    }

    /// единая точка сообщений об ошибках транспорта (лог + onError)
    private func emitError(_ message: String) {
        Diagnostics.log("MeshClient BLE error — \(message)")
        onError?(message)
    }
}

// MARK: - CBCentralManagerDelegate

extension MeshtasticBLE: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // Сырые значения CBManagerState: 0=unknown, 1=resetting,
        // 2=unsupported, 3=unauthorized, 4=poweredOn, 5=poweredOff
        // (ранняя расшифровка «0=off, 1=on» была неверна — находка Фазы 0)
        Diagnostics.log("BLE: central state = \(central.state.rawValue) (0=unknown, 1=resetting, 2=unsupported, 3=unauthorized, 4=poweredOn, 5=poweredOff)")
        switch central.state {
        case .poweredOn:
            state = .poweredOn
        case .poweredOff, .unsupported, .unauthorized, .resetting:
            // Явный лог: ранние пути перехода в off не логировались —
            // тихий переход (дыра диагностики инцидента poweredOff 23.12)
            Diagnostics.log("BLE: Bluetooth недоступен (rawState=\(central.state.rawValue)) — соединение разорвано")
            state = .off
            onConnectionChanged?(false)
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rawName = peripheral.name
            ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? ""
        let name = rawName.isEmpty
            ? "Meshtastic \(peripheral.identifier.uuidString.prefix(8))"
            : rawName
        let device = DiscoveredDevice(id: peripheral.identifier,
                                      name: name.trimmingCharacters(in: .whitespaces),
                                      rssi: RSSI.intValue,
                                      peripheral: peripheral)
        discovered[device.id] = device
        let sorted = Array(discovered.values).sorted { $0.rssi > $1.rssi }
        DispatchQueue.main.async { [weak self] in
            self?.onDiscovered?(sorted)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Diagnostics.log("BLE: connected to \(peripheral.name ?? "?"), discovering services…")
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Diagnostics.log("BLE: didFailToConnect: \(error?.localizedDescription ?? "no error")")
        if let error { reportError(error, context: "Не удалось подключиться") }
        state = .disconnected
        onConnectionChanged?(false)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Diagnostics.log("BLE: disconnected: \(error?.localizedDescription ?? "no error")")
        wantDrain = false
        readInFlight = false
        readStartedAt = nil
        isWriting = false
        if let cb = inFlightWriteFailure {
            inFlightWriteFailure = nil
            cb("Соединение разорвано до подтверждения записи ToRadio")
        }
        failQueuedWrites("Соединение разорвано")
        toRadioChar = nil
        fromRadioChar = nil
        fromNumChar = nil
        if let error { reportError(error, context: "Соединение разорвано") }
        state = .disconnected
        onConnectionChanged?(false)
    }
}

// MARK: - CBPeripheralDelegate

extension MeshtasticBLE: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            reportError(error, context: "Ошибка поиска сервисов")
            state = .disconnected
            onConnectionChanged?(false)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            Diagnostics.log("MeshClient: Meshtastic service not found")
            state = .disconnected
            onConnectionChanged?(false)
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { return }
        let chars = service.characteristics ?? []
        toRadioChar = chars.first(where: { $0.uuid == Self.toRadioUUID })
        fromRadioChar = chars.first(where: { $0.uuid == Self.fromRadioUUID })
            ?? chars.first(where: { $0.uuid == Self.fromRadioLegacyUUID })
        fromNumChar = chars.first(where: { $0.uuid == Self.fromNumUUID })

        guard toRadioChar != nil, fromRadioChar != nil else {
            Diagnostics.log("MeshClient: required characteristics not found (toradio=\(toRadioChar != nil), fromradio=\(fromRadioChar != nil), fromnum=\(fromNumChar != nil))")
            state = .disconnected
            onConnectionChanged?(false)
            return
        }
        Diagnostics.log("MeshClient: GATT ready (fromradio=\(fromRadioChar?.uuid == Self.fromRadioUUID ? "new/read" : "legacy/notify"), fromnum=\(fromNumChar != nil))")

        // FromNum: notify-сигнал о новых пакетах
        if let fromNumChar,
           fromNumChar.properties.contains(.notify) || fromNumChar.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: fromNumChar)
        }
        // Старая прошивка: notify на самом FromRadio
        if let fromRadioChar,
           fromRadioChar.uuid == Self.fromRadioLegacyUUID,
           fromRadioChar.properties.contains(.notify) || fromRadioChar.properties.contains(.indicate) {
            peripheral.setNotifyValue(true, for: fromRadioChar)
        }

        state = .connected
        onConnectionChanged?(true)
        // Первый read намеренно НЕ запускаем сразу: прошивка блокирует onRead
        // до ~20 сек при пустой очереди, а наш write (want_config_id) стоит в
        // очереди ATT за этим read. Дамп конфигурации подхватим по notify
        // FromNum или пробником (раз в 4 сек).
        scheduleProbe()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == Self.fromRadioUUID {
            readInFlight = false
            readStartedAt = nil
        }
        if error != nil {
            // Обычно это разрыв соединения — обработает didDisconnectPeripheral;
            // останавливаем цикл чтения, чтобы не спамить ошибками
            if let error { reportError(error, context: "Ошибка чтения FromRadio") }
            wantDrain = false
            return
        }

        if characteristic.uuid == Self.fromNumUUID {
            // Сигнал "есть данные" — продолжаем дренаж
            kickReadLoop()
            return
        }

        let isLegacy = characteristic.uuid == Self.fromRadioLegacyUUID
        guard (characteristic.uuid == Self.fromRadioUUID || isLegacy),
              let data = characteristic.value else { return }

        if data.isEmpty {
            // Очередь FromRadio пуста
            Diagnostics.log("MeshClient: FromRadio read: empty (queue drained)")
            if !isLegacy { finishDrain() }
            return
        }

        if data.count <= 24 {
            // Маленькие чтения — аномальные (NONE-события/спецпакеты):
            // логируем hex для диагностики
            let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
            Diagnostics.log("MeshClient: FromRadio read: \(data.count) bytes: \(hex)")
        } else {
            Diagnostics.log("MeshClient: FromRadio read: \(data.count) bytes")
        }
        onFromRadioData?(data)

        if !isLegacy {
            // Читаем дальше, пока не получим пустой пакет
            drainStep()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if error == nil, characteristic.uuid == Self.toRadioUUID {
            Diagnostics.log("MeshClient: ToRadio written OK")
            inFlightWriteFailure = nil
            writeNext()
        } else {
            if let error { reportError(error, context: "Ошибка записи ToRadio") }
            let cb = inFlightWriteFailure
            inFlightWriteFailure = nil
            isWriting = false
            cb?("Запись ToRadio не удалась — сообщение не отправлено")
            failQueuedWrites("Очередь записи сброшена после ошибки")
        }
    }
}
