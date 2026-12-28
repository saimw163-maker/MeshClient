import Foundation
import MeshC
import MeshCEmulator
import MeshClientCore

// Паритет-харнесс: БД без шифрования at rest (долг D2) — харнесс герметичен
// (Keychain в прогоне не нужен); прод-путь — .keychain (дефолт ChatStore)
ChatStore.defaultEncryption = .none

// MARK: - Паритет-харнесс macOS (волна 1: docs/analysis/09 §3.1.4)

/// Прогоняет сценарии Tests/Scenarios/*.json через MeshSession.swift
/// (FakeTransport-шов B2) и сверяет снапшот состояния с золотым файлом
/// Tests/Scenarios/expected/<имя>.json. Золотые файлы — контракт паритета:
/// Android-раннер (ParityScenarioTest) сверяется с теми же файлами.
///
/// Запуск: swift run MeshCEmulatorTests [--update-golden] [имена...]
/// (без аргументов — все сценарии; --update-golden — перезаписать эталоны;
/// имена — подстроки имён файлов).

// MARK: FakeTransport (зеркало Tests/MeshCTests)

final class FakeTransport: MeshtasticTransport {
    var onFromRadioData: ((Data) -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?
    var onDiscovered: (([DiscoveredDevice]) -> Void)?
    var onStateChanged: ((BLEState) -> Void)?
    var onError: ((String) -> Void)?
    var sent: [Data] = []

    func start() {}
    func startScanning() {}
    func stopScanning() {}
    func connect(_ device: DiscoveredDevice) {}
    func disconnect() {}
    func send(_ data: Data, onFailure: ((String) -> Void)?) { sent.append(data) }

    func emitFromRadio(_ data: Data) { onFromRadioData?(data) }
    func emitConnection(_ connected: Bool) { onConnectionChanged?(connected) }
    func emitState(_ state: BLEState) { onStateChanged?(state) }
}

func pumpMain(_ seconds: Double = 0.05) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

/// Ручной планировщик (зеркало Tests/MeshCTests ManualScheduler и Android
/// ManualScheduler): задачи не фаерятся автоматически; fireNewerThan(mark)
/// фаерит незаcancelled-задачи с индексом >= mark. Действие сценария
/// fire_timeouts фаерит все накопленные таймауты (ACK 60 с / canned 10 с /
/// module 10 с — шов SessionScheduler B8).
@MainActor
final class ManualScheduler: SessionScheduler {
    private final class Item {
        let index: Int
        let block: @MainActor () -> Void
        var cancelled = false
        init(index: Int, block: @escaping @MainActor () -> Void) {
            self.index = index
            self.block = block
        }
    }
    private var pending: [Item] = []
    private var nextIndex = 0

    func mark() -> Int { nextIndex }

    func schedule(after seconds: TimeInterval,
                  _ block: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let item = Item(index: nextIndex, block: block)
        nextIndex += 1
        pending.append(item)
        return { [weak self] in
            guard let self else { return }
            item.cancelled = true
            self.pending.removeAll { $0 === item }
        }
    }

    /// Фаерит все накопленные задачи (fire_timeouts); перепланированные
    /// внутри фаера задачи ждут следующего вызова.
    func fireAll() {
        let toRun = pending.filter { !$0.cancelled && $0.index >= 0 }
        pending.removeAll { item in toRun.contains { $0 === item } }
        for item in toRun { item.block() }
    }
}

// MARK: Прогон сценария

struct ScenarioResult {
    let snapshot: String
    let toRadioCount: UInt32
}

/// Цикл раннера (паритет с ParityScenarioTest.kt):
/// доставка событий эмулятора сессии ↔ накопленный ToRadio → feed.
@MainActor
func runScenario(_ scenarioJSON: String) throws -> ScenarioResult {
    var emul: OpaquePointer? = nil
    var cErr = [CChar](repeating: 0, count: 256)
    guard meshc_emul_load(&emul, scenarioJSON, &cErr, cErr.count) else {
        throw NSError(domain: "emul", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: String(cString: cErr)])
    }
    defer { meshc_emul_free(emul) }

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshc-parity-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
    let ble = FakeTransport()
    let sched = ManualScheduler()
    let session = MeshSession(store: store, ble: ble, scheduler: sched)
    pumpMain()

    // Подключение: state + соединение (сессия шлёт want_config_id)
    ble.emitConnection(true)
    ble.emitState(.connected)
    pumpMain()

    var buf = [UInt8](repeating: 0, count: 4096)
    /// Сходимость: доставка событий ↔ feed ToRadio, пока есть прогресс.
    func drainLoop(_ label: String) throws {
        var iterations = 0
        while iterations < 200 {
            iterations += 1
            var progress = false

            // 1. Доставка событий эмулятора сессии
            while true {
                var e2 = [CChar](repeating: 0, count: 256)
                let kind = buf.withUnsafeMutableBufferPointer { ptr -> Int32 in
                    meshc_emul_next_event(emul, ptr.baseAddress!, ptr.count, &e2, e2.count)
                }
                if kind == MESHC_EMUL_NONE { break }
                if kind == MESHC_EMUL_BYTES {
                    let len = meshc_emul_last_event_len(emul)
                    guard len > 0, len <= buf.count else {
                        throw NSError(domain: "emul", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "next_event: длина события невалидна",
                        ])
                    }
                    ble.emitFromRadio(Data(buf[0..<Int(len)]))
                    pumpMain()
                } else if kind == MESHC_EMUL_DISCONNECT {
                    ble.emitConnection(false)
                    pumpMain()
                } else if kind == MESHC_EMUL_RECONNECT {
                    ble.emitConnection(true)
                    pumpMain()
                }
                progress = true
            }

            // 2. Накопленный ToRadio сессии → эмулятору
            if !ble.sent.isEmpty {
                var all = Data()
                for d in ble.sent { all.append(d) }
                ble.sent.removeAll()
                var e2 = [CChar](repeating: 0, count: 256)
                let ok = all.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    return meshc_emul_feed_to_radio(emul, base, raw.count, &e2, e2.count)
                }
                guard ok else {
                    throw NSError(domain: "emul", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: String(cString: e2)])
                }
                progress = true
                pumpMain()
            }

            if !progress { break }
        }
        pumpMain()
    }
    try drainLoop("initial")

    // Действия сессии (после сходимости): отправка/реакции/canned —
    // раннер-эквивалент UI-триггеров; ToRadio уходит в эмулятор
    // вторым drainLoop (авто-ACK сценария).
    if let actions = try scenarioActions(scenarioJSON), !actions.isEmpty {
        for action in actions {
            try runAction(action, session: session, ble: ble, sched: sched)
            pumpMain()
        }
        try drainLoop("after-actions")
    }

    // Финальная доставка (ответы на последний ToRadio)
    pumpMain()
    return ScenarioResult(snapshot: session.debugSnapshotJSON(),
                          toRadioCount: meshc_emul_to_radio_count(emul))
}

/// Разбор top-level "actions" сценария (Foundation JSON; Android-раннер
/// зеркалит org.json-разбором — контракт в Tests/Scenarios/README.md).
func scenarioActions(_ json: String) throws -> [[String: Any]]? {
    guard let data = json.data(using: .utf8),
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let actions = root["actions"] as? [[String: Any]] else { return nil }
    return actions
}

/// Выполнение действия сессии (зеркало ParityScenarioTest.kt runAction).
@MainActor
func runAction(_ action: [String: Any], session: MeshSession, ble: FakeTransport,
               sched: ManualScheduler) throws {
    guard let type = action["type"] as? String else {
        throw NSError(domain: "action", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "действие без type",
        ])
    }
    switch type {
    case "fire_timeouts":
        // Фаер всех накопленных таймаутов сессии (ACK/canned/module —
        // шов SessionScheduler B8): сценарии 13/14
        sched.fireAll()
    case "disconnect":
        // Уровень транспорта: обрыв соединения. Паритет с MeshtasticBLE:
        // peripheralDidDisconnect → onConnectionChanged(false) + state
        // = .disconnected (иначе снапшот connected расходился бы с Android,
        // где handleConnectionChanged(false) ставит connected=false сам)
        ble.emitConnection(false)
        ble.emitState(.disconnected)
    case "reconnect":
        // Уровень транспорта: восстановление (сессия: handleConnectionChanged(true)
        // → nodes.removeAll + want_config → повторный дамп эмулятора)
        ble.emitConnection(true)
        ble.emitState(.connected)
    case "send_text_node":
        guard let node = action["node"] as? UInt32, let text = action["text"] as? String else {
            throw NSError(domain: "action", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "send_text_node: node/text обязательны",
            ])
        }
        let reply = action["reply_id"] as? UInt32
        session.sendText(to: node, text: text, replyToID: reply)
    case "send_text_channel":
        guard let channel = action["channel"] as? Int32, let text = action["text"] as? String else {
            throw NSError(domain: "action", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "send_text_channel: channel/text обязательны",
            ])
        }
        let reply = action["reply_id"] as? UInt32
        session.sendText(toChannel: channel, text: text, replyToID: reply)
    case "send_reaction_node":
        guard let node = action["node"] as? UInt32, let emoji = action["emoji"] as? String,
              let target = action["target"] as? UInt32 else {
            throw NSError(domain: "action", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "send_reaction_node: node/emoji/target обязательны",
            ])
        }
        session.sendReaction(toNode: node, emoji: emoji, targetPacketID: target)
    case "send_reaction_channel":
        guard let channel = action["channel"] as? Int32, let emoji = action["emoji"] as? String,
              let target = action["target"] as? UInt32 else {
            throw NSError(domain: "action", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "send_reaction_channel: channel/emoji/target обязательны",
            ])
        }
        session.sendReaction(toChannel: channel, emoji: emoji, targetPacketID: target)
    case "refresh_canned":
        session.refreshCannedMessages()
    default:
        throw NSError(domain: "action", code: 6, userInfo: [
            NSLocalizedDescriptionKey: "неизвестное действие: \(type)",
        ])
    }
}

// MARK: Золотые файлы

/// Корень репозитория: Tests/MeshCEmulatorTests/main.swift → два уровня вверх
let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent() // MeshCEmulatorTests
    .deletingLastPathComponent() // Tests
    .deletingLastPathComponent() // корень
let scenariosDir = repoRoot.appendingPathComponent("Tests/Scenarios")
let expectedDir = scenariosDir.appendingPathComponent("expected")

func scenarioFiles(filter: [String]) -> [URL] {
    let files = ((try? FileManager.default.contentsOfDirectory(at: scenariosDir,
                                                               includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    if filter.isEmpty { return files }
    return files.filter { url in
        filter.contains { url.lastPathComponent.contains($0) }
    }
}

// MARK: Main

let args = Array(CommandLine.arguments.dropFirst())
let updateGolden = args.contains("--update-golden")
let filter = args.filter { !$0.hasPrefix("--") }

let files = scenarioFiles(filter: filter)
if files.isEmpty {
    print("НЕТ СЦЕНАРИЕВ в \(scenariosDir.path)")
    exit(1)
}
try? FileManager.default.createDirectory(at: expectedDir, withIntermediateDirectories: true)

var failures = 0
for file in files {
    let name = file.deletingPathExtension().lastPathComponent
    do {
        let json = try String(contentsOf: file, encoding: .utf8)
        let result = try MainActor.assumeIsolated { try runScenario(json) }
        let goldenURL = expectedDir.appendingPathComponent("\(name).json")
        if updateGolden {
            try result.snapshot.write(to: goldenURL, atomically: true, encoding: .utf8)
            print("GOLDEN  \(name) — записан (\(result.snapshot.count) байт)")
            continue
        }
        guard let golden = try? String(contentsOf: goldenURL, encoding: .utf8) else {
            failures += 1
            print("FAIL    \(name) — нет золотого файла (запустите --update-golden)")
            continue
        }
        if golden == result.snapshot {
            print("PASS    \(name)")
        } else {
            failures += 1
            print("FAIL    \(name) — расхождение снапшота:")
            print("  ожидалось: \(golden)")
            print("  получено:  \(result.snapshot)")
        }
    } catch {
        failures += 1
        print("ERROR   \(name) — \(error.localizedDescription)")
    }
}
print(failures == 0 ? "PARITY OK (\(files.count) сценариев)"
                    : "PARITY FAIL (\(failures) из \(files.count))")
exit(failures == 0 ? 0 : 1)
