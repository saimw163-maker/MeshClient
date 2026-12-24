import Foundation
import CoreBluetooth

/// Шов BLE-транспорта сессии (B2: юнит-тесты macOS-сессии).
///
/// Единственная реальная реализация — MeshtasticBLE (CoreBluetooth);
/// FakeTransport в Tests/MeshCTests гоняет пайплайн
/// «байты → C-ядро → события → сессия» без живого радио — паритет с
/// Android pipeline-тестами (байты → JNI → C → JSON → сессия).
///
/// Поверхность — ровно то, что использует MeshSession: 5 колбэков +
/// 6 методов (см. `ble.` в MeshSession.swift).
public protocol MeshtasticTransport: AnyObject {
    var onFromRadioData: ((Data) -> Void)? { get set }
    var onConnectionChanged: ((Bool) -> Void)? { get set }
    var onDiscovered: (([DiscoveredDevice]) -> Void)? { get set }
    var onStateChanged: ((BLEState) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }

    func start()
    func startScanning()
    func stopScanning()
    func connect(_ device: DiscoveredDevice)
    func disconnect()
    func send(_ data: Data, onFailure: ((String) -> Void)?)
}

extension MeshtasticTransport {
    /// Удобство одноаргументной отправки: сессия в большинстве мест
    /// не использует onFailure (коллбэк ошибки записи — в sendToRadio).
    func send(_ data: Data) {
        send(data, onFailure: nil)
    }
}