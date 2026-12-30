// MeshCTests — автономный прогон тестов C-ядра (без XCTest: в CLT его нет).
// Запуск: swift run MeshCTests  (exit 0 = все тесты пройдены)

import Foundation
import MeshC
import MeshClientCore
import MeshtasticProto
import SwiftProtobuf
import CryptoKit
import SQLite3

// Юнит-тесты: БД без шифрования at rest (долг D2) — поведение как до D2
// (Keychain в тест-процессе недоступен/недетерминирован). D2-тесты
// контейнера передают encryption: .cipher(TestDbCipher(...)) явно.
// Прод-путь (MeshSession → ChatStore()) — .keychain (дефолт).
ChatStore.defaultEncryption = .none

// ---- Мини-харнес ----

var failures: [String] = []
var checksRun = 0

func check(_ condition: Bool, _ message: String, line: Int = #line) {
    checksRun += 1
    if !condition {
        failures.append("строка \(line): \(message)")
    }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ label: String, line: Int = #line) {
    checksRun += 1
    if a != b {
        failures.append("строка \(line): \(label): получено \(a), ожидалось \(b)")
    }
}

func runTest(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        print("  ✓ \(name)")
    } catch {
        failures.append("\(name): исключение \(error)")
        print("  ✗ \(name): \(error)")
    }
}

/// Детерминированный генератор для fuzz-тестов
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// Читает C-строку из события через аксессор (C-массивы в Swift — кортежи)
func evtString(_ cap: Int, _ body: (UnsafeMutablePointer<CChar>) -> Int) -> String {
    var buf = [Int8](repeating: 0, count: cap)
    let n = buf.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    return n > 0 ? String(cString: buf) : ""
}

// ---- Varint: golden vectors (ассемблерная реализация) ----

func testVarintGoldenVectors() {
    let vectors: [(UInt64, [UInt8])] = [
        (0, [0x00]),
        (1, [0x01]),
        (127, [0x7F]),
        (128, [0x80, 0x01]),
        (300, [0xAC, 0x02]),
        (16_383, [0xFF, 0x7F]),
        (16_384, [0x80, 0x80, 0x01]),
        (268_435_455, [0xFF, 0xFF, 0xFF, 0x7F]),       // 2^28-1 → 28 бит → 4 байта
        (268_435_456, [0x80, 0x80, 0x80, 0x80, 0x01]), // 2^28 → 29 бит → 5 байт
        (UInt64.max, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]),
    ]
    for (value, expected) in vectors {
        var out = [UInt8](repeating: 0, count: 12)
        let n = out.withUnsafeMutableBufferPointer {
            meshc_varint_encode(value, $0.baseAddress!)
        }
        expectEqual(Int(n), expected.count, "asm encode length for \(value)")
        expectEqual(Array(out.prefix(Int(n))), expected, "asm encode for \(value)")

        var decoded: UInt64 = 0
        let dn = out.withUnsafeBufferPointer {
            meshc_varint_decode($0.baseAddress!, Int(n), &decoded)
        }
        expectEqual(Int(dn), expected.count, "asm decode length for \(value)")
        expectEqual(decoded, value, "asm roundtrip for \(value)")
    }
}

// ---- Varint: fuzz ассемблер vs C-референс ----

func testVarintAsmMatchesReference() {
    var rng = SplitMix64(seed: 0xC0FFEE)
    var outA = [UInt8](repeating: 0, count: 12)
    var outB = [UInt8](repeating: 0, count: 12)

    for i in 0..<200_000 {
        // Первые 70 итераций — степени двойки и границы, остальные — случайные
        let value: UInt64 = i < 70
            ? (i < 64 ? (1 << UInt64(i)) : (UInt64.max - UInt64(i - 63)))
            : rng.next()

        outA = [UInt8](repeating: 0xAB, count: 12)
        outB = [UInt8](repeating: 0xCD, count: 12)
        let nA = outA.withUnsafeMutableBufferPointer {
            meshc_varint_encode(value, $0.baseAddress!)
        }
        let nB = outB.withUnsafeMutableBufferPointer {
            meshc_varint_encode_ref(value, $0.baseAddress!)
        }
        expectEqual(nA, nB, "encode length mismatch for \(value)")
        expectEqual(Array(outA.prefix(Int(nA))), Array(outB.prefix(Int(nB))),
                    "encode bytes mismatch for \(value)")

        var decA: UInt64 = 0
        var decB: UInt64 = 0
        let dA = outA.withUnsafeBufferPointer {
            meshc_varint_decode($0.baseAddress!, Int(nA), &decA)
        }
        let dB = outB.withUnsafeBufferPointer {
            meshc_varint_decode_ref($0.baseAddress!, Int(nB), &decB)
        }
        expectEqual(dA, nA, "asm decode length for \(value)")
        expectEqual(dB, nB, "ref decode length for \(value)")
        expectEqual(decA, value, "asm decode value for \(value)")
        expectEqual(decB, value, "ref decode value for \(value)")
    }
}

// ---- Varint: ошибки декодирования ----

func testVarintDecodeErrors() {
    var out: UInt64 = 0x1234

    let empty: [UInt8] = []
    let n0 = empty.withUnsafeBufferPointer {
        meshc_varint_decode($0.baseAddress, 0, &out)
    }
    expectEqual(n0, 0, "empty input")

    let bad10 = [UInt8](repeating: 0x80, count: 10)
    let n1 = bad10.withUnsafeBufferPointer {
        meshc_varint_decode($0.baseAddress!, 10, &out)
    }
    expectEqual(n1, 0, "10 bytes with continuation")

    let bad11 = [UInt8](repeating: 0x80, count: 11)
    let n2 = bad11.withUnsafeBufferPointer {
        meshc_varint_decode($0.baseAddress!, 11, &out)
    }
    expectEqual(n2, 0, "11 bytes")

    let ok10: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]
    var v: UInt64 = 0
    let n3 = ok10.withUnsafeBufferPointer {
        meshc_varint_decode($0.baseAddress!, 10, &v)
    }
    expectEqual(n3, 10, "valid 10 bytes length")
    expectEqual(v, UInt64.max, "valid 10 bytes value")
}

// ---- Кросс-валидация кодирования: MeshC → SwiftProtobuf ----

func testWantConfigIdCrossValidation() throws {
    var buf = [UInt8](repeating: 0, count: 64)
    let n = buf.withUnsafeMutableBufferPointer {
        meshc_enc_want_config_id($0.baseAddress!, $0.count, 0xDEADBEEF)
    }
    check(n > 0, "want_config_id encoded")

    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.wantConfigID(let id))? = toRadio.payloadVariant else {
        failures.append("want_config_id: ожидали want_config_id")
        return
    }
    expectEqual(id, UInt32(0xDEADBEEF), "want_config_id value")
}

func testTextMessageCrossValidation() throws {
    let text = "Привет, mesh! 🌿 Test 123"
    let packetID: UInt32 = 42
    let dest: UInt32 = 0x12345678
    let textBytes = Array(text.utf8)
    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))

    let n = textBytes.withUnsafeBufferPointer { bytes -> Int in
        var msg = MeshcTextMessage()
        msg.packet_id = packetID
        msg.to = dest
        msg.channel = 1
        msg.text = bytes.baseAddress
        msg.text_len = bytes.count
        msg.want_ack = true
        msg.hop_limit = 3
        return buf.withUnsafeMutableBufferPointer {
            Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
        }
    }
    check(n > 0, "text message encoded")

    // MeshC-байты разбираются SwiftProtobuf-ом
    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("text: ожидали packet")
        return
    }
    expectEqual(pkt.id, packetID, "pkt.id")
    expectEqual(pkt.to, dest, "pkt.to")
    expectEqual(pkt.channel, UInt32(1), "pkt.channel")
    check(pkt.wantAck, "pkt.want_ack")
    expectEqual(pkt.hopLimit, UInt32(3), "pkt.hop_limit")
    expectEqual(pkt.decoded.portnum, PortNum.textMessageApp, "pkt.portnum")
    expectEqual(String(data: pkt.decoded.payload, encoding: .utf8), text, "pkt payload text")

    // Обратное направление: Swift-байты разбираются MeshC-ем
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let swiftBytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = swiftBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, swiftBytes.count, &evt)
    }
    check(ok, "MeshC decode of Swift bytes")
    expectEqual(evt.pkt_id, packetID, "evt.pkt_id")
    expectEqual(evt.pkt_to, dest, "evt.pkt_to")
    expectEqual(evt.pkt_channel, UInt32(1), "evt.pkt_channel")
    expectEqual(evt.pkt_portnum, UInt32(MESHC_PORT_TEXT_MESSAGE), "evt.pkt_portnum")
    let payload = Data(bytes: evt.pkt_payload!, count: evt.pkt_payload_len)
    expectEqual(String(data: payload, encoding: .utf8), text, "evt payload text")
}

func testBroadcastTextMessageCrossValidation() throws {
    let textBytes = Array("group".utf8)
    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
    let n = textBytes.withUnsafeBufferPointer { bytes -> Int in
        var msg = MeshcTextMessage()
        msg.packet_id = 7
        msg.to = MESHC_BROADCAST_ADDR
        msg.channel = 0
        msg.text = bytes.baseAddress
        msg.text_len = bytes.count
        msg.want_ack = false
        msg.hop_limit = 3
        return buf.withUnsafeMutableBufferPointer {
            Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
        }
    }
    check(n > 0, "broadcast encoded")
    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("broadcast: ожидали packet")
        return
    }
    expectEqual(pkt.to, MESHC_BROADCAST_ADDR, "broadcast to")
    check(!pkt.wantAck, "broadcast no ack")
    expectEqual(pkt.channel, UInt32(0), "broadcast channel")
}

func testAdminSetChannelCrossValidation() throws {
    let name = "LongFast"
    let psk = Data((0..<32).map { UInt8($0 * 7 + 1) })
    let nameBytes = Array(name.utf8)
    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))

    let n = nameBytes.withUnsafeBufferPointer { nameBuf -> Int in
        psk.withUnsafeBytes { pskBytes -> Int in
            var ch = MeshcAdminChannel()
            ch.packet_id = 99
            ch.index = 2
            ch.name = nameBuf.baseAddress
            ch.name_len = nameBuf.count
            ch.psk = pskBytes.bindMemory(to: UInt8.self).baseAddress
            ch.psk_len = pskBytes.count
            ch.role = 2
            return buf.withUnsafeMutableBufferPointer {
                Int(meshc_enc_admin_set_channel($0.baseAddress!, $0.count, 3148439428, &ch))
            }
        }
    }
    check(n > 0, "admin set_channel encoded")

    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("admin: ожидали packet")
        return
    }
    expectEqual(pkt.id, UInt32(99), "admin pkt.id")
    expectEqual(pkt.to, UInt32(3148439428), "admin pkt.to")
    expectEqual(pkt.decoded.portnum, PortNum.adminApp, "admin portnum")
    check(pkt.decoded.wantResponse, "admin wantResponse")

    let admin = try AdminMessage(serializedBytes: pkt.decoded.payload)
    guard case .some(.setChannel(let channel))? = admin.payloadVariant else {
        failures.append("admin: ожидали set_channel")
        return
    }
    expectEqual(channel.index, Int32(2), "channel.index")
    expectEqual(channel.role, Channel.Role.secondary, "channel.role")
    expectEqual(channel.settings.name, name, "channel.name")
    expectEqual(channel.settings.psk, psk, "channel.psk")
}

// ---- Кросс-валидация декодирования: SwiftProtobuf → MeshC ----

func testDecodeMyInfoNodeInfoChannelConfig() throws {
    var myInfo = MyNodeInfo()
    myInfo.myNodeNum = 3148439428
    myInfo.rebootCount = 7
    myInfo.nodedbCount = 42
    var frMy = FromRadio()
    frMy.payloadVariant = .myInfo(myInfo)

    var user = User()
    user.id = "!a1b2c3d4"
    user.longName = "hbb_5f84"
    user.shortName = "HB"
    var nodeInfo = NodeInfo()
    nodeInfo.num = 463725936
    nodeInfo.user = user
    nodeInfo.channel = 1
    nodeInfo.lastHeard = 1234567
    var frNode = FromRadio()
    frNode.payloadVariant = .nodeInfo(nodeInfo)

    var settings = ChannelSettings()
    settings.name = "LongFast"
    settings.psk = Data([1, 2, 3, 4])
    var channel = Channel()
    channel.index = 1
    channel.settings = settings
    channel.role = .secondary
    var frChannel = FromRadio()
    frChannel.payloadVariant = .channel(channel)

    var frComplete = FromRadio()
    frComplete.payloadVariant = .configCompleteID(0xFEEDFACE)

    var btConfig = Config.BluetoothConfig()
    btConfig.mode = .randomPin
    var config = Config()
    config.payloadVariant = .bluetooth(btConfig)
    var frConfig = FromRadio()
    frConfig.payloadVariant = .config(config)

    var metadata = DeviceMetadata()
    metadata.firmwareVersion = "2.7.19.a13d0a4"
    var frMeta = FromRadio()
    frMeta.payloadVariant = .metadata(metadata)

    func decode(_ fr: FromRadio) throws -> MeshcFromRadioEvent {
        let bytes = [UInt8](try fr.serializedData())
        var evt = MeshcFromRadioEvent()
        let ok = bytes.withUnsafeBufferPointer {
            meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
        }
        check(ok, "decode \(fr.payloadVariant != nil)")
        return evt
    }

    var evt = try decode(frMy)
    expectEqual(evt.my_node_num, UInt32(3148439428), "my_node_num")
    expectEqual(evt.reboot_count, UInt32(7), "reboot_count")
    expectEqual(evt.nodedb_count, UInt32(42), "nodedb_count")

    evt = try decode(frNode)
    expectEqual(evt.node_num, UInt32(463725936), "node_num")
    expectEqual(evt.node_channel, UInt32(1), "node_channel")
    expectEqual(evt.last_heard, UInt32(1234567), "last_heard")
    expectEqual(evtString(64) { meshc_evt_long_name(&evt, $0, 64) }, "hbb_5f84", "long_name")
    expectEqual(evtString(16) { meshc_evt_short_name(&evt, $0, 16) }, "HB", "short_name")
    expectEqual(evtString(40) { meshc_evt_user_id(&evt, $0, 40) }, "!a1b2c3d4", "user_id")

    evt = try decode(frChannel)
    expectEqual(evt.ch_index, Int32(1), "ch_index")
    expectEqual(evt.ch_role, Int32(2), "ch_role")
    expectEqual(evtString(48) { meshc_evt_channel_name(&evt, $0, 48) }, "LongFast", "ch_name")
    var pskBuf = [UInt8](repeating: 0, count: 32)
    let pn = pskBuf.withUnsafeMutableBufferPointer { meshc_evt_psk(&evt, $0.baseAddress!, 32) }
    expectEqual(pn, 4, "psk length")
    expectEqual(Array(pskBuf.prefix(4)), [UInt8(1), 2, 3, 4], "psk bytes")

    evt = try decode(frComplete)
    expectEqual(evt.config_complete_id, UInt32(0xFEEDFACE), "config_complete_id")

    evt = try decode(frConfig)
    expectEqual(evt.bluetooth_mode, Int32(0), "bluetooth_mode (randomPin=0)")

    evt = try decode(frMeta)
    expectEqual(evtString(32) { meshc_evt_firmware_version(&evt, $0, 32) },
                "2.7.19.a13d0a4", "firmware_version")
}

func testReplyIdCrossValidation() throws {
    let textBytes = Array("reply!".utf8)
    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
    let n = textBytes.withUnsafeBufferPointer { bytes -> Int in
        var msg = MeshcTextMessage()
        msg.packet_id = 5
        msg.to = 1234
        msg.channel = 0
        msg.text = bytes.baseAddress
        msg.text_len = bytes.count
        msg.want_ack = true
        msg.hop_limit = 3
        msg.reply_id = 0xABCD1234
        msg.has_reply_id = true
        return buf.withUnsafeMutableBufferPointer {
            Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
        }
    }
    check(n > 0, "reply message encoded")

    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("reply: ожидали packet")
        return
    }
    expectEqual(pkt.decoded.replyID, UInt32(0xABCD1234), "decoded.replyID")

    // Обратное направление: Swift-байты с reply_id разбираются MeshC
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let swiftBytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = swiftBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, swiftBytes.count, &evt)
    }
    check(ok, "MeshC decode of reply bytes")
    expectEqual(evt.pkt_id, UInt32(5), "reply pkt.id")
}

func testDecodeRoutingError() throws {
    var routing = Routing()
    routing.variant = .errorReason(.noChannel)
    var data = DataMessage()
    data.portnum = .routingApp
    data.requestID = 555
    data.payload = try routing.serializedData()
    var pkt = MeshPacket()
    pkt.id = 777
    pkt.from = 463725936
    pkt.to = 3148439428
    pkt.decoded = data
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let bytes = [UInt8](try fr.serializedData())

    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "routing decode")
    expectEqual(evt.pkt_id, UInt32(777), "routing pkt.id")
    expectEqual(evt.pkt_from, UInt32(463725936), "routing pkt.from")
    expectEqual(evt.pkt_request_id, UInt32(555), "routing request_id")
    expectEqual(evt.pkt_portnum, UInt32(MESHC_PORT_ROUTING), "routing portnum")
    expectEqual(evt.routing_error, Int32(6), "routing error (NO_CHANNEL=6)")
}

func testDecodeUnknownFieldsAreSkipped() throws {
    var myInfo = MyNodeInfo()
    myInfo.myNodeNum = 111
    var fr = FromRadio()
    fr.payloadVariant = .myInfo(myInfo)
    var bytes = [UInt8](try fr.serializedData())
    // Дописываем незнакомое поле: field 99, varint, value 5
    // tag = (99 << 3) | 0 = 792 → varint(792) = [0x98, 0x06]
    bytes.append(contentsOf: [0x98, 0x06, 0x05])

    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "unknown-field decode")
    expectEqual(evt.my_node_num, UInt32(111), "my_node_num after unknown field")
}

// MARK: - Инкремент 2: расширенные поля MeshC-декодера

func testDecodeExtendedNodeInfo() throws {
    var pos = Position()
    pos.latitudeI = 532443100   // 53.24431
    pos.longitudeI = 501858300  // 50.18583
    pos.altitude = 150
    var metrics = DeviceMetrics()
    metrics.batteryLevel = 87
    metrics.voltage = Float(4.05)
    // Масштаб прошивки 2.7.x: проценты 0–100 (не доли 0–1) — как chUtil на живом узле
    metrics.channelUtilization = Float(6.158)
    var user = User()
    user.longName = "test-node"
    user.role = .router
    user.hwModel = .tloraV2
    var ni = NodeInfo()
    ni.num = 999
    ni.user = user
    ni.position = pos
    ni.hopsAway = 2
    ni.deviceMetrics = metrics
    ni.channel = 3
    ni.snr = 7.5
    var fr = FromRadio()
    fr.payloadVariant = .nodeInfo(ni)
    let bytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "decode extended nodeinfo")
    expectEqual(evt.node_num, UInt32(999), "node_num")
    check(evt.has_position && evt.has_latitude && evt.has_longitude, "position flags")
    expectEqual(evt.latitude_i, Int32(532443100), "latitude_i")
    expectEqual(evt.longitude_i, Int32(501858300), "longitude_i")
    check(evt.has_altitude, "has_altitude")
    expectEqual(evt.altitude, Int32(150), "altitude")
    expectEqual(evt.node_hops_away, Int32(2), "hops_away")
    check(evt.has_device_metrics, "device_metrics flag")
    expectEqual(evt.battery_level, UInt32(87), "battery_level")
    expectEqual(evt.voltage, Float(4.05), "voltage")
    expectEqual(evt.channel_utilization, Float(6.158), "channel_utilization")
    expectEqual(evt.role, Int32(2), "role (router)")
    expectEqual(evt.hw_model, Int32(1), "hw_model (tloraV2)")
    expectEqual(evt.node_channel, UInt32(3), "node_channel")
}

func testDecodeMyInfoExtended() throws {
    var mi = MyNodeInfo()
    mi.myNodeNum = 42
    mi.rebootCount = 3
    mi.nodedbCount = 5
    mi.deviceID = Data([0xAA, 0xBB, 0xCC])
    mi.firmwareEdition = .openSauce
    var fr = FromRadio()
    fr.payloadVariant = .myInfo(mi)
    let bytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "decode extended my_info")
    expectEqual(evt.my_node_num, UInt32(42), "my_node_num")
    expectEqual(evt.reboot_count, UInt32(3), "reboot_count")
    expectEqual(evt.nodedb_count, UInt32(5), "nodedb_count")
    expectEqual(evt.device_id_len, 3, "device_id_len")
    var hexBuf = [Int8](repeating: 0, count: 8)
    _ = hexBuf.withUnsafeMutableBufferPointer {
        meshc_evt_device_id_hex(&evt, $0.baseAddress!, 8)
    }
    expectEqual(String(cString: hexBuf), "aabbcc", "device_id hex")
    expectEqual(evt.firmware_edition, Int32(16), "firmware_edition (openSauce)")
}

func testDecodeConfigSections() throws {
    // lora: region=9 (RU), preset=0 (LongFast), hop=7
    var lora = Config.LoRaConfig()
    lora.region = Config.LoRaConfig.RegionCode(rawValue: 9)!
    lora.modemPreset = Config.LoRaConfig.ModemPreset(rawValue: 0)!
    lora.hopLimit = 7
    var cfg1 = Config()
    cfg1.payloadVariant = .lora(lora)
    var fr1 = FromRadio()
    fr1.payloadVariant = .config(cfg1)

    // position: fixed_position = true
    var posCfg = Config.PositionConfig()
    posCfg.fixedPosition = true
    var cfg2 = Config()
    cfg2.payloadVariant = .position(posCfg)
    var fr2 = FromRadio()
    fr2.payloadVariant = .config(cfg2)

    // bluetooth: fixedPin=123456, mode=1
    var bt = Config.BluetoothConfig()
    bt.mode = .fixedPin
    bt.fixedPin = 123456
    var cfg3 = Config()
    cfg3.payloadVariant = .bluetooth(bt)
    var fr3 = FromRadio()
    fr3.payloadVariant = .config(cfg3)

    func decode(_ fr: FromRadio) throws -> MeshcFromRadioEvent {
        let bytes = [UInt8](try fr.serializedData())
        var evt = MeshcFromRadioEvent()
        let ok = bytes.withUnsafeBufferPointer {
            meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
        }
        check(ok, "decode config section")
        return evt
    }

    var evt = try decode(fr1)
    expectEqual(evt.lora_region, Int32(9), "lora region")
    expectEqual(evt.lora_modem_preset, Int32(0), "lora preset")
    expectEqual(evt.lora_hop_limit, UInt32(7), "lora hop_limit")

    evt = try decode(fr2)
    expectEqual(evt.position_fixed, Int32(1), "position fixed")

    evt = try decode(fr3)
    expectEqual(evt.bluetooth_mode, Int32(1), "bluetooth mode")
    expectEqual(evt.bluetooth_fixed_pin, UInt32(123456), "bluetooth fixed_pin")
}

// ---- LoRa ignore_incoming: PACKED-декод (находка P-S2) ----
// SwiftProtobuf сериализует repeated uint32 как PACKED (proto3-дефолт) —
// ровно та форма, в которой ignore_incoming приходит от прошивки (nanopb
// «always pack arrays»). До фикса MeshC декодировал только unpacked и
// терял packed-список → copy-modify-send стирал ignore_incoming на рации.
// Направление SwiftProtobuf(packed) → MeshC — ключевое для P-S2.

func testDecodeLoRaIgnoreIncomingPacked() throws {
    var lora = Config.LoRaConfig()
    lora.region = Config.LoRaConfig.RegionCode(rawValue: 9)!
    lora.hopLimit = 7
    lora.ignoreIncoming = [111, 222, 333]
    var cfg = Config()
    cfg.payloadVariant = .lora(lora)
    var fr = FromRadio()
    fr.payloadVariant = .config(cfg)
    let bytes = [UInt8](try fr.serializedData())

    // Валидность теста: SwiftProtobuf действительно сериализовал PACKED —
    // tag(103, LEN=2) = (103<<3)|2 = 826 → varint [0xBA, 0x06]
    let hasPackedTag = (0..<bytes.count).contains { i in
        bytes[i] == 0xBA && i + 1 < bytes.count && bytes[i + 1] == 0x06
    }
    check(hasPackedTag, "SwiftProtobuf сериализовал packed (tag 103 LEN)")

    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "decode lora ignore_incoming packed")

    var e = evt // изменяемая копия для C-аксессора
    var buf = [UInt32](repeating: 0, count: 4)
    let n = buf.withUnsafeMutableBufferPointer {
        meshc_evt_lora_ignore_incoming(&e, $0.baseAddress!, 4)
    }
    expectEqual(Int(n), 3, "ignore_incoming packed: count")
    expectEqual(Array(buf.prefix(Int(n))), [UInt32(111), UInt32(222), UInt32(333)],
                "ignore_incoming packed: значения")
    // Соседние поля секции декодируются рядом с packed-полем
    expectEqual(evt.lora_region, Int32(9), "lora region alongside packed")
    expectEqual(evt.lora_hop_limit, UInt32(7), "lora hop alongside packed")
}

func testDecodePositionApp() throws {
    var pos = Position()
    pos.latitudeI = 532443100
    pos.longitudeI = 501858300
    pos.altitude = 120
    var data = DataMessage()
    data.portnum = .positionApp
    data.payload = try pos.serializedData()
    var pkt = MeshPacket()
    pkt.id = 11
    pkt.from = 777
    pkt.to = MESHC_BROADCAST_ADDR
    pkt.decoded = data
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let bytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "decode POSITION_APP")
    check(evt.has_pos_payload, "has_pos_payload")
    expectEqual(evt.pos_latitude_i, Int32(532443100), "pos latitude")
    expectEqual(evt.pos_longitude_i, Int32(501858300), "pos longitude")
    check(evt.has_pos_altitude, "has_pos_altitude")
    expectEqual(evt.pos_altitude, Int32(120), "pos altitude")
}

// ---- NODEINFO_APP mesh-пакет: кросс-валидация User (находка S3) ----
// Вне дампа конфигурации FromRadio.node_info не отправляется (PhoneAPI),
// а прошивка доставляет NODEINFO_APP broadcast-пакеты как FromRadio.packet
// с decoded User-payload (периодическая рассылка/ответ на запрос/push
// профиля) — MeshC обязан разобрать его в те же поля, что и дамп node_info.

func testDecodeNodeInfoPacketCrossValidation() throws {
    func wrapNodeInfoPacket(_ payload: Data, from: UInt32 = 463725936,
                            id: UInt32 = 4242) throws -> [UInt8] {
        var data = DataMessage()
        data.portnum = .nodeinfoApp
        data.payload = payload
        var pkt = MeshPacket()
        pkt.id = id
        pkt.from = from
        pkt.to = MESHC_BROADCAST_ADDR
        pkt.decoded = data
        var fr = FromRadio()
        fr.payloadVariant = .packet(pkt)
        return [UInt8](try fr.serializedData())
    }
    func decode(_ bytes: [UInt8], _ label: String) -> MeshcFromRadioEvent {
        var evt = MeshcFromRadioEvent()
        let ok = bytes.withUnsafeBufferPointer {
            meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
        }
        check(ok, "nodeinfo-packet \(label): decode ok")
        return evt
    }

    // Полный User: поля сверяются со SwiftProtobuf
    var user = User()
    user.id = "!a1b2c3d4"
    user.longName = "hbb_5f84"
    user.shortName = "HB"
    user.hwModel = .heltecV20
    user.role = .router
    var evt = decode(try wrapNodeInfoPacket(try user.serializedData()), "полный User")
    check(evt.has_nodeinfo_user, "nodeinfo-packet: has_nodeinfo_user")
    expectEqual(evt.type, Int32(MESHC_EVT_MESH_PACKET), "nodeinfo-packet: type")
    expectEqual(evt.pkt_portnum, UInt32(MESHC_PORT_NODEINFO), "nodeinfo-packet: portnum")
    expectEqual(evt.pkt_from, UInt32(463725936), "nodeinfo-packet: from")
    let userId = evtString(40) { meshc_evt_user_id(&evt, $0, 40) }
    let longName = evtString(64) { meshc_evt_long_name(&evt, $0, 64) }
    let shortName = evtString(16) { meshc_evt_short_name(&evt, $0, 16) }
    expectEqual(userId, user.id, "nodeinfo-packet: user.id")
    expectEqual(longName, user.longName, "nodeinfo-packet: user.long_name")
    expectEqual(shortName, user.shortName, "nodeinfo-packet: user.short_name")
    expectEqual(evt.hw_model, Int32(user.hwModel.rawValue), "nodeinfo-packet: hw_model")
    expectEqual(evt.role, Int32(user.role.rawValue), "nodeinfo-packet: role")

    // Пустой User (proto3 default omission — payload пуст): валиден, поля пустые
    var emptyUser = User()
    evt = decode(try wrapNodeInfoPacket(try emptyUser.serializedData()), "пустой User")
    check(evt.has_nodeinfo_user, "nodeinfo-packet: пустой User — флаг")
    expectEqual(evt.hw_model, Int32(-1), "nodeinfo-packet: пустой User — hw_model=-1")
    expectEqual(evt.role, Int32(-1), "nodeinfo-packet: пустой User — role=-1")
    let emptyLong = evtString(64) { meshc_evt_long_name(&evt, $0, 64) }
    expectEqual(emptyLong, "", "nodeinfo-packet: пустой User — long_name")

    // Битый User (обрезанное LEN-поле): пакет валиден, флаг не выставляется
    evt = decode(try wrapNodeInfoPacket(Data([0x0A, 0xFF])), "битый User")
    check(!evt.has_nodeinfo_user, "nodeinfo-packet: битый User — без флага")
}

// ---- SendRateGate: клиентский учёт rate-limit прошивки (находка S9) ----

func testSendRateGate() {
    let t0 = Date(timeIntervalSince1970: 1000)
    var gate = SendRateGate()
    // Свежее состояние: все окна открыты
    expectEqual(gate.remaining(1, now: t0), TimeInterval(0), "gate: свежий текст")
    expectEqual(gate.remaining(3, now: t0), TimeInterval(0), "gate: свежая позиция")
    expectEqual(gate.remaining(70, now: t0), TimeInterval(0), "gate: свежий traceroute")
    // Незнакомый portnum (admin/nodeinfo/...) — не троттлится
    expectEqual(gate.remaining(6, now: t0), TimeInterval(0), "gate: неизвестный portnum")
    // Текст: окно 2 с
    gate.record(1, at: t0)
    expectEqual(gate.remaining(1, now: t0), TimeInterval(2), "gate: текст — окно открыто")
    expectEqual(gate.remaining(1, now: t0.addingTimeInterval(1.5)), TimeInterval(0.5), "gate: текст — остаток")
    expectEqual(gate.remaining(1, now: t0.addingTimeInterval(2)), TimeInterval(0), "gate: текст — окно прошло")
    // Позиция: окно 10 с, независимо per portnum
    gate.record(3, at: t0)
    expectEqual(gate.remaining(3, now: t0.addingTimeInterval(3)), TimeInterval(7), "gate: позиция — независимое окно")
    expectEqual(gate.remaining(1, now: t0.addingTimeInterval(3)), TimeInterval(0), "gate: текст прошёл, позиция троттлит")
    // Traceroute: 30 с; отрицательных остатков нет
    gate.record(70, at: t0)
    expectEqual(gate.remaining(70, now: t0.addingTimeInterval(100)), TimeInterval(0), "gate: traceroute — clamp в 0")
}

// ---- routingErrorText: паритет с Routing.Error (mesh.proto) + код 38 (S9) ----

func testRoutingErrorText() {
    expectEqual(routingErrorText(1), "нет маршрута", "err 1 NO_ROUTE")
    expectEqual(routingErrorText(5), "исчерпан лимит ретрансляций", "err 5 MAX_RETRANSMIT")
    expectEqual(routingErrorText(7), "пакет слишком большой", "err 7 TOO_LARGE")
    expectEqual(routingErrorText(8), "нет ответа", "err 8 NO_RESPONSE")
    expectEqual(routingErrorText(9), "лимит duty cycle", "err 9 DUTY_CYCLE_LIMIT")
    expectEqual(routingErrorText(38), "частая отправка — рация ограничивает", "err 38 RATE_LIMIT_EXCEEDED")
    expectEqual(routingErrorText(32), "запрос отклонён прошивкой", "err 32 BAD_REQUEST")
    check(routingErrorText(99).contains("99"), "err неизвестный: код в тексте")
}

// ---- TELEMETRY_APP: кросс-валидация MeshC ↔ SwiftProtobuf ----

func testTelemetryCrossValidation() throws {
    func wrapTelemetry(_ tel: Telemetry, from: UInt32 = 555, id: UInt32 = 31) throws -> [UInt8] {
        var data = DataMessage()
        data.portnum = .telemetryApp
        data.payload = try tel.serializedData()
        var pkt = MeshPacket()
        pkt.id = id
        pkt.from = from
        pkt.to = MESHC_BROADCAST_ADDR
        pkt.decoded = data
        var fr = FromRadio()
        fr.payloadVariant = .packet(pkt)
        return [UInt8](try fr.serializedData())
    }

    func decode(_ bytes: [UInt8], _ label: String) -> MeshcFromRadioEvent {
        var evt = MeshcFromRadioEvent()
        let ok = bytes.withUnsafeBufferPointer {
            meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
        }
        check(ok, "telemetry \(label): decode ok")
        return evt
    }

    // DeviceMetrics{battery=87, voltage=4.05, channel_util=6.158,
    // air_util=1.319, uptime=9370} + Telemetry.time (проценты 0–100)
    var dev = DeviceMetrics()
    dev.batteryLevel = 87
    dev.voltage = 4.05
    // Масштаб прошивки 2.7.x: channel_utilization/air_util_tx в процентах
    // 0–100 (не долях 0–1) — сверено с живым узлом и официальным клиентом
    dev.channelUtilization = 6.158
    dev.airUtilTx = 1.319
    dev.uptimeSeconds = 9370
    var tel = Telemetry()
    tel.time = 1734400000
    tel.deviceMetrics = dev

    var evt = decode(try wrapTelemetry(tel), "device")
    check(evt.has_tel_payload, "tel device: has_tel_payload")
    expectEqual(evt.tel_kind, Int32(MESHC_TEL_DEVICE), "tel device: kind")
    expectEqual(evt.tel_time, UInt32(1734400000), "tel device: time")
    check(evt.has_device_metrics, "tel device: has_device_metrics")
    expectEqual(evt.battery_level, UInt32(87), "tel device: battery")
    check(abs(evt.voltage - 4.05) < 1e-4, "tel device: voltage \(evt.voltage)")
    check(abs(evt.channel_utilization - 6.158) < 1e-4, "tel device: channel_utilization")
    check(abs(evt.air_util_tx - 1.319) < 1e-4, "tel device: air_util_tx")
    check(evt.has_uptime_seconds, "tel device: has_uptime_seconds")
    expectEqual(evt.uptime_seconds, UInt32(9370), "tel device: uptime")

    // EnvironmentMetrics{temperature=21.5, humidity=48.25, pressure=1009.3,
    // gas=120.0, voltage=3.71, current=0.045, iaq=75}
    var env = EnvironmentMetrics()
    env.temperature = 21.5
    env.relativeHumidity = 48.25
    env.barometricPressure = 1009.3
    env.gasResistance = 120.0
    env.voltage = 3.71
    env.current = 0.045
    env.iaq = 75
    tel = Telemetry()
    tel.environmentMetrics = env

    evt = decode(try wrapTelemetry(tel), "env")
    check(evt.has_tel_payload, "tel env: has_tel_payload")
    expectEqual(evt.tel_kind, Int32(MESHC_TEL_ENVIRONMENT), "tel env: kind")
    check(evt.has_tel_temperature && abs(evt.tel_temperature - 21.5) < 1e-3,
          "tel env: temperature \(evt.tel_temperature)")
    check(evt.has_tel_humidity && abs(evt.tel_humidity - 48.25) < 1e-3,
          "tel env: humidity \(evt.tel_humidity)")
    check(evt.has_tel_pressure && abs(evt.tel_pressure - 1009.3) < 1e-2,
          "tel env: pressure \(evt.tel_pressure)")
    check(evt.has_tel_gas_resistance && abs(evt.tel_gas_resistance - 120.0) < 1e-3,
          "tel env: gas_resistance \(evt.tel_gas_resistance)")
    check(evt.has_tel_env_voltage && abs(evt.tel_env_voltage - 3.71) < 1e-3,
          "tel env: env voltage \(evt.tel_env_voltage)")
    check(evt.has_tel_current && abs(evt.tel_current - 0.045) < 1e-4,
          "tel env: current \(evt.tel_current)")
    check(evt.has_tel_iaq && evt.tel_iaq == 75, "tel env: iaq \(evt.tel_iaq)")

    // PowerMetrics{ch1=5.12V/0.25A, ch2=3.3V/0.1A} (ch3 не передан → NaN)
    var power = PowerMetrics()
    power.ch1Voltage = 5.12
    power.ch1Current = 0.25
    power.ch2Voltage = 3.3
    power.ch2Current = 0.1
    tel = Telemetry()
    tel.powerMetrics = power

    evt = decode(try wrapTelemetry(tel), "power")
    check(evt.has_tel_payload, "tel power: has_tel_payload")
    expectEqual(evt.tel_kind, Int32(MESHC_TEL_POWER), "tel power: kind")
    check(abs(evt.tel_ch1_voltage - 5.12) < 1e-3, "tel power: ch1 V \(evt.tel_ch1_voltage)")
    check(abs(evt.tel_ch1_current - 0.25) < 1e-3, "tel power: ch1 A \(evt.tel_ch1_current)")
    check(abs(evt.tel_ch2_voltage - 3.3) < 1e-3, "tel power: ch2 V \(evt.tel_ch2_voltage)")
    check(abs(evt.tel_ch2_current - 0.1) < 1e-3, "tel power: ch2 A \(evt.tel_ch2_current)")
    check(evt.tel_ch3_voltage.isNaN && evt.tel_ch3_current.isNaN,
          "tel power: ch3 не передан (NaN)")

    // Неизвестный вариант (local_stats) → has_tel_payload=false, без ошибки
    var ls = LocalStats()
    ls.uptimeSeconds = 42
    tel = Telemetry()
    tel.localStats = ls

    evt = decode(try wrapTelemetry(tel), "unknown")
    check(!evt.has_tel_payload, "tel unknown: has_tel_payload=false")
    expectEqual(evt.tel_kind, Int32(0), "tel unknown: kind=0")

    // NodeInfo.device_metrics с uptime_seconds (путь node_info)
    var nodeMetrics = DeviceMetrics()
    nodeMetrics.batteryLevel = 50
    nodeMetrics.uptimeSeconds = 123
    var nodeInfo = NodeInfo()
    nodeInfo.num = 777
    nodeInfo.deviceMetrics = nodeMetrics
    var frNode = FromRadio()
    frNode.payloadVariant = .nodeInfo(nodeInfo)
    let nodeBytes = [UInt8](try frNode.serializedData())
    evt = decode(nodeBytes, "nodeinfo uptime")
    expectEqual(evt.type, Int32(MESHC_EVT_NODE_INFO), "nodeinfo: type")
    check(evt.has_device_metrics, "nodeinfo: has_device_metrics")
    check(evt.has_uptime_seconds, "nodeinfo: has_uptime_seconds")
    expectEqual(evt.uptime_seconds, UInt32(123), "nodeinfo: uptime")
}

func testDecodeReplyId() throws {
    // reply_id: Swift → MeshC
    var data = DataMessage()
    data.portnum = .textMessageApp
    data.replyID = 0xABCD1234
    data.payload = Data("hi".utf8)
    var pkt = MeshPacket()
    pkt.id = 21
    pkt.from = 555
    pkt.to = 3148439428
    pkt.decoded = data
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let bytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "decode reply packet")
    expectEqual(evt.pkt_reply_id, UInt32(0xABCD1234), "pkt_reply_id")
    expectEqual(evt.pkt_id, UInt32(21), "pkt_id")
}

// ---- TRACEROUTE_APP: кросс-валидация MeshC ↔ SwiftProtobuf ----

func testTracerouteCrossValidation() throws {
    // Запрос: MeshC-кодирование → разбор SwiftProtobuf
    var buf = [UInt8](repeating: 0, count: 128)
    let n = buf.withUnsafeMutableBufferPointer {
        meshc_enc_traceroute_request($0.baseAddress!, $0.count, 42, 777, 1, 0)
    }
    check(n > 0, "traceroute request encoded")
    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("traceroute: ожидали packet")
        return
    }
    expectEqual(pkt.to, UInt32(777), "traceroute: to")
    expectEqual(pkt.id, UInt32(42), "traceroute: id")
    expectEqual(pkt.channel, UInt32(1), "traceroute: channel")
    guard case .some(.decoded(let data))? = pkt.payloadVariant else {
        failures.append("traceroute: ожидали decoded")
        return
    }
    expectEqual(data.portnum, PortNum.tracerouteApp, "traceroute: portnum")
    check(data.wantResponse, "traceroute: want_response")
    // want_ack обязателен: прошивка копирует его в ответ RouteDiscovery
    // (MeshModule::setReplyTo) — без него ответ однократный и теряется
    // в загруженной сети (ретрансляции не работают)
    check(pkt.wantAck, "traceroute: want_ack (надёжная доставка ответа)")

    // Ответ: SwiftProtobuf RouteDiscovery → разбор MeshC
    var rd = RouteDiscovery()
    rd.route = [111, 222, 333]
    var respData = DataMessage()
    respData.portnum = .tracerouteApp
    respData.payload = try rd.serializedData()
    var respPkt = MeshPacket()
    respPkt.id = 31
    respPkt.from = 777
    respPkt.to = MESHC_BROADCAST_ADDR
    respPkt.decoded = respData
    var fr = FromRadio()
    fr.payloadVariant = .packet(respPkt)
    let bytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "traceroute response decoded")
    check(evt.has_route_discovery, "traceroute: has_route_discovery")
    expectEqual(evt.route_count, UInt8(3), "traceroute: route_count")
    // C-массив route — кортеж в Swift: доступ через .0/.1/.2
    expectEqual(evt.route.0, UInt32(111), "traceroute: route[0]")
    expectEqual(evt.route.1, UInt32(222), "traceroute: route[1]")
    expectEqual(evt.route.2, UInt32(333), "traceroute: route[2]")

    // Пустой RouteDiscovery (пустой payload) — валидный ответ:
    // «прямое соединение» (route_count=0), не отбрасывается
    var rdEmpty = RouteDiscovery()
    var dataEmpty = DataMessage()
    dataEmpty.portnum = .tracerouteApp
    dataEmpty.payload = try rdEmpty.serializedData()
    var respPktEmpty = MeshPacket()
    respPktEmpty.id = 32
    respPktEmpty.from = 777
    respPktEmpty.to = MESHC_BROADCAST_ADDR
    respPktEmpty.decoded = dataEmpty
    var frEmpty = FromRadio()
    frEmpty.payloadVariant = .packet(respPktEmpty)
    let bytesEmpty = [UInt8](try frEmpty.serializedData())
    var evtEmpty = MeshcFromRadioEvent()
    let okEmpty = bytesEmpty.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytesEmpty.count, &evtEmpty)
    }
    check(okEmpty, "traceroute empty response decoded")
    check(evtEmpty.has_route_discovery, "traceroute empty: has_route_discovery")
    expectEqual(evtEmpty.route_count, UInt8(0), "traceroute empty: route_count")
}

func testPositionMessageCrossValidation() throws {
    // Кодирование: MeshC → SwiftProtobuf (ToRadio → MeshPacket → Data → Position)
    var buf = [UInt8](repeating: 0, count: 128)
    let n = buf.withUnsafeMutableBufferPointer { b -> Int in
        var msg = MeshcPositionMessage()
        msg.packet_id = 42
        msg.to = 777
        msg.channel = 1
        msg.latitude_i = 532443100   // 53.2443100°
        msg.longitude_i = 501858300  // 50.1858300°
        msg.has_altitude = true
        msg.altitude = 120
        msg.time = 1735000000
        msg.want_ack = true
        msg.hop_limit = 3
        return Int(meshc_enc_position_message(b.baseAddress!, b.count, &msg))
    }
    check(n > 0, "position message encoded")
    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("position: ожидали packet")
        return
    }
    expectEqual(pkt.to, UInt32(777), "position: to")
    expectEqual(pkt.id, UInt32(42), "position: id")
    expectEqual(pkt.channel, UInt32(1), "position: channel")
    check(pkt.wantAck, "position: want_ack (личный чат — статус доставки)")
    expectEqual(pkt.hopLimit, UInt32(3), "position: hop_limit")
    guard case .some(.decoded(let data))? = pkt.payloadVariant else {
        failures.append("position: ожидали decoded")
        return
    }
    expectEqual(data.portnum, PortNum.positionApp, "position: portnum")
    let pos = try Position(serializedBytes: [UInt8](data.payload))
    expectEqual(pos.latitudeI, Int32(532443100), "position: latitude_i")
    expectEqual(pos.longitudeI, Int32(501858300), "position: longitude_i")
    expectEqual(pos.altitude, Int32(120), "position: altitude")
    expectEqual(pos.time, UInt32(1735000000), "position: time")

    // Round-trip: отрицательные координаты (юг/запад), отрицательная
    // высота (varint 64-бит), time=0 — поле опускается (proto3)
    var pos2 = Position()
    pos2.latitudeI = -532443100
    pos2.longitudeI = -501858300
    pos2.altitude = -40
    var data2 = DataMessage()
    data2.portnum = .positionApp
    data2.payload = try pos2.serializedData()
    var pkt2 = MeshPacket()
    pkt2.id = 31
    pkt2.from = 777
    pkt2.to = MESHC_BROADCAST_ADDR
    pkt2.decoded = data2
    var fr2 = FromRadio()
    fr2.payloadVariant = .packet(pkt2)
    let bytes2 = [UInt8](try fr2.serializedData())
    var evt2 = MeshcFromRadioEvent()
    let ok2 = bytes2.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes2.count, &evt2)
    }
    check(ok2, "position negative: decode ok")
    check(evt2.has_pos_payload, "position negative: has_pos_payload")
    expectEqual(evt2.pos_latitude_i, Int32(-532443100), "position negative: latitude_i")
    expectEqual(evt2.pos_longitude_i, Int32(-501858300), "position negative: longitude_i")
    check(evt2.has_pos_altitude, "position negative: has_pos_altitude")
    expectEqual(evt2.pos_altitude, Int32(-40), "position negative: altitude")
}

// ---- Уровень приёма ноды («ping»): запрос + метрики приёма пакетов ----

func testRxLevelRequestCrossValidation() throws {
    // Запрос уровня приёма: MeshC-кодирование POSITION_APP c want_response
    // → разбор SwiftProtobuf (ToRadio → MeshPacket → Data → Position)
    var buf = [UInt8](repeating: 0, count: 128)
    let n = buf.withUnsafeMutableBufferPointer { b -> Int in
        var msg = MeshcPositionMessage()
        msg.packet_id = 42
        msg.to = 777
        msg.channel = 1
        msg.latitude_i = 532443100
        msg.longitude_i = 501858300
        msg.time = 1735000000
        msg.want_ack = true
        msg.want_response = true
        msg.hop_limit = 7
        return Int(meshc_enc_position_message(b.baseAddress!, b.count, &msg))
    }
    check(n > 0, "rx-level request encoded")
    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("rx-level: ожидали packet")
        return
    }
    expectEqual(pkt.to, UInt32(777), "rx-level: to")
    expectEqual(pkt.id, UInt32(42), "rx-level: id")
    check(pkt.wantAck, "rx-level: want_ack (гарантия ответа — измерение по ACK)")
    guard case .some(.decoded(let data))? = pkt.payloadVariant else {
        failures.append("rx-level: ожидали decoded")
        return
    }
    expectEqual(data.portnum, PortNum.positionApp, "rx-level: portnum")
    // Хук протокола: «получил позицию — верни свою одноадресно»
    check(data.wantResponse, "rx-level: want_response (запрос ответа ноды)")
    let pos = try Position(serializedBytes: [UInt8](data.payload))
    expectEqual(pos.latitudeI, Int32(532443100), "rx-level: latitude_i")
    expectEqual(pos.longitudeI, Int32(501858300), "rx-level: longitude_i")
    expectEqual(pos.time, UInt32(1735000000), "rx-level: time")

    // Регресс: обычные сообщения геопозиции НЕ несут want_response
    // (иначе каждое сообщение позиции получало бы ответ от каждой ноды)
    var buf2 = [UInt8](repeating: 0, count: 128)
    let n2 = buf2.withUnsafeMutableBufferPointer { b -> Int in
        var msg = MeshcPositionMessage()
        msg.packet_id = 43
        msg.to = MESHC_BROADCAST_ADDR
        msg.channel = 0
        msg.latitude_i = 1
        msg.longitude_i = 2
        msg.want_ack = false
        msg.hop_limit = 3
        return Int(meshc_enc_position_message(b.baseAddress!, b.count, &msg))
    }
    check(n2 > 0, "plain position encoded")
    let toRadio2 = try ToRadio(serializedBytes: Array(buf2.prefix(Int(n2))))
    guard case .some(.packet(let pkt2))? = toRadio2.payloadVariant,
          case .some(.decoded(let data2))? = pkt2.payloadVariant else {
        failures.append("rx-level: plain position — ожидали packet/decoded")
        return
    }
    check(!data2.wantResponse, "rx-level: обычная позиция — want_response отсутствует")
}

func testWantResponseDecoding() throws {
    // Data.want_response (SwiftProtobuf → MeshC): для POSITION_APP отличает
    // входящий ping-запрос уровня приёма от обычного сообщения геопозиции
    func decodeWantResponse(wantResponse: Bool?) throws -> Bool {
        var data = DataMessage()
        data.portnum = .positionApp
        if let wr = wantResponse { data.wantResponse = wr }
        var pkt = MeshPacket()
        pkt.id = 41
        pkt.from = 777
        pkt.to = 42
        pkt.decoded = data
        var fr = FromRadio()
        fr.payloadVariant = .packet(pkt)
        let bytes = [UInt8](try fr.serializedData())
        var evt = MeshcFromRadioEvent()
        let ok = bytes.withUnsafeBufferPointer {
            meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
        }
        check(ok, "want_response: decode ok")
        return evt.pkt_want_response
    }
    check(try decodeWantResponse(wantResponse: true), "want_response: true передан — true")
    check(try !decodeWantResponse(wantResponse: false), "want_response: false передан — false")
    check(try !decodeWantResponse(wantResponse: nil), "want_response: поле не передано — false")
}

func testPacketRxMetricsDecoding() throws {
    // Метрики приёма MeshPacket (rx_snr=8 f32, rx_rssi=12 varint):
    // SwiftProtobuf → MeshC. rx_rssi отрицательный (типичный: -85 dBm) —
    // proto3 int32 кодируется 64-битным знаковым расширением (10 байт)
    var data = DataMessage()
    data.portnum = .textMessageApp
    var pkt = MeshPacket()
    pkt.id = 31
    pkt.from = 777
    pkt.to = 42
    pkt.decoded = data
    pkt.rxSnr = 7.25
    pkt.rxRssi = -85
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let bytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "rx metrics: decode ok")
    check(evt.has_pkt_rx_snr, "rx metrics: has_pkt_rx_snr")
    check(abs(evt.pkt_rx_snr - 7.25) < 1e-3, "rx metrics: pkt_rx_snr ≈ 7.25 (получено \(evt.pkt_rx_snr))")
    check(evt.has_pkt_rx_rssi, "rx metrics: has_pkt_rx_rssi")
    expectEqual(evt.pkt_rx_rssi, Int32(-85), "rx metrics: pkt_rx_rssi = -85")

    // rx_rssi = 0 — валидное показание (SX126x): explicit presence
    var pkt0 = MeshPacket()
    pkt0.id = 32
    pkt0.from = 777
    pkt0.rxRssi = 0
    var fr0 = FromRadio()
    fr0.payloadVariant = .packet(pkt0)
    let bytes0 = [UInt8](try fr0.serializedData())
    var evt0 = MeshcFromRadioEvent()
    let ok0 = bytes0.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes0.count, &evt0)
    }
    check(ok0, "rx metrics zero: decode ok")
    check(evt0.has_pkt_rx_rssi, "rx metrics zero: has_pkt_rx_rssi (0 — валидное показание)")
    expectEqual(evt0.pkt_rx_rssi, Int32(0), "rx metrics zero: pkt_rx_rssi = 0")
    check(!evt0.has_pkt_rx_snr, "rx metrics zero: rx_snr не передавался")

    // Пакет без метрик приёма (история/старая прошивка) — has_* = false
    var pktNone = MeshPacket()
    pktNone.id = 33
    pktNone.from = 777
    var frNone = FromRadio()
    frNone.payloadVariant = .packet(pktNone)
    let bytesNone = [UInt8](try frNone.serializedData())
    var evtNone = MeshcFromRadioEvent()
    let okNone = bytesNone.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytesNone.count, &evtNone)
    }
    check(okNone, "rx metrics none: decode ok")
    check(!evtNone.has_pkt_rx_snr, "rx metrics none: has_pkt_rx_snr = false")
    check(!evtNone.has_pkt_rx_rssi, "rx metrics none: has_pkt_rx_rssi = false")
}

func testRxLevelDistanceEstimate() {
    // Грубая оценка дальности по RSSI (log-distance модель, параметры по
    // умолчанию: Ptx=+17 дБм, n=3.0, f=869.5 МГц → FSPL(1 км) ≈ 91.2 дБ):
    // RSSI ≈ -74 дБм на 1 км; слабее — дальше, сильнее — ближе
    let d1km = GeoMath.estimatedDistanceKmFromRssi(rssiDbm: -74)
    check(abs(d1km - 1.0) < 0.05, "rx-level оценка: -74 дБм ≈ 1 км (получено \(d1km))")
    let dWeak = GeoMath.estimatedDistanceKmFromRssi(rssiDbm: -100)
    let dStrong = GeoMath.estimatedDistanceKmFromRssi(rssiDbm: -60)
    check(dWeak > d1km, "rx-level оценка: монотонность (слабее сигнал → дальше)")
    check(dStrong < d1km, "rx-level оценка: монотонность (сильнее сигнал → ближе)")
    check(dWeak > 3 && dWeak < 15, "rx-level оценка: -100 дБм ≈ 7 км (получено \(dWeak))")
    check(dStrong > 0.1 && dStrong < 0.7, "rx-level оценка: -60 дБм ≈ 0.3 км (получено \(dStrong))")
    // Собственное уравнение модели: d из RSSI → RSSI из d (round-trip)
    let rssi = 17.0 - (32.44 + 20 * log10(869.5) + 30 * log10(d1km))
    let back = GeoMath.estimatedDistanceKmFromRssi(rssiDbm: rssi)
    check(abs(back - d1km) < 0.01, "rx-level оценка: round-trip RSSI→d→RSSI→d")
}

func testReactionCodecRoundTrip() throws {
    // Кодируем: MeshC → SwiftProtobuf
    let emoji = "❤️"
    let emojiBytes = Array(emoji.utf8)
    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))
    let n = emojiBytes.withUnsafeBufferPointer { bytes -> Int in
        var msg = MeshcTextMessage()
        msg.packet_id = 31
        msg.to = 1234
        msg.channel = 1
        msg.text = bytes.baseAddress
        msg.text_len = bytes.count
        msg.want_ack = true
        msg.hop_limit = 3
        msg.reply_id = 777
        msg.has_reply_id = true
        msg.emoji_flag = 1
        return buf.withUnsafeMutableBufferPointer {
            Int(meshc_enc_text_message($0.baseAddress!, $0.count, &msg))
        }
    }
    check(n > 0, "reaction encoded")
    let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(Int(n))))
    guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
        failures.append("reaction: ожидали packet")
        return
    }
    expectEqual(pkt.decoded.emoji, UInt32(1), "Data.emoji flag")
    expectEqual(pkt.decoded.replyID, UInt32(777), "Data.reply_id")
    expectEqual(String(data: pkt.decoded.payload, encoding: .utf8), emoji, "payload emoji")

    // Декодируем: SwiftProtobuf → MeshC
    var fr = FromRadio()
    fr.payloadVariant = .packet(pkt)
    let swiftBytes = [UInt8](try fr.serializedData())
    var evt = MeshcFromRadioEvent()
    let ok = swiftBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, swiftBytes.count, &evt)
    }
    check(ok, "reaction decode")
    expectEqual(evt.pkt_emoji_flag, UInt32(1), "evt emoji flag")
    expectEqual(evt.pkt_reply_id, UInt32(777), "evt reply id")
    let payload = Data(bytes: evt.pkt_payload!, count: evt.pkt_payload_len)
    expectEqual(String(data: payload, encoding: .utf8), emoji, "evt payload emoji")
}

// MARK: - Регрессия: двойной пропуск LEN-полей (баг из живого дампа 2026-12-15)

func testDecodeCapturedFailingPackets() throws {
    // Реальные байты сбойных пакетов из diagnostics.log (firmware 2.7.19):
    // секции moduleConfig/power и my_info с pio_env — LEN-поля,
    // неизвестные парсеру (баг двойного пропуска в skip_field).
    var myInfoWithPioEnv: [UInt8] = [0x1a, 0x15, 0x08, 0x84, 0xbf, 0xa5, 0xdd, 0x0b, 0x40, 0x0c,
                                     0x58, 0xf8, 0xeb, 0x01, 0x6a, 0x05]
    myInfoWithPioEnv += Array("tbeamxn".utf8)

    let captured: [[UInt8]] = [
        [0x4a, 0x02, 0x42, 0x00],
        [0x4a, 0x02, 0x6a, 0x00],
        [0x4a, 0x02, 0x1a, 0x00],
        [0x4a, 0x02, 0x12, 0x00],
        [0x4a, 0x02, 0x4a, 0x00],
        [0x4a, 0x08, 0x32, 0x06, 0x08, 0xff, 0xff, 0xff, 0xff, 0x07],
        [0x4a, 0x06, 0x62, 0x04, 0x10, 0x2d, 0x38, 0x01],
        [0x4a, 0x04, 0x3a, 0x02, 0x48, 0x01],
        [0x4a, 0x0c, 0x5a, 0x0a, 0x10, 0x0a, 0x18, 0xa9, 0x01, 0x20, 0x5f, 0x28, 0x84, 0x01],
        [0x2a, 0x0f, 0x1a, 0x0d, 0x20, 0x3c, 0x30, 0xff, 0xff, 0xff, 0xff, 0x0f, 0x38, 0xac, 0x02, 0x40, 0x0a],
        myInfoWithPioEnv,
    ]
    for (i, packet) in captured.enumerated() {
        var evt = MeshcFromRadioEvent()
        let ok = packet.withUnsafeBufferPointer {
            meshc_dec_from_radio($0.baseAddress!, packet.count, &evt)
        }
        check(ok, "captured packet #\(i) decodes (\(packet.count) bytes)")
    }
    // Последний пакет — my_info: проверяем, что распознан верно
    var evt = MeshcFromRadioEvent()
    _ = myInfoWithPioEnv.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, myInfoWithPioEnv.count, &evt)
    }
    expectEqual(evt.type, Int32(MESHC_EVT_MY_INFO), "my_info type from captured bytes")
    expectEqual(evt.reboot_count, UInt32(12), "reboot_count from captured bytes")
}

func testDecodeUnknownLenFields() throws {
    // my_info с pio_env + незнакомое LEN-поле в конце (как в живом дампе)
    var mi = MyNodeInfo()
    mi.myNodeNum = 3148439428
    mi.rebootCount = 5
    mi.pioEnv = "tbeamxn"
    var fr = FromRadio()
    fr.payloadVariant = .myInfo(mi)
    var bytes = [UInt8](try fr.serializedData())
    // Незнакомое поле: field 99, LEN 2, payload 00 00
    // tag = (99 << 3) | 2 = 794 → varint: 0x9a 0x06, затем длина 0x02
    bytes.append(contentsOf: [0x9a, 0x06, 0x02, 0x00, 0x00])
    var evt = MeshcFromRadioEvent()
    let ok = bytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes.count, &evt)
    }
    check(ok, "my_info with pio_env + trailing unknown LEN field")
    expectEqual(evt.my_node_num, UInt32(3148439428), "my_node_num preserved")
    expectEqual(evt.reboot_count, UInt32(5), "reboot_count preserved")

    // node_info с user.public_key (LEN, парсеру неизвестно)
    var user = User()
    user.longName = "with-pubkey"
    user.publicKey = Data((0..<32).map { UInt8($0) })
    var ni = NodeInfo()
    ni.num = 42
    ni.user = user
    var fr2 = FromRadio()
    fr2.payloadVariant = .nodeInfo(ni)
    let bytes2 = [UInt8](try fr2.serializedData())
    var evt2 = MeshcFromRadioEvent()
    let ok2 = bytes2.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, bytes2.count, &evt2)
    }
    check(ok2, "node_info with user.public_key")
    expectEqual(evt2.node_num, UInt32(42), "node_num preserved")
    let longName = evtString(64) { meshc_evt_long_name(&evt2, $0, 64) }
    expectEqual(longName, "with-pubkey", "long_name preserved")
}


// MARK: - Этап 2 Android-порта: admin-кодеры MeshC ↔ SwiftProtobuf

func testAdminEncodersCrossValidation() throws {
    /// ToRadio → packet → decoded(ADMIN_APP) → AdminMessage (+ проверка пакета)
    func decodeAdmin(_ bytes: [UInt8], expectedID: UInt32) throws -> (AdminMessage, MeshPacket) {
        let toRadio = try ToRadio(serializedBytes: bytes)
        guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
            failures.append("admin: ожидали packet")
            throw URLError(.badServerResponse)
        }
        expectEqual(pkt.id, expectedID, "admin: packet id")
        expectEqual(pkt.to, UInt32(42), "admin: packet to=my_node_num")
        expectEqual(pkt.from, UInt32(0), "admin: from=0 (local admin)")
        check(!pkt.wantAck, "admin: want_ack=false")
        guard case .some(.decoded(let data))? = pkt.payloadVariant else {
            failures.append("admin: ожидали decoded")
            throw URLError(.badServerResponse)
        }
        expectEqual(data.portnum, .adminApp, "admin: portnum")
        check(data.wantResponse, "admin: want_response=true")
        return (try AdminMessage(serializedBytes: data.payload), pkt)
    }

    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))

    // 1. set_owner: AdminMessage{32: User{id, long_name, short_name}}
    let longName = "Test Long Name"
    let shortName = "TLN"
    let userID = "!a1b2c3d4"
    let nOwner = longName.withCString { longPtr in
        shortName.withCString { shortPtr in
            userID.withCString { idPtr in
                var o = MeshcAdminOwner()
                o.packet_id = 101
                o.my_node_num = 42
                o.user_id = idPtr
                o.user_id_len = userID.utf8.count
                o.long_name = longPtr
                o.long_name_len = longName.utf8.count
                o.short_name = shortPtr
                o.short_name_len = shortName.utf8.count
                return buf.withUnsafeMutableBufferPointer {
                    meshc_enc_admin_set_owner($0.baseAddress!, $0.count, &o)
                }
            }
        }
    }
    check(nOwner > 0, "set_owner закодирован")
    let (adminOwner, _) = try decodeAdmin(Array(buf.prefix(nOwner)), expectedID: 101)
    guard case .some(.setOwner(let u))? = adminOwner.payloadVariant else {
        failures.append("set_owner: ожидали setOwner")
        return
    }
    expectEqual(u.id, userID, "set_owner id")
    expectEqual(u.longName, longName, "set_owner long_name")
    expectEqual(u.shortName, shortName, "set_owner short_name")

    // 2. set_bluetooth: Config{7: BluetoothConfig{enabled, mode, fixed_pin}}
    var bt = MeshcAdminBluetooth()
    bt.packet_id = 102
    bt.my_node_num = 42
    bt.enabled = true
    bt.mode = 1
    bt.fixed_pin = 123456
    let nBt = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        meshc_enc_admin_set_bluetooth(ptr.baseAddress!, ptr.count, &bt)
    }
    check(nBt > 0, "set_bluetooth закодирован")
    let (adminBt, _) = try decodeAdmin(Array(buf.prefix(nBt)), expectedID: 102)
    guard case .some(.setConfig(let cfgBt))? = adminBt.payloadVariant,
          case .some(.bluetooth(let btc))? = cfgBt.payloadVariant else {
        failures.append("set_bluetooth: ожидали Config.bluetooth")
        return
    }
    check(btc.enabled, "bt.enabled")
    expectEqual(btc.mode.rawValue, 1, "bt.mode")
    expectEqual(btc.fixedPin, UInt32(123456), "bt.fixed_pin")

    // 3. set_lora: полная секция со всеми ненулевыми полями
    let ignoreIncoming: [UInt32] = [7, 8]
    let nLora = ignoreIncoming.withUnsafeBufferPointer { iiPtr -> Int in
        var lora = MeshcAdminLora()
        lora.packet_id = 103
        lora.my_node_num = 42
        lora.use_preset = true
        lora.modem_preset = 4
        lora.bandwidth = 250000
        lora.spread_factor = 9
        lora.coding_rate = 8
        lora.frequency_offset = 125.5
        lora.region = 9
        lora.hop_limit = 7
        lora.tx_enabled = true
        lora.tx_power = 27
        lora.channel_num = 5
        lora.override_duty_cycle = true
        lora.sx126x_rx_boosted_gain = true
        lora.override_frequency = 869.5
        lora.pa_fan_disabled = true
        lora.ignore_incoming = iiPtr.baseAddress
        lora.ignore_incoming_count = UInt8(iiPtr.count)
        lora.ignore_mqtt = true
        lora.config_ok_to_mqtt = true
        lora.fem_lna_mode = 1
        lora.serial_hal_only = false
        lora.transparent_mode = false
        return buf.withUnsafeMutableBufferPointer { ptr in
            meshc_enc_admin_set_lora(ptr.baseAddress!, ptr.count, &lora)
        }
    }
    check(nLora > 0, "set_lora закодирован")
    let (adminLora, _) = try decodeAdmin(Array(buf.prefix(nLora)), expectedID: 103)
    guard case .some(.setConfig(let cfgLora))? = adminLora.payloadVariant,
          case .some(.lora(let l))? = cfgLora.payloadVariant else {
        failures.append("set_lora: ожидали Config.lora")
        return
    }
    check(l.usePreset, "lora.use_preset")
    expectEqual(l.modemPreset.rawValue, 4, "lora.modem_preset")
    expectEqual(l.bandwidth, UInt32(250000), "lora.bandwidth")
    expectEqual(l.spreadFactor, UInt32(9), "lora.spread_factor")
    expectEqual(l.codingRate, UInt32(8), "lora.coding_rate")
    expectEqual(l.frequencyOffset, Float(125.5), "lora.frequency_offset")
    expectEqual(l.region.rawValue, 9, "lora.region")
    expectEqual(l.hopLimit, UInt32(7), "lora.hop_limit")
    check(l.txEnabled, "lora.tx_enabled")
    expectEqual(l.txPower, Int32(27), "lora.tx_power")
    expectEqual(l.channelNum, UInt32(5), "lora.channel_num")
    check(l.overrideDutyCycle, "lora.override_duty_cycle")
    check(l.sx126XRxBoostedGain, "lora.sx126x_rx_boosted_gain")
    expectEqual(l.overrideFrequency, Float(869.5), "lora.override_frequency")
    check(l.paFanDisabled, "lora.pa_fan_disabled")
    expectEqual(l.ignoreIncoming, [UInt32(7), UInt32(8)], "lora.ignore_incoming (repeated)")
    check(l.ignoreMqtt, "lora.ignore_mqtt")
    check(l.configOkToMqtt, "lora.config_ok_to_mqtt")
    expectEqual(l.femLnaMode.rawValue, 1, "lora.fem_lna_mode")
    check(!l.serialHalOnly, "lora.serial_hal_only (ноль — пропущен)")
    check(!l.transparentMode, "lora.transparent_mode (ноль — пропущен)")

    // 4. set_fixed_position: AdminMessage{41: Position{lat, lon, alt, time}}
    let nPos = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        meshc_enc_admin_set_fixed_position(ptr.baseAddress!, ptr.count,
                                           104, 42,
                                           532443100, 501858300,
                                           true, 150,
                                           1700000000)
    }
    check(nPos > 0, "set_fixed_position закодирован")
    let (adminPos, _) = try decodeAdmin(Array(buf.prefix(nPos)), expectedID: 104)
    guard case .some(.setFixedPosition(let pos))? = adminPos.payloadVariant else {
        failures.append("set_fixed_position: ожидали setFixedPosition")
        return
    }
    expectEqual(pos.latitudeI, Int32(532443100), "pos latitude_i")
    expectEqual(pos.longitudeI, Int32(501858300), "pos longitude_i")
    expectEqual(pos.altitude, Int32(150), "pos altitude")
    expectEqual(pos.time, UInt32(1700000000), "pos time")

    // 5. remove_fixed_position: AdminMessage{42: true}
    let nRm = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        meshc_enc_admin_remove_fixed_position(ptr.baseAddress!, ptr.count, 105, 42)
    }
    check(nRm > 0, "remove_fixed_position закодирован")
    let (adminRm, _) = try decodeAdmin(Array(buf.prefix(nRm)), expectedID: 105)
    guard case .some(.removeFixedPosition(let flag))? = adminRm.payloadVariant else {
        failures.append("remove_fixed_position: ожидали removeFixedPosition")
        return
    }
    check(flag, "remove_fixed_position = true")
}

// MARK: - Canned messages (CannedMessageModule) ↔ SwiftProtobuf

func testCannedMessagesCrossValidation() throws {
    /// ToRadio → packet → decoded(ADMIN_APP) → AdminMessage (+ проверка пакета)
    func decodeAdmin(_ bytes: [UInt8], expectedID: UInt32) throws -> AdminMessage {
        let toRadio = try ToRadio(serializedBytes: bytes)
        guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
            failures.append("canned: ожидали packet")
            throw URLError(.badServerResponse)
        }
        expectEqual(pkt.id, expectedID, "canned: packet id")
        expectEqual(pkt.to, UInt32(42), "canned: packet to=my_node_num")
        guard case .some(.decoded(let data))? = pkt.payloadVariant else {
            failures.append("canned: ожидали decoded")
            throw URLError(.badServerResponse)
        }
        expectEqual(data.portnum, .adminApp, "canned: portnum")
        check(data.wantResponse, "canned: want_response=true (ACK/NAK по request_id)")
        return try AdminMessage(serializedBytes: data.payload)
    }

    /// Сырые байты AdminMessage → FromRadio{packet{decoded{ADMIN_APP}}}
    /// (для случаев, где SwiftProtobuf опускает пустую строку на проводе)
    func wrapAdminAsFromRadio(_ adminBytes: [UInt8], packetID: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        out.append(0x0D) // MeshPacket.from (fixed32) = 42
        out.append(contentsOf: [42, 0, 0, 0])
        var data: [UInt8] = [0x08, 0x06] // Data.portnum = ADMIN_APP (6)
        data.append(0x12)                // Data.payload (LEN)
        data.append(UInt8(adminBytes.count))
        data.append(contentsOf: adminBytes)
        out.append(0x22) // MeshPacket.decoded (LEN)
        out.append(UInt8(data.count))
        out.append(contentsOf: data)
        out.append(0x35) // MeshPacket.id (fixed32)
        out.append(contentsOf: [UInt8(packetID & 0xFF), UInt8((packetID >> 8) & 0xFF),
                                UInt8((packetID >> 16) & 0xFF), UInt8((packetID >> 24) & 0xFF)])
        var fr: [UInt8] = [0x12, UInt8(out.count)] // FromRadio.packet (LEN)
        fr.append(contentsOf: out)
        return fr
    }

    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))

    // 1. Запрос get: AdminMessage{getCannedMessageModuleMessagesRequest = true}
    let nGet = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        Int(meshc_enc_admin_get_canned_messages(ptr.baseAddress!, ptr.count, 201, 42))
    }
    check(nGet > 0, "get_canned закодирован")
    let adminGet = try decodeAdmin(Array(buf.prefix(nGet)), expectedID: 201)
    guard case .some(.getCannedMessageModuleMessagesRequest(let req))? = adminGet.payloadVariant
    else {
        failures.append("get_canned: ожидали getCannedMessageModuleMessagesRequest")
        return
    }
    check(req, "get_canned request = true")

    // 2. Установка: AdminMessage{setCannedMessageModuleMessages = "A|B|C"}
    let msgs = "Помогите|Ок|Извините"
    let nSet = msgs.withCString { msgPtr -> Int in
        buf.withUnsafeMutableBufferPointer { ptr -> Int in
            Int(meshc_enc_admin_set_canned_messages(ptr.baseAddress!, ptr.count,
                                                    202, 42, msgPtr, msgs.utf8.count))
        }
    }
    check(nSet > 0, "set_canned закодирован")
    let adminSet = try decodeAdmin(Array(buf.prefix(nSet)), expectedID: 202)
    guard case .some(.setCannedMessageModuleMessages(let s))? = adminSet.payloadVariant else {
        failures.append("set_canned: ожидали setCannedMessageModuleMessages")
        return
    }
    expectEqual(s, msgs, "set_canned messages через '|'")

    // 3. Пустая установка: поле 36 присутствует на проводе (len=0) —
    //    явная команда «очистить список»; SwiftProtobuf парсит её как
    //    установленный oneof-вариант с пустой строкой
    let nEmpty = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        Int(meshc_enc_admin_set_canned_messages(ptr.baseAddress!, ptr.count, 203, 42, nil, 0))
    }
    check(nEmpty > 0, "set_canned (пусто) закодирован")
    let adminEmpty = try decodeAdmin(Array(buf.prefix(nEmpty)), expectedID: 203)
    if case .some(.setCannedMessageModuleMessages(let s))? = adminEmpty.payloadVariant {
        expectEqual(s, "", "set_canned (пусто): пустая строка на проводе")
    } else {
        // SwiftProtobuf не пометил вариант — проверяем сырые байты:
        // AdminMessage payload ровно tag(36,LEN)+len=0 = [0xA2, 0x02, 0x00]
        let toRadio = try ToRadio(serializedBytes: Array(buf.prefix(nEmpty)))
        guard case .some(.packet(let pkt))? = toRadio.payloadVariant,
              case .some(.decoded(let data))? = pkt.payloadVariant else { return }
        check(data.payload.count == 3
              && data.payload[0] == 0xA2 && data.payload[1] == 0x02
              && data.payload[2] == 0x00,
              "set_canned (пусто): tag 36 LEN 0 на проводе")
    }

    // 4. Декод ответа: SwiftProtobuf FromRadio → MeshC (строка через '|')
    func cannedResponse(_ messages: String) throws -> [UInt8] {
        var admin = AdminMessage()
        admin.payloadVariant = .getCannedMessageModuleMessagesResponse(messages)
        var data = DataMessage()
        data.portnum = .adminApp
        data.payload = try admin.serializedData()
        var pkt = MeshPacket()
        pkt.id = 301
        pkt.from = 42
        pkt.to = 7
        pkt.decoded = data
        var fr = FromRadio()
        fr.payloadVariant = .packet(pkt)
        return [UInt8](try fr.serializedData())
    }

    let respBytes = try cannedResponse("A|B|C")
    var evt = MeshcFromRadioEvent()
    let ok = respBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evt)
    }
    check(ok, "canned response декодирован")
    check(evt.is_admin_response, "canned response: admin-ответ распознан")
    check(evt.has_canned_messages, "canned response: поле 11 передано")
    let raw = evtString(Int(MESHC_MAX_CANNED_LEN)) {
        meshc_evt_canned_messages(&evt, $0, Int(MESHC_MAX_CANNED_LEN))
    }
    expectEqual(raw, "A|B|C", "canned response: строка через '|'")

    // 5. Пустая строка ответа: SwiftProtobuf опускает пустую строку на проводе
    //    (proto3 default omission) — собираем AdminMessage{11: LEN 0} вручную
    let emptyResp = wrapAdminAsFromRadio([0x5A, 0x00], packetID: 302)
    var evtEmpty = MeshcFromRadioEvent()
    let okEmpty = emptyResp.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtEmpty)
    }
    check(okEmpty && evtEmpty.has_canned_messages, "canned response (пусто): поле передано")
    let rawEmpty = evtString(Int(MESHC_MAX_CANNED_LEN)) {
        meshc_evt_canned_messages(&evtEmpty, $0, Int(MESHC_MAX_CANNED_LEN))
    }
    expectEqual(rawEmpty, "", "canned response (пусто): пустая строка")

    // 6. Незнакомые поля AdminMessage молча пропускаются
    //    field 7 LEN 2 (мусор) + field 11 "x|y" + field 99 LEN 1 (мусор)
    let mixedAdmin: [UInt8] = [
        0x3A, 0x02, 0x01, 0x02,        // field 7, LEN 2 — неизвестно MeshC
        0x5A, 0x03, 0x78, 0x7C, 0x79,  // field 11: "x|y"
        0xF2, 0x06, 0x01, 0xFF,        // field 99, LEN 1 — неизвестно MeshC
    ]
    let mixedResp = wrapAdminAsFromRadio(mixedAdmin, packetID: 303)
    var evtMixed = MeshcFromRadioEvent()
    let okMixed = mixedResp.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtMixed)
    }
    check(okMixed && evtMixed.has_canned_messages, "canned response: незнакомые поля пропущены")
    let rawMixed = evtString(Int(MESHC_MAX_CANNED_LEN)) {
        meshc_evt_canned_messages(&evtMixed, $0, Int(MESHC_MAX_CANNED_LEN))
    }
    expectEqual(rawMixed, "x|y", "canned response: строка среди незнакомых полей")
}

// MARK: - Конфигурации модулей (ModuleConfig / PositionConfig) ↔ SwiftProtobuf

func testModuleConfigCrossValidation() throws {
    /// ToRadio → packet → decoded(ADMIN_APP) → AdminMessage (+ проверка пакета)
    func decodeAdmin(_ bytes: [UInt8], expectedID: UInt32) throws -> AdminMessage {
        let toRadio = try ToRadio(serializedBytes: bytes)
        guard case .some(.packet(let pkt))? = toRadio.payloadVariant else {
            failures.append("mc: ожидали packet")
            throw URLError(.badServerResponse)
        }
        expectEqual(pkt.id, expectedID, "mc: packet id")
        expectEqual(pkt.to, UInt32(42), "mc: packet to=my_node_num")
        guard case .some(.decoded(let data))? = pkt.payloadVariant else {
            failures.append("mc: ожидали decoded")
            throw URLError(.badServerResponse)
        }
        expectEqual(data.portnum, .adminApp, "mc: portnum")
        check(data.wantResponse, "mc: want_response=true (ACK/NAK по request_id)")
        return try AdminMessage(serializedBytes: data.payload)
    }

    /// Сырые байты AdminMessage → FromRadio{packet{decoded{ADMIN_APP}}}
    func wrapAdminAsFromRadio(_ adminBytes: [UInt8], packetID: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        out.append(0x0D) // MeshPacket.from (fixed32) = 42
        out.append(contentsOf: [42, 0, 0, 0])
        var data: [UInt8] = [0x08, 0x06] // Data.portnum = ADMIN_APP (6)
        data.append(0x12)                // Data.payload (LEN)
        data.append(UInt8(adminBytes.count))
        data.append(contentsOf: adminBytes)
        out.append(0x22) // MeshPacket.decoded (LEN)
        out.append(UInt8(data.count))
        out.append(contentsOf: data)
        out.append(0x35) // MeshPacket.id (fixed32)
        out.append(contentsOf: [UInt8(packetID & 0xFF), UInt8((packetID >> 8) & 0xFF),
                                UInt8((packetID >> 16) & 0xFF), UInt8((packetID >> 24) & 0xFF)])
        var fr: [UInt8] = [0x12, UInt8(out.count)] // FromRadio.packet (LEN)
        fr.append(contentsOf: out)
        return fr
    }

    var buf = [UInt8](repeating: 0, count: Int(MESHC_MAX_MSG_LEN))

    // 1. Запросы get: AdminMessage{get_module_config_request = type}
    let getCases: [(UInt32, AdminMessage.ModuleConfigType, String)] = [
        (MESHC_MC_TELEMETRY_CONFIG, .telemetryConfig, "telemetry"),
        (MESHC_MC_NEIGHBORINFO_CONFIG, .neighborinfoConfig, "neighbor_info"),
        (MESHC_MC_STOREFORWARD_CONFIG, .storeforwardConfig, "store_forward"),
        (MESHC_MC_EXTNOTIF_CONFIG, .extnotifConfig, "extnotif"),
    ]
    for (i, tc) in getCases.enumerated() {
        let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
            Int(meshc_enc_admin_get_module_config(ptr.baseAddress!, ptr.count,
                                                  UInt32(501 + i), 42, tc.0))
        }
        check(n > 0, "mc get \(tc.2): закодирован")
        let admin = try decodeAdmin(Array(buf.prefix(n)), expectedID: UInt32(501 + i))
        guard case .some(.getModuleConfigRequest(let got))? = admin.payloadVariant else {
            failures.append("mc get \(tc.2): ожидали getModuleConfigRequest")
            continue
        }
        expectEqual(got, tc.1, "mc get \(tc.2): ModuleConfigType")
    }
    // Запрос position: AdminMessage{get_config_request = positionConfig}
    let nPosGet = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        Int(meshc_enc_admin_get_position_config(ptr.baseAddress!, ptr.count, 505, 42))
    }
    check(nPosGet > 0, "mc get position: закодирован")
    let adminPosGet = try decodeAdmin(Array(buf.prefix(nPosGet)), expectedID: 505)
    guard case .some(.getConfigRequest(let cfgType))? = adminPosGet.payloadVariant else {
        failures.append("mc get position: ожидали getConfigRequest")
        throw URLError(.badServerResponse)
    }
    expectEqual(cfgType, AdminMessage.ConfigType.positionConfig, "mc get position: ConfigType")

    // 2. Установка telemetry: MeshC-байты побайтно == сериализация SwiftProtobuf
    //    (порядок полей + proto3 default omission совпадают — golden wire)
    var telSP = ModuleConfig.TelemetryConfig()
    telSP.deviceUpdateInterval = 3600
    telSP.environmentUpdateInterval = 7200
    telSP.environmentMeasurementEnabled = true
    telSP.deviceTelemetryEnabled = true
    var mcSP = ModuleConfig()
    mcSP.payloadVariant = .telemetry(telSP)
    var adminSP = AdminMessage()
    adminSP.payloadVariant = .setModuleConfig(mcSP)
    let adminSPBytes = [UInt8](try adminSP.serializedData())

    let nSetTel = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        var t = MeshcAdminTelemetry()
        t.packet_id = 506
        t.my_node_num = 42
        t.device_update_interval = 3600
        t.environment_update_interval = 7200
        t.environment_measurement_enabled = true
        t.device_telemetry_enabled = true
        return Int(meshc_enc_admin_set_telemetry(ptr.baseAddress!, ptr.count, &t))
    }
    check(nSetTel > 0, "mc set telemetry: закодирован")
    let parsedTel = try decodeAdmin(Array(buf.prefix(nSetTel)), expectedID: 506)
    guard case .some(.setModuleConfig(let gotMc))? = parsedTel.payloadVariant,
          case .some(.telemetry(let gotTel))? = gotMc.payloadVariant else {
        failures.append("mc set telemetry: ожидали setModuleConfig{telemetry}")
        throw URLError(.badServerResponse)
    }
    expectEqual(gotTel.deviceUpdateInterval, UInt32(3600), "mc set telemetry: device_update_interval")
    expectEqual(gotTel.environmentUpdateInterval, UInt32(7200), "mc set telemetry: environment_update_interval")
    check(gotTel.environmentMeasurementEnabled, "mc set telemetry: environment_measurement_enabled")
    check(gotTel.deviceTelemetryEnabled, "mc set telemetry: device_telemetry_enabled")
    let toRadioTel = try ToRadio(serializedBytes: Array(buf.prefix(nSetTel)))
    guard case .some(.packet(let pktTel))? = toRadioTel.payloadVariant,
          case .some(.decoded(let dataTel))? = pktTel.payloadVariant else {
        failures.append("mc set telemetry: ожидали decoded")
        throw URLError(.badServerResponse)
    }
    expectEqual(Array(dataTel.payload), adminSPBytes, "mc set telemetry: wire == SwiftProtobuf")

    // 3. Установка neighbor_info / store_forward / external_notification — структура
    let nSetNI = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        var ni = MeshcAdminNeighborInfo()
        ni.packet_id = 507
        ni.my_node_num = 42
        ni.enabled = true
        ni.update_interval = 21600
        ni.transmit_over_lora = true
        return Int(meshc_enc_admin_set_neighbor_info(ptr.baseAddress!, ptr.count, &ni))
    }
    check(nSetNI > 0, "mc set neighbor_info: закодирован")
    let parsedNI = try decodeAdmin(Array(buf.prefix(nSetNI)), expectedID: 507)
    guard case .some(.setModuleConfig(let gotMcNI))? = parsedNI.payloadVariant,
          case .some(.neighborInfo(let gotNI))? = gotMcNI.payloadVariant else {
        failures.append("mc set neighbor_info: ожидали setModuleConfig{neighbor_info}")
        throw URLError(.badServerResponse)
    }
    check(gotNI.enabled, "mc set neighbor_info: enabled")
    expectEqual(gotNI.updateInterval, UInt32(21600), "mc set neighbor_info: update_interval")
    check(gotNI.transmitOverLora, "mc set neighbor_info: transmit_over_lora")

    let nSetSF = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        var sf = MeshcAdminStoreForward()
        sf.packet_id = 508
        sf.my_node_num = 42
        sf.enabled = true
        sf.heartbeat = true
        sf.records = 100
        sf.history_return_max = 25
        sf.history_return_window = 240
        sf.is_server = false
        return Int(meshc_enc_admin_set_store_forward(ptr.baseAddress!, ptr.count, &sf))
    }
    check(nSetSF > 0, "mc set store_forward: закодирован")
    let parsedSF = try decodeAdmin(Array(buf.prefix(nSetSF)), expectedID: 508)
    guard case .some(.setModuleConfig(let gotMcSF))? = parsedSF.payloadVariant,
          case .some(.storeForward(let gotSF))? = gotMcSF.payloadVariant else {
        failures.append("mc set store_forward: ожидали setModuleConfig{store_forward}")
        throw URLError(.badServerResponse)
    }
    check(gotSF.enabled && gotSF.heartbeat, "mc set store_forward: enabled/heartbeat")
    expectEqual(gotSF.records, UInt32(100), "mc set store_forward: records")
    expectEqual(gotSF.historyReturnMax, UInt32(25), "mc set store_forward: history_return_max")
    expectEqual(gotSF.historyReturnWindow, UInt32(240), "mc set store_forward: history_return_window")
    check(!gotSF.isServer, "mc set store_forward: is_server=false")

    let nSetEN = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        var en = MeshcAdminExternalNotification()
        en.packet_id = 509
        en.my_node_num = 42
        en.enabled = true
        en.output_ms = 1000
        en.output = 13
        en.active = true
        en.alert_message = true
        en.alert_bell = true
        en.use_pwm = false
        en.output_vibra = 0
        en.output_buzzer = 4
        en.alert_message_vibra = true
        en.alert_message_buzzer = false
        en.alert_bell_vibra = false
        en.alert_bell_buzzer = true
        en.nag_timeout = 60
        en.use_i2s_as_buzzer = false
        return Int(meshc_enc_admin_set_external_notification(ptr.baseAddress!, ptr.count, &en))
    }
    check(nSetEN > 0, "mc set external_notification: закодирован")
    let parsedEN = try decodeAdmin(Array(buf.prefix(nSetEN)), expectedID: 509)
    guard case .some(.setModuleConfig(let gotMcEN))? = parsedEN.payloadVariant,
          case .some(.externalNotification(let gotEN))? = gotMcEN.payloadVariant else {
        failures.append("mc set external_notification: ожидали setModuleConfig{external_notification}")
        throw URLError(.badServerResponse)
    }
    check(gotEN.enabled && gotEN.active && gotEN.alertMessage && gotEN.alertBell,
          "mc set external_notification: bool-поля")
    expectEqual(gotEN.outputMs, UInt32(1000), "mc set external_notification: output_ms")
    expectEqual(gotEN.output, UInt32(13), "mc set external_notification: output")
    expectEqual(gotEN.outputBuzzer, UInt32(4), "mc set external_notification: output_buzzer")
    check(gotEN.alertMessageVibra && gotEN.alertBellBuzzer && !gotEN.alertMessageBuzzer,
          "mc set external_notification: vibra/buzzer-алерты")
    expectEqual(gotEN.nagTimeout, UInt32(60), "mc set external_notification: nag_timeout")
    check(!gotEN.usePwm && !gotEN.useI2SAsBuzzer, "mc set external_notification: pwm/i2s=false")

    // 4. Установка position_config: AdminMessage{set_config = Config{position}}
    let nSetPos = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        var p = MeshcAdminPositionConfig()
        p.packet_id = 510
        p.my_node_num = 42
        p.position_broadcast_secs = 3600
        p.position_broadcast_smart_enabled = true
        p.fixed_position = false
        p.gps_enabled = true
        p.gps_update_interval = 120
        p.gps_attempt_time = 30
        p.position_flags = 0x0001 // ALTITUDE
        p.broadcast_smart_minimum_interval_secs = 900
        p.gps_mode = 1 // enabled
        return Int(meshc_enc_admin_set_position_config(ptr.baseAddress!, ptr.count, &p))
    }
    check(nSetPos > 0, "mc set position_config: закодирован")
    let parsedPos = try decodeAdmin(Array(buf.prefix(nSetPos)), expectedID: 510)
    guard case .some(.setConfig(let gotCfg))? = parsedPos.payloadVariant,
          case .some(.position(let gotPosCfg))? = gotCfg.payloadVariant else {
        failures.append("mc set position_config: ожидали setConfig{position}")
        throw URLError(.badServerResponse)
    }
    expectEqual(gotPosCfg.positionBroadcastSecs, UInt32(3600), "mc set position: broadcast_secs")
    check(gotPosCfg.positionBroadcastSmartEnabled, "mc set position: smart_enabled")
    check(gotPosCfg.gpsEnabled, "mc set position: gps_enabled")
    expectEqual(gotPosCfg.gpsUpdateInterval, UInt32(120), "mc set position: gps_update_interval")
    expectEqual(gotPosCfg.gpsAttemptTime, UInt32(30), "mc set position: gps_attempt_time")
    expectEqual(gotPosCfg.positionFlags, UInt32(0x0001), "mc set position: position_flags")
    expectEqual(gotPosCfg.broadcastSmartMinimumIntervalSecs, UInt32(900),
                "mc set position: smart_min_interval")
    expectEqual(gotPosCfg.gpsMode.rawValue, 1, "mc set position: gps_mode")
    check(!gotPosCfg.fixedPosition, "mc set position: fixed_position=false")

    // 5. Декод ответов: SwiftProtobuf FromRadio → MeshC
    func moduleConfigResponse(_ mc: ModuleConfig, id: UInt32) throws -> [UInt8] {
        var admin = AdminMessage()
        admin.payloadVariant = .getModuleConfigResponse(mc)
        var data = DataMessage()
        data.portnum = .adminApp
        data.payload = try admin.serializedData()
        var pkt = MeshPacket()
        pkt.id = id
        pkt.from = 42
        pkt.to = 7
        pkt.decoded = data
        var fr = FromRadio()
        fr.payloadVariant = .packet(pkt)
        return [UInt8](try fr.serializedData())
    }

    // 5a. telemetry: device=3600, env=7200, env_measurement=true, air_quality_interval=600
    var telResp = ModuleConfig.TelemetryConfig()
    telResp.deviceUpdateInterval = 3600
    telResp.environmentUpdateInterval = 7200
    telResp.environmentMeasurementEnabled = true
    telResp.airQualityEnabled = true
    telResp.airQualityInterval = 600
    telResp.healthUpdateInterval = 0 // proto3 default — на проводе опускается
    var mcResp = ModuleConfig()
    mcResp.payloadVariant = .telemetry(telResp)
    let respBytes = try moduleConfigResponse(mcResp, id: 511)
    var evt = MeshcFromRadioEvent()
    let okResp = respBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evt)
    }
    check(okResp, "mc response telemetry: декодирован")
    check(evt.is_admin_response, "mc response telemetry: admin-ответ")
    check(evt.mc_present, "mc response telemetry: секция получена")
    expectEqual(evt.mc_module, Int32(MESHC_MC_TELEMETRY_CONFIG), "mc response telemetry: module")
    expectEqual(evt.mc_tel_device_update_interval, UInt32(3600), "mc response telemetry: device_update_interval")
    expectEqual(evt.mc_tel_environment_update_interval, UInt32(7200), "mc response telemetry: environment_update_interval")
    check(evt.mc_tel_environment_measurement_enabled, "mc response telemetry: environment_measurement_enabled")
    check(evt.mc_tel_air_quality_enabled, "mc response telemetry: air_quality_enabled")
    expectEqual(evt.mc_tel_air_quality_interval, UInt32(600), "mc response telemetry: air_quality_interval")
    // Отсутствующее поле (0 на проводе опущено) → sentinel UINT32_MAX
    expectEqual(evt.mc_tel_health_update_interval, UInt32.max, "mc response telemetry: сентинел health_update_interval")
    check(!evt.mc_tel_device_telemetry_enabled, "mc response telemetry: отсутствующий bool = false")

    // 5b. neighbor_info: enabled=true, update_interval=14400
    var niResp = ModuleConfig.NeighborInfoConfig()
    niResp.enabled = true
    niResp.updateInterval = 14400
    niResp.transmitOverLora = false
    var mcNI = ModuleConfig()
    mcNI.payloadVariant = .neighborInfo(niResp)
    let niBytes = try moduleConfigResponse(mcNI, id: 512)
    var evtNI = MeshcFromRadioEvent()
    let okNI = niBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtNI)
    }
    check(okNI && evtNI.mc_present, "mc response neighbor_info: декодирован")
    expectEqual(evtNI.mc_module, Int32(MESHC_MC_NEIGHBORINFO_CONFIG), "mc response neighbor_info: module")
    check(evtNI.mc_ni_enabled, "mc response neighbor_info: enabled")
    expectEqual(evtNI.mc_ni_update_interval, UInt32(14400), "mc response neighbor_info: update_interval")
    check(!evtNI.mc_ni_transmit_over_lora, "mc response neighbor_info: transmit_over_lora=false")

    // 5c. store_forward: enabled=true, records=250, is_server=true
    var sfResp = ModuleConfig.StoreForwardConfig()
    sfResp.enabled = true
    sfResp.records = 250
    sfResp.isServer = true
    var mcSF = ModuleConfig()
    mcSF.payloadVariant = .storeForward(sfResp)
    let sfBytes = try moduleConfigResponse(mcSF, id: 513)
    var evtSF = MeshcFromRadioEvent()
    let okSF = sfBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtSF)
    }
    check(okSF && evtSF.mc_present, "mc response store_forward: декодирован")
    expectEqual(evtSF.mc_module, Int32(MESHC_MC_STOREFORWARD_CONFIG), "mc response store_forward: module")
    check(evtSF.mc_sf_enabled && evtSF.mc_sf_is_server, "mc response store_forward: bool-поля")
    expectEqual(evtSF.mc_sf_records, UInt32(250), "mc response store_forward: records")

    // 5d. external_notification: enabled=true, output_ms=500, nag_timeout=60
    var enResp = ModuleConfig.ExternalNotificationConfig()
    enResp.enabled = true
    enResp.outputMs = 500
    enResp.nagTimeout = 60
    enResp.alertMessage = true
    var mcEN = ModuleConfig()
    mcEN.payloadVariant = .externalNotification(enResp)
    let enBytes = try moduleConfigResponse(mcEN, id: 514)
    var evtEN = MeshcFromRadioEvent()
    let okEN = enBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtEN)
    }
    check(okEN && evtEN.mc_present, "mc response external_notification: декодирован")
    expectEqual(evtEN.mc_module, Int32(MESHC_MC_EXTNOTIF_CONFIG), "mc response external_notification: module")
    check(evtEN.mc_en_enabled && evtEN.mc_en_alert_message, "mc response external_notification: bool-поля")
    expectEqual(evtEN.mc_en_output_ms, UInt32(500), "mc response external_notification: output_ms")
    expectEqual(evtEN.mc_en_nag_timeout, UInt32(60), "mc response external_notification: nag_timeout")

    // 5e. Незнакомая секция (mqtt) → mc_present=false, разбор не падает
    var mqttResp = ModuleConfig.MQTTConfig()
    mqttResp.enabled = true
    mqttResp.address = "broker.example"
    var mcMqtt = ModuleConfig()
    mcMqtt.payloadVariant = .mqtt(mqttResp)
    let mqttBytes = try moduleConfigResponse(mcMqtt, id: 515)
    var evtMqtt = MeshcFromRadioEvent()
    let okMqtt = mqttBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtMqtt)
    }
    check(okMqtt, "mc response mqtt: не ломает разбор")
    check(!evtMqtt.mc_present && evtMqtt.mc_module == -1, "mc response mqtt: mc_present=false")

    // 5f. PositionConfig: ответ get_config_response (AdminMessage{6: Config{position}})
    var posResp = Config.PositionConfig()
    posResp.positionBroadcastSecs = 7200
    posResp.positionBroadcastSmartEnabled = true
    posResp.fixedPosition = true
    posResp.gpsEnabled = false
    posResp.gpsUpdateInterval = 0
    var cfgResp = Config()
    cfgResp.payloadVariant = .position(posResp)
    var adminPosResp = AdminMessage()
    adminPosResp.payloadVariant = .getConfigResponse(cfgResp)
    var dataPos = DataMessage()
    dataPos.portnum = .adminApp
    dataPos.payload = try adminPosResp.serializedData()
    var pktPos = MeshPacket()
    pktPos.id = 516
    pktPos.from = 42
    pktPos.to = 7
    pktPos.decoded = dataPos
    var frPos = FromRadio()
    frPos.payloadVariant = .packet(pktPos)
    let posBytes = [UInt8](try frPos.serializedData())
    var evtPos = MeshcFromRadioEvent()
    let okPos = posBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtPos)
    }
    check(okPos && evtPos.has_pos_config, "mc response position: get_config_response декодирован")
    expectEqual(evtPos.pos_cfg_broadcast_secs, UInt32(7200), "mc response position: broadcast_secs")
    check(evtPos.pos_cfg_smart_enabled && evtPos.pos_cfg_fixed_position,
          "mc response position: smart/fixed bool")
    expectEqual(evtPos.position_fixed, Int32(1), "mc response position: position_fixed (старая семантика)")
    expectEqual(evtPos.pos_cfg_gps_update_interval, UInt32.max, "mc response position: сентинел gps_update_interval")

    // 5g. PositionConfig из config-дампа (FromRadio.config → Config{position})
    var frDump = FromRadio()
    frDump.payloadVariant = .config(cfgResp)
    let dumpBytes = [UInt8](try frDump.serializedData())
    var evtDump = MeshcFromRadioEvent()
    let okDump = dumpBytes.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtDump)
    }
    check(okDump && evtDump.type == MESHC_EVT_CONFIG && evtDump.has_pos_config,
          "mc response position: config-дамп декодирован")
    expectEqual(evtDump.pos_cfg_broadcast_secs, UInt32(7200), "mc response position (дамп): broadcast_secs")
    check(evtDump.pos_cfg_fixed_position, "mc response position (дамп): fixed_position")

    // 6. Round-trip copy-modify-send: SwiftProtobuf-ответ → MeshC decode →
    //    MeshC encode (правка одного поля) → SwiftProtobuf parse
    let rtResp = try moduleConfigResponse(mcResp, id: 517)
    var evtRT = MeshcFromRadioEvent()
    let okRT = rtResp.withUnsafeBufferPointer {
        meshc_dec_from_radio($0.baseAddress!, $0.count, &evtRT)
    }
    check(okRT && evtRT.mc_present, "round-trip: исходный ответ декодирован")
    let nRT = buf.withUnsafeMutableBufferPointer { ptr -> Int in
        var t = MeshcAdminTelemetry()
        t.packet_id = 518
        t.my_node_num = 42
        // Правка: device_update_interval 3600 → 900; остальное — из ответа
        t.device_update_interval = 900
        t.environment_update_interval = evtRT.mc_tel_environment_update_interval == UInt32.max
            ? 0 : evtRT.mc_tel_environment_update_interval
        t.environment_measurement_enabled = evtRT.mc_tel_environment_measurement_enabled
        t.environment_screen_enabled = evtRT.mc_tel_environment_screen_enabled
        t.environment_display_fahrenheit = evtRT.mc_tel_environment_display_fahrenheit
        t.air_quality_enabled = evtRT.mc_tel_air_quality_enabled
        t.air_quality_interval = evtRT.mc_tel_air_quality_interval == UInt32.max
            ? 0 : evtRT.mc_tel_air_quality_interval
        t.power_measurement_enabled = evtRT.mc_tel_power_measurement_enabled
        t.power_update_interval = evtRT.mc_tel_power_update_interval == UInt32.max
            ? 0 : evtRT.mc_tel_power_update_interval
        t.power_screen_enabled = evtRT.mc_tel_power_screen_enabled
        t.health_measurement_enabled = evtRT.mc_tel_health_measurement_enabled
        t.health_update_interval = evtRT.mc_tel_health_update_interval == UInt32.max
            ? 0 : evtRT.mc_tel_health_update_interval
        t.health_screen_enabled = evtRT.mc_tel_health_screen_enabled
        t.device_telemetry_enabled = evtRT.mc_tel_device_telemetry_enabled
        t.air_quality_screen_enabled = evtRT.mc_tel_air_quality_screen_enabled
        return Int(meshc_enc_admin_set_telemetry(ptr.baseAddress!, ptr.count, &t))
    }
    check(nRT > 0, "round-trip: правленая секция закодирована")
    let parsedRT = try decodeAdmin(Array(buf.prefix(nRT)), expectedID: 518)
    guard case .some(.setModuleConfig(let gotMcRT))? = parsedRT.payloadVariant,
          case .some(.telemetry(let gotTelRT))? = gotMcRT.payloadVariant else {
        failures.append("round-trip: ожидали setModuleConfig{telemetry}")
        throw URLError(.badServerResponse)
    }
    expectEqual(gotTelRT.deviceUpdateInterval, UInt32(900), "round-trip: значение изменено")
    expectEqual(gotTelRT.environmentUpdateInterval, UInt32(7200), "round-trip: environment сохранён")
    check(gotTelRT.environmentMeasurementEnabled, "round-trip: environment_measurement сохранён")
    expectEqual(gotTelRT.airQualityInterval, UInt32(600), "round-trip: air_quality_interval сохранён")
    check(!gotTelRT.deviceTelemetryEnabled, "round-trip: отсутствующее поле = false")
}

// ---- GeoMath: расстояния/пеленги (фича «расстояние и пеленг до ноды») ----

func testGeoMath() {
    // 1° широты ≈ 111.2 км (меридиан ≈ 40026 км / 360)
    let dLat = GeoMath.distanceKm(lat1: 0, lon1: 0, lat2: 1, lon2: 0)
    check(abs(dLat - 111.19) < 0.5, "GeoMath: 1° широты ≈ 111 км (получено \(dLat))")
    // Москва → Санкт-Петербург: большая дуга ≈ 630–640 км
    let dMsKb = GeoMath.distanceKm(lat1: 55.75, lon1: 37.62, lat2: 59.94, lon2: 30.31)
    check(dMsKb > 600 && dMsKb < 660, "GeoMath: Москва–СПб ≈ 630 км (получено \(dMsKb))")
    // Расстояние симметрично
    let dRev = GeoMath.distanceKm(lat1: 59.94, lon1: 30.31, lat2: 55.75, lon2: 37.62)
    check(abs(dRev - dMsKb) < 1e-6, "GeoMath: расстояние симметрично")
    // Пеленг: север = 0°, восток = 90°, юг = 180°
    check(abs(GeoMath.bearingDeg(lat1: 0, lon1: 0, lat2: 1, lon2: 0)) < 0.01,
          "GeoMath: пеленг на север = 0")
    let east = GeoMath.bearingDeg(lat1: 0, lon1: 0, lat2: 0, lon2: 1)
    check(abs(east - 90) < 0.01, "GeoMath: пеленг на восток = 90 (получено \(east))")
    let south = GeoMath.bearingDeg(lat1: 1, lon1: 0, lat2: 0, lon2: 0)
    check(abs(south - 180) < 0.01, "GeoMath: пеленг на юг = 180 (получено \(south))")
    // 8-пунктовая роза ветров
    check(GeoMath.compassRussian(0) == "С", "GeoMath: роза 0° = С")
    check(GeoMath.compassRussian(45) == "СВ", "GeoMath: роза 45° = СВ")
    check(GeoMath.compassRussian(90) == "В", "GeoMath: роза 90° = В")
    check(GeoMath.compassRussian(180) == "Ю", "GeoMath: роза 180° = Ю")
    check(GeoMath.compassRussian(225) == "ЮЗ", "GeoMath: роза 225° = ЮЗ")
    check(GeoMath.compassRussian(350) == "С", "GeoMath: роза 350° = С")
    // Текст расстояния
    check(GeoMath.distanceText(0.85) == "850 m", "GeoMath: текст «850 m»")
    check(GeoMath.distanceText(12.44) == "12.4 km", "GeoMath: текст «12.4 km»")
    check(GeoMath.distanceText(1.0) == "1.0 km", "GeoMath: текст «1.0 km» (≥1 км — один знак)")
}

// ---- Ручная позиция: валидность координат и персист в ChatStore ----
// (фича «координаты из настроек переживают перезапуск; своя нода с
// валидной позицией видна в списке и даёт переход на карту»)

func testNodeHasValidPosition() {
    var node = MeshNode(num: 1, longName: "", shortName: "", userID: "", lastHeard: nil)
    check(!node.hasValidPosition, "hasValidPosition: координат нет — false")
    node.latitude = 0
    node.longitude = 0
    check(!node.hasValidPosition, "hasValidPosition: (0,0) = GPS без фикса — false")
    node.latitude = 55.7558
    node.longitude = 37.6173
    check(node.hasValidPosition, "hasValidPosition: реальные координаты — true")
    node.latitude = nil
    check(!node.hasValidPosition, "hasValidPosition: широта nil — false")
}

// ---- TraceRoutePath: геометрия маршрута трассировки на карте (фича 2.4) ----

func testTraceRoutePath() {
    // Цепочка: своя(1) → hop A(2) → hop B(3) → целевая(4); у B нет позиции
    let positions: [UInt32: (lat: Double, lon: Double)] = [
        1: (55.0, 37.0),
        2: (56.0, 37.0),
        4: (58.0, 37.0),
    ]
    let path = TraceRoutePath.build(route: [1, 2, 3, 4], ownNodeNum: 1, positions: positions)
    check(path != nil, "TraceRoutePath: маршрут строится")
    expectEqual(path?.points.count, 3, "TraceRoutePath: hop без позиции (3) пропущен в геометрии")
    expectEqual(path?.points.map { $0.nodeNum }, [1, 2, 4],
                "TraceRoutePath: порядок цепочки своя → hop-и → целевая")
    expectEqual(path?.hopCount, 2, "TraceRoutePath: промежуточных hop-ов 2")
    expectEqual(path?.missingCount, 1, "TraceRoutePath: 1 узел без позиции")
    expectEqual(path?.points[0].badge, nil, "TraceRoutePath: своя нода — без бейджа")
    expectEqual(path?.points[1].badge, 1, "TraceRoutePath: hop A — бейдж 1")
    expectEqual(path?.points[2].badge, nil, "TraceRoutePath: целевая нода — без бейджа")

    // Нумерация бейджей не смещается при пропуске hop-а без позиции:
    // своя(1) → A(2) → B(3, без позиции) → C(4) → целевая(5)
    let positions2: [UInt32: (lat: Double, lon: Double)] = [
        1: (55.0, 37.0), 2: (56.0, 37.0), 4: (57.0, 37.0), 5: (58.0, 37.0),
    ]
    let path2 = TraceRoutePath.build(route: [1, 2, 3, 4, 5], ownNodeNum: 1, positions: positions2)
    expectEqual(path2?.hopCount, 3, "TraceRoutePath: hop-ов 3 (B без позиции тоже считается)")
    expectEqual(path2?.missingCount, 1, "TraceRoutePath: 1 без позиции")
    expectEqual(path2?.points.compactMap { $0.badge }, [1, 3],
                "TraceRoutePath: бейджи сохраняют номер hop-а (пропуск виден)")

    // (0,0) = позиция не задана (паритет с hasValidPosition)
    let path3 = TraceRoutePath.build(route: [1, 2], ownNodeNum: 1,
                                     positions: [1: (55.0, 37.0), 2: (0.0, 0.0)])
    expectEqual(path3?.points.count, 1, "TraceRoutePath: (0,0) цели — пропущен")
    expectEqual(path3?.hopCount, 0, "TraceRoutePath: прямая связь — hop-ов 0")
    expectEqual(path3?.missingCount, 1, "TraceRoutePath: цель без позиции — 1")

    // Пустой/отсутствующий маршрут — nil (карта рисует прежнюю прямую)
    check(TraceRoutePath.build(route: nil, ownNodeNum: 1, positions: positions) == nil,
          "TraceRoutePath: nil-маршрут — nil")
    check(TraceRoutePath.build(route: [], ownNodeNum: 1, positions: positions) == nil,
          "TraceRoutePath: пустой маршрут — nil")

    // pkt_to == 0: цепочка начинается с первого hop-а (он промежуточный)
    let path4 = TraceRoutePath.build(route: [2, 3, 4], ownNodeNum: 1,
                                     positions: [2: (55.0, 37.0), 3: (56.0, 37.0), 4: (57.0, 37.0)])
    expectEqual(path4?.hopCount, 2, "TraceRoutePath: без своей ноды в цепочке hop-ов 2")
    expectEqual(path4?.points.map { $0.badge }, [1, 2, nil],
                "TraceRoutePath: первый элемент — hop (бейдж 1), цель — без бейджа")

    // Легенда и склонение (паритет с Android TraceRoutePath)
    expectEqual(TraceRoutePath.hopsWord(1), "1 хоп", "hopsWord(1)")
    expectEqual(TraceRoutePath.hopsWord(2), "2 хопа", "hopsWord(2)")
    expectEqual(TraceRoutePath.hopsWord(5), "5 хопов", "hopsWord(5)")
    expectEqual(TraceRoutePath.hopsWord(11), "11 хопов", "hopsWord(11)")
    expectEqual(TraceRoutePath.legend(hopCount: 3, missingCount: 0),
                "Маршрут: 3 хопа", "legend без пропусков")
    expectEqual(TraceRoutePath.legend(hopCount: 3, missingCount: 1),
                "Маршрут: 3 хопа, 1 без позиции", "legend с пропусками")
    expectEqual(TraceRoutePath.legend(hopCount: 0, missingCount: 0),
                "Маршрут: прямая связь", "legend без hop-ов")
}

func testManualPositionCodableRoundTrip() throws {
    let mp = ManualPosition(latitude: -12.34, longitude: 56.78, altitude: nil)
    let data = try JSONEncoder().encode(mp)
    let back = try JSONDecoder().decode(ManualPosition.self, from: data)
    check(back == mp, "ManualPosition: Codable round-trip (altitude nil)")
    let mp2 = ManualPosition(latitude: 1.0, longitude: 2.0, altitude: 300)
    let back2 = try JSONDecoder().decode(ManualPosition.self, from: try JSONEncoder().encode(mp2))
    check(back2 == mp2, "ManualPosition: Codable round-trip (altitude 300)")
}

func testChatStoreManualPositionPersistence() throws {
    // Временный файл (не трогаем Application Support реального приложения)
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    let store = ChatStore(fileURL: dir.appendingPathComponent("chats.json"))
    defer { try? FileManager.default.removeItem(at: dir) }

    // Позиция не задавалась — nil
    check(store.load().manualPosition == nil, "ChatStore: позиция не задана — nil")

    // «Задать координаты» → переживают «перезапуск» (новая загрузка из файла)
    let mp = ManualPosition(latitude: 55.7558, longitude: 37.6173, altitude: 200)
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), manualPosition: mp)
    let loaded = store.load()
    check(loaded.manualPosition != nil, "ChatStore: позиция восстановлена")
    expectEqual(loaded.manualPosition?.latitude, mp.latitude, "ChatStore: широта")
    expectEqual(loaded.manualPosition?.longitude, mp.longitude, "ChatStore: долгота")
    expectEqual(loaded.manualPosition?.altitude, mp.altitude, "ChatStore: высота")

    // «Сбросить» → после перезапуска позиции нет
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), manualPosition: nil)
    check(store.load().manualPosition == nil, "ChatStore: сброшенная позиция — nil")
}

func testChatStoreShowChannelPositionsPersistence() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    let store = ChatStore(fileURL: dir.appendingPathComponent("chats.json"))
    defer { try? FileManager.default.removeItem(at: dir) }

    // Файла нет / старое формат без поля — по умолчанию выключено
    check(store.load().showChannelPositions == false, "ChatStore: по умолчанию выключено")

    // Включить → переживает «перезапуск» (новая загрузка из файла)
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), showChannelPositions: true)
    check(store.load().showChannelPositions == true, "ChatStore: настройка восстановлена")

    // Выключить → после перезапуска снова выключено
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), showChannelPositions: false)
    check(store.load().showChannelPositions == false, "ChatStore: выключенная настройка")
}

func testChatStoreChannelMutedPersistence() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    let store = ChatStore(fileURL: dir.appendingPathComponent("chats.json"))
    defer { try? FileManager.default.removeItem(at: dir) }

    // Файла нет / старый формат без поля — заглушённых каналов нет по умолчанию
    check(store.load().mutedChannels.isEmpty, "ChatStore: по умолчанию нет заглушённых каналов")

    // Заглушить → переживает «перезапуск» (новая загрузка из файла)
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), channelMuted: [0, 2])
    let reloaded = store.load()
    check(reloaded.mutedChannels == Set([Int32(0), Int32(2)]), "ChatStore: заглушённые каналы восстановлены")

    // Снять заглушение → после перезапуска снова не заглушено
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), channelMuted: [])
    check(store.load().mutedChannels.isEmpty, "ChatStore: снятие заглушения переживает перезапуск")
}

func testChatStoreAlertSettingsPersistence() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    let store = ChatStore(fileURL: dir.appendingPathComponent("chats.json"))
    defer { try? FileManager.default.removeItem(at: dir) }

    // Файла нет / старый формат без поля — дефолты: включено, только
    // избранные, 20%, 24 ч
    let def = store.load()
    check(def.alertsEnabled && def.alertsFavoritesOnly
          && def.batteryAlertThreshold == 20 && def.notHeardAlertHours == 24,
          "ChatStore: дефолты алертов")

    // Изменить → переживает «перезапуск» (новая загрузка из файла)
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(),
               alertsEnabled: false, alertsFavoritesOnly: false,
               batteryAlertThreshold: 30, notHeardAlertHours: 48)
    let reloaded = store.load()
    check(!reloaded.alertsEnabled && !reloaded.alertsFavoritesOnly,
          "ChatStore: переключатели алертов восстановлены")
    check(reloaded.batteryAlertThreshold == 30 && reloaded.notHeardAlertHours == 48,
          "ChatStore: пороги алертов восстановлены")
}

func testChatStoreKnownNodesPersistence() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    let store = ChatStore(fileURL: dir.appendingPathComponent("chats.json"))
    defer { try? FileManager.default.removeItem(at: dir) }

    // Файла нет / старый формат без поля — известных нод нет по умолчанию
    check(store.load().knownNodes.isEmpty, "ChatStore: известных нод нет по умолчанию")

    // Записать → переживает «перезапуск» (новая загрузка из файла)
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), knownNodes: [42, 999])
    check(store.load().knownNodes == Set([UInt32(42), UInt32(999)]),
          "ChatStore: известные ноды восстановлены")
}

func testChatStoreDebouncedSave() throws {
    // Debounce записи: несколько save() в окне интервала объединяются
    // (побеждает последнее состояние); load()/flushNow() видят его всегда
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    let fileURL = dir.appendingPathComponent("chats.json")
    let store = ChatStore(fileURL: fileURL)
    defer { try? FileManager.default.removeItem(at: dir) }

    func snap(_ count: Int) {
        store.save(direct: [:], channels: [:], reactions: [:], unread: ["node:1": count],
                   prefs: NodePrefs())
    }
    snap(5)
    snap(7) // второе сохранение в окне debounce заменяет первое
    // load() автоматически сбрасывает отложенную запись
    check(store.load().unread["node:1"] == 7, "ChatStore: debounce — load() видит последнее состояние")

    snap(9)
    store.flushNow() // принудительная запись без load()
    let fresh = ChatStore(fileURL: fileURL)
    check(fresh.load().unread["node:1"] == 9, "ChatStore: flushNow() записывает на диск")
}

// ---- Миграция chats.json → SQLite (ROADMAP 1.0.0 п.2, этап A3) ----
// JSON пишется руками (ChatArchive internal — вне модуля): повторяет формат
// старой версии (ключи = имена свойств Codable, опциональные поля опущены,
// даты ISO8601, статусы — строковые rawValue).

func testChatStoreMigrationFromJSON() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("chats.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    let json = """
    {
      "direct": {
        "100": [
          {"packetID": 42, "fromNode": 100, "text": "privet", "date": "2023-11-14T22:13:20Z", "isIncoming": true, "status": "delivered", "channelIndex": 0},
          {"packetID": 43, "fromNode": 0, "text": "otvet", "date": "2023-11-14T22:14:00Z", "isIncoming": false, "status": "sending", "channelIndex": 0, "replyID": 42}
        ]
      },
      "channels": {
        "0": [
          {"packetID": 44, "fromNode": 300, "text": "kanal", "date": "2023-11-14T22:15:00Z", "isIncoming": true, "status": "delivered", "channelIndex": 0, "latitude": 55.75, "longitude": 37.61, "altitude": 200}
        ]
      },
      "reactions": {
        "node:100": [
          {"emoji": "👍", "fromNode": 200, "packetID": 45, "date": "2023-11-14T22:16:00Z", "status": "delivered"}
        ]
      },
      "unread": {"node:100": 3},
      "nodeFavorites": ["100"],
      "knownNodes": [100, 200, 300],
      "nodeNotes": {"100": "sosed"},
      "manualPosition": {"latitude": 55.7558, "longitude": 37.6173, "altitude": 200},
      "alertsEnabled": false,
      "batteryAlertThreshold": 30
    }
    """
    try json.write(to: fileURL, atomically: true, encoding: .utf8)

    // Первый load() — миграция: JSON → SQLite + переименование в .migrated
    let store = ChatStore(fileURL: fileURL)
    let loaded = store.load()
    check(loaded.direct[100]?.count == 2, "миграция: 2 личных сообщения")
    check(loaded.direct[100]?.first?.text == "privet", "миграция: текст")
    check(loaded.direct[100]?.first?.packetID == 42, "миграция: packetID")
    check(loaded.direct[100]?.first?.date == Date(timeIntervalSince1970: 1_700_000_000),
          "миграция: дата (ISO8601 → Date)")
    check(loaded.direct[100]?.dropFirst().first?.replyID == 42, "миграция: replyID")
    check(loaded.direct[100]?.dropFirst().first?.status == .sending, "миграция: статус")
    check(loaded.channels[0]?.first?.text == "kanal", "миграция: сообщение канала")
    check(loaded.channels[0]?.first?.latitude == 55.75, "миграция: геопозиция широта")
    check(loaded.channels[0]?.first?.altitude == 200, "миграция: геопозиция высота")
    check(loaded.reactions["node:100"]?.count == 1, "миграция: реакция")
    check(loaded.reactions["node:100"]?.first?.emoji == "👍", "миграция: эмодзи реакции")
    check(loaded.unread["node:100"] == 3, "миграция: непрочитанные")
    check(loaded.nodePrefs.favorites == [UInt32(100)], "миграция: избранное")
    check(loaded.knownNodes == [UInt32(100), 200, 300], "миграция: известные ноды")
    check(loaded.nodePrefs.notes[100] == "sosed", "миграция: заметка")
    check(loaded.manualPosition?.latitude == 55.7558, "миграция: ручная позиция")
    check(loaded.alertsEnabled == false, "миграция: настройка алертов")
    check(loaded.batteryAlertThreshold == 30, "миграция: порог батареи")

    // JSON переименован в .migrated (резерв сохранён, не удалён)
    let migrated = dir.appendingPathComponent("chats.json.migrated")
    check(FileManager.default.fileExists(atPath: migrated.path), "миграция: JSON → .migrated")
    check(!FileManager.default.fileExists(atPath: fileURL.path), "миграция: исходный JSON исчез")

    // «Рестарт»: новый ChatStore читает из SQLite (миграция не повторяется)
    let fresh = ChatStore(fileURL: fileURL)
    let reloaded = fresh.load()
    check(reloaded.direct[100]?.count == 2, "миграция: данные живут после рестарта")
    check(reloaded.unread["node:100"] == 3, "миграция: непрочитанные после рестарта")
    check(FileManager.default.fileExists(atPath: migrated.path), "миграция: .migrated-резерв на месте")
}

func testChatStoreMigrationLegacyFormat() throws {
    // Старый формат: плоский [String(nodeNum): [ChatMessage]] → читается как direct
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("chats.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    let json = """
    {"100": [{"packetID": 7, "fromNode": 100, "text": "legacy", "date": "2023-01-01T00:00:00Z", "isIncoming": true, "status": "delivered", "channelIndex": 0}]}
    """
    try json.write(to: fileURL, atomically: true, encoding: .utf8)

    let store = ChatStore(fileURL: fileURL)
    let loaded = store.load()
    check(loaded.direct[100]?.first?.text == "legacy", "миграция legacy: плоский формат → direct")
    check(loaded.direct[100]?.first?.packetID == 7, "миграция legacy: packetID")
}

func testChatStoreSQLiteRoundTrip() throws {
    // Полный round-trip через SQLite (без JSON): сообщения со всеми полями,
    // реакции, несколько чатов — save → load → идентичное состояние
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("chats.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = ChatStore(fileURL: fileURL)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let msgGeo = ChatMessage(packetID: 10, fromNode: 5, text: "📍 точка", date: date,
                             isIncoming: true, status: .failed, channelIndex: 0,
                             replyID: nil, latitude: 55.75, longitude: 37.61, altitude: 120)
    let msgPlain = ChatMessage(packetID: 11, fromNode: 0, text: "quote, \"text\"", date: date,
                               isIncoming: false, status: .sending, channelIndex: 0, replyID: 10)
    store.save(direct: [5: [msgGeo, msgPlain]], channels: [2: [msgPlain]],
               reactions: ["node:5": [Reaction(emoji: "👍", fromNode: 5, packetID: 12,
                                               date: date, status: .delivered)]],
               unread: ["node:5": 2, "chan:2": 1],
               prefs: NodePrefs(favorites: [5], ignored: [7], muted: [9], notes: [5: "нода"]),
               manualPosition: ManualPosition(latitude: 1.5, longitude: 2.5),
               showChannelPositions: true, channelMuted: [2],
               alertsEnabled: false, batteryAlertThreshold: 42, notHeardAlertHours: 12,
               knownNodes: [5, 7, 9])
    store.flushNow()

    let fresh = ChatStore(fileURL: fileURL)
    let l = fresh.load()
    check(l.direct[5]?.count == 2, "sqlite round-trip: 2 личных")
    check(l.direct[5]?.first?.text == "📍 точка", "sqlite round-trip: emoji-текст")
    check(l.direct[5]?.first?.status == .failed, "sqlite round-trip: статус failed")
    check(l.direct[5]?.first?.latitude == 55.75, "sqlite round-trip: lat")
    check(l.direct[5]?.first?.altitude == 120, "sqlite round-trip: alt")
    check(l.direct[5]?.dropFirst().first?.replyID == 10, "sqlite round-trip: replyID")
    check(l.direct[5]?.dropFirst().first?.text == "quote, \"text\"", "sqlite round-trip: кавычки/запятые в тексте")
    check(l.channels[2]?.count == 1, "sqlite round-trip: канал")
    check(l.reactions["node:5"]?.first?.emoji == "👍", "sqlite round-trip: реакция")
    check(l.unread == ["node:5": 2, "chan:2": 1], "sqlite round-trip: непрочитанные")
    check(l.nodePrefs.favorites == [5] && l.nodePrefs.ignored == [7] && l.nodePrefs.muted == [9],
          "sqlite round-trip: наборы нод")
    check(l.nodePrefs.notes[5] == "нода", "sqlite round-trip: заметка")
    check(l.manualPosition == ManualPosition(latitude: 1.5, longitude: 2.5),
          "sqlite round-trip: ручная позиция (без alt)")
    check(l.showChannelPositions, "sqlite round-trip: showChannelPositions")
    check(l.mutedChannels == [2], "sqlite round-trip: заглушённые каналы")
    check(l.alertsEnabled == false && l.batteryAlertThreshold == 42 && l.notHeardAlertHours == 12,
          "sqlite round-trip: настройки алертов")
    check(l.knownNodes == [5, 7, 9], "sqlite round-trip: известные ноды")
}

func testChatStoreNodesPersistence() throws {
    // Таблица nodes: round-trip (имена/позиция/lastHeard + NULL-ы) и
    // «save() без нод таблицу не трогает»
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeshClientTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("chats.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = ChatStore(fileURL: fileURL)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var withGeo = MeshNode(num: 100, longName: "Сосед", shortName: "SOC1",
                           userID: "!00000064", lastHeard: date)
    withGeo.latitude = 55.75
    withGeo.longitude = 37.61
    withGeo.altitude = 200
    var noGeo = MeshNode(num: 200, longName: "", shortName: "",
                         userID: "!000000c8", lastHeard: nil)
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(), nodes: [withGeo, noGeo])
    store.flushNow()

    let loaded = ChatStore(fileURL: fileURL).load()
    check(loaded.nodes.count == 2, "nodes: 2 ноды загружены")
    check(loaded.nodes[100]?.longName == "Сосед", "nodes: long_name")
    check(loaded.nodes[100]?.shortName == "SOC1", "nodes: short_name")
    check(loaded.nodes[100]?.latitude == 55.75 && loaded.nodes[100]?.longitude == 37.61,
          "nodes: координаты")
    check(loaded.nodes[100]?.altitude == 200, "nodes: высота")
    check(loaded.nodes[100]?.lastHeard == date, "nodes: last_heard (ISO8601)")
    check(loaded.nodes[100]?.userID == "!00000064", "nodes: userID восстановлен из номера")
    check(loaded.nodes[200]?.latitude == nil && loaded.nodes[200]?.longitude == nil
          && loaded.nodes[200]?.lastHeard == nil, "nodes: NULL для пустой позиции/lastHeard")

    // save() без nodes — таблицу не трогает
    store.save(direct: [5: []], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs())
    store.flushNow()
    check(ChatStore(fileURL: fileURL).load().nodes.count == 2,
          "nodes: save без нод сохраняет таблицу")
}

func testSessionInitLoadsNodesFromStore() {
    // Холодный старт: session.nodes предзаполняется из БД до подключения рации
    MainActor.assumeIsolated {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshctests-nodes-\(UUID().uuidString)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
        var node = MeshNode(num: 12345, longName: "TestLong", shortName: "TL",
                            userID: "!00003039", lastHeard: nil)
        node.latitude = 55.75
        node.longitude = 37.61
        store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
                   prefs: NodePrefs(), nodes: [node])
        store.flushNow()

        let session = MeshSession(store: store, ble: FakeTransport())
        pumpMain()
        check(session.nodes[12345]?.longName == "TestLong",
              "session init: нода из БД до подключения")
        check(session.nodes[12345]?.latitude == 55.75,
              "session init: позиция из БД")
    }
}

// ---- Экспорт истории чатов (фича «Экспорт истории чатов»: JSON/CSV/HTML) ----

/// Фиксированная дата для детерминированного вывода (2023-11-14T22:13:20Z)
let exportTestDate = Date(timeIntervalSince1970: 1_700_000_000)
/// Номер своей ноды в тестах экспорта
let exportMyNodeNum: UInt32 = 0x12345678
/// Нода-собеседник с известным именем
let exportPeerNum: UInt32 = 0xAABBCCDD
/// Нода без имени в снапшоте: title/fromName — фолбэк !hex
let exportUnknownNum: UInt32 = 0x11223344

func exportMessage(from: UInt32, text: String, status: MessageStatus = .delivered,
                   channelIndex: Int32 = 0, replyID: UInt32? = nil,
                   lat: Double? = nil, lon: Double? = nil, alt: Int32? = nil) -> ChatMessage {
    ChatMessage(packetID: 7, fromNode: from, text: text, date: exportTestDate,
                isIncoming: from != exportMyNodeNum, status: status,
                channelIndex: channelIndex, replyID: replyID,
                latitude: lat, longitude: lon, altitude: alt)
}

/// Снапшот: 2 личных чата (один с именем, один без — фолбэк !hex) и
/// 2 канала (один именованный, один — «Канал 2»); есть геопозиция и ответ
func exportTestSnapshot() -> ChatExport.Snapshot {
    ChatExport.Snapshot(
        direct: [
            exportPeerNum: [
                exportMessage(from: exportPeerNum, text: "Привет, \"mesh\"!"),
                exportMessage(from: exportMyNodeNum, text: "Ответ, с запятой", replyID: 7),
                exportMessage(from: exportPeerNum, text: "📍 55.75234, 37.61567 · 120 м",
                              lat: 55.75234, lon: 37.61567, alt: 120),
            ],
            exportUnknownNum: [exportMessage(from: exportUnknownNum, text: "строка")],
        ],
        channels: [
            0: [exportMessage(from: exportMyNodeNum, text: "канальный текст")],
            2: [exportMessage(from: exportPeerNum, text: "в канал 2", channelIndex: 2)],
        ],
        nodeNames: [exportMyNodeNum: "Я", exportPeerNum: "Алиса"],
        channelNames: [0: "LongFast"],
        myNodeNum: exportMyNodeNum)
}

func testChatExportMakeSnapshot() {
    // Извлечение имён: displayName ноды (фолбэк !hex), пустое имя канала → «Канал N»
    let node = MeshNode(num: 5, longName: "", shortName: "", userID: "", lastHeard: nil)
    let chan = ChannelInfo(index: 3, name: "", uplinkEnabled: false, roleRaw: 2)
    let snap = ChatExport.makeSnapshot(direct: [:], channels: [:],
                                       nodes: [5: node], channelInfos: [3: chan],
                                       myNodeNum: 9)
    expectEqual(snap.nodeNames[5] ?? "", "!00000005", "makeSnapshot: имя ноды — фолбэк !hex")
    expectEqual(snap.channelNames[3] ?? "", "Канал 3", "makeSnapshot: пустое имя канала → «Канал N»")
}

func testChatExportJsonStructure() throws {
    let data = ChatExport.json(snapshot: exportTestSnapshot(), version: "0.10.0",
                               exportedAt: exportTestDate)
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let chats = root["chats"] as? [[String: Any]] else {
        failures.append("JSON-экспорт: не распарсился")
        return
    }
    expectEqual(root["app"] as? String ?? "", "MeshClient", "JSON: app")
    expectEqual(root["version"] as? String ?? "", "0.10.0", "JSON: version")
    expectEqual(root["exportedAt"] as? String ?? "", "2023-11-14T22:13:20Z",
                "JSON: exportedAt — ISO8601")
    // Порядок чатов: личные (по номеру узла) → каналы (по индексу)
    expectEqual(chats.count, 4, "JSON: 4 чата")
    // chats[0] — нода без имени: title/fromName → !hex
    let c0 = chats[0]
    expectEqual(c0["kind"] as? String ?? "", "direct", "JSON: chats[0].kind")
    expectEqual(c0["target"] as? Int ?? -1, Int(exportUnknownNum), "JSON: chats[0].target")
    expectEqual(c0["title"] as? String ?? "", "!11223344", "JSON: chats[0].title — фолбэк !hex")
    let m0 = (c0["messages"] as? [[String: Any]])?.first
    expectEqual(m0?["fromName"] as? String ?? "", "!11223344", "JSON: fromName — фолбэк !hex")
    expectEqual(m0?["own"] as? Bool ?? true, false, "JSON: входящее own=false")
    expectEqual(m0?["status"] as? String ?? "", "delivered", "JSON: status")
    expectEqual(m0?["replyTo"] == nil, true, "JSON: у обычного сообщения нет replyTo")
    // chats[1] — «Алиса»: своё сообщение с ответом + геопозиция
    let c1 = chats[1]
    expectEqual(c1["title"] as? String ?? "", "Алиса", "JSON: chats[1].title")
    let msgs = c1["messages"] as? [[String: Any]] ?? []
    expectEqual(msgs.count, 3, "JSON: 3 сообщения в чате с Алисой")
    expectEqual(msgs[0]["own"] as? Bool ?? true, false, "JSON: сообщение Алисы own=false")
    expectEqual(msgs[1]["own"] as? Bool ?? false, true, "JSON: своё сообщение own=true")
    expectEqual(msgs[1]["fromName"] as? String ?? "", "Я", "JSON: fromName своего сообщения")
    expectEqual(msgs[1]["replyTo"] as? Int ?? -1, 7, "JSON: replyTo")
    // Геопозиция (POSITION_APP): lat/lon/alt присутствуют
    expectEqual(msgs[2]["lat"] as? Double ?? 0, 55.75234, "JSON: геопозиция lat")
    expectEqual(msgs[2]["lon"] as? Double ?? 0, 37.61567, "JSON: геопозиция lon")
    expectEqual(msgs[2]["alt"] as? Int ?? -1, 120, "JSON: геопозиция alt")
    // Каналы: именованный и «Канал N»
    expectEqual(chats[2]["kind"] as? String ?? "", "channel", "JSON: chats[2].kind")
    expectEqual(chats[2]["title"] as? String ?? "", "LongFast", "JSON: имя канала")
    expectEqual(chats[3]["title"] as? String ?? "", "Канал 2", "JSON: канал без имени → «Канал 2»")
}

func testChatExportCsvEscaping() {
    let snap = ChatExport.Snapshot(
        direct: [exportPeerNum: [
            exportMessage(from: exportPeerNum, text: "он сказал \"да\", и\nперенос строки"),
            exportMessage(from: exportMyNodeNum, text: "Простой"),
        ]],
        channels: [:], nodeNames: [exportPeerNum: "Алиса", exportMyNodeNum: "Я"],
        myNodeNum: exportMyNodeNum)
    let text = String(data: ChatExport.csv(snapshot: snap, version: "t",
                                           exportedAt: exportTestDate),
                      encoding: .utf8) ?? ""
    // Заголовок и CRLF (RFC 4180)
    check(text.hasPrefix("chat,kind,target,date,from,from_name,own,text\r\n"),
          "CSV: заголовок + CRLF")
    // Поле с кавычками/запятыми/переводом строки — в кавычках, кавычки удвоены
    check(text.contains("\"он сказал \"\"да\"\", и\nперенос строки\""),
          "CSV: экранирование кавычек/запятых/newline")
    // Обычные поля — без кавычек; own = true/false
    check(text.contains(",Алиса,false,"), "CSV: входящая строка (own=false)")
    check(text.contains(",Я,true,Простой"), "CSV: своя строка (own=true)")
    // Прямая проверка csvEscape
    expectEqual(ChatExport.csvEscape("a,b"), "\"a,b\"", "csvEscape: запятая")
    expectEqual(ChatExport.csvEscape("a\"b"), "\"a\"\"b\"", "csvEscape: кавычка")
    expectEqual(ChatExport.csvEscape("a\nb"), "\"a\nb\"", "csvEscape: перевод строки")
    expectEqual(ChatExport.csvEscape("простой"), "простой", "csvEscape: обычное поле")
}

func testChatExportHtmlEscaping() {
    let snap = ChatExport.Snapshot(
        direct: [exportPeerNum: [
            exportMessage(from: exportPeerNum, text: "<script>alert(\"x\")</script> & 'кавычка'"),
        ]],
        channels: [:], nodeNames: [exportPeerNum: "Алиса"], myNodeNum: exportMyNodeNum)
    let html = String(data: ChatExport.html(snapshot: snap, version: "0.10.0",
                                            exportedAt: exportTestDate),
                      encoding: .utf8) ?? ""
    // HTML-спецсимволы экранированы — сырых <script> в выводе нет
    check(!html.contains("<script>"), "HTML: нет сырого <script>")
    check(html.contains("&lt;script&gt;"), "HTML: < > экранированы")
    check(html.contains("&amp;"), "HTML: & экранирован")
    check(html.contains("&quot;"), "HTML: двойная кавычка экранирована")
    check(html.contains("&#39;"), "HTML: одинарная кавычка экранирована")
    // Заголовок чата и шапка экспорта присутствуют
    check(html.contains("Алиса"), "HTML: заголовок чата")
    check(html.contains("Экспортировано:"), "HTML: шапка экспорта")
    check(html.contains("0.10.0"), "HTML: версия")
}

func testChatExportEmptyHistory() throws {
    let empty = ChatExport.Snapshot()
    // JSON: chats — пустой массив
    let jsonData = ChatExport.json(snapshot: empty, version: "t", exportedAt: exportTestDate)
    guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
          let chats = root["chats"] as? [[String: Any]] else {
        failures.append("JSON (пусто): не распарсился")
        return
    }
    expectEqual(chats.count, 0, "JSON (пусто): chats пуст")
    // CSV: только заголовок
    let csvText = String(data: ChatExport.csv(snapshot: empty, version: "t",
                                              exportedAt: exportTestDate),
                         encoding: .utf8) ?? ""
    expectEqual(csvText, "chat,kind,target,date,from,from_name,own,text\r\n",
                "CSV (пусто): только заголовок")
    // HTML: пометка о пустой истории
    let htmlText = String(data: ChatExport.html(snapshot: empty, version: "t",
                                                exportedAt: exportTestDate),
                          encoding: .utf8) ?? ""
    check(htmlText.contains("История пуста"), "HTML (пусто): пометка о пустой истории")
}

// ---- main ----

print("MeshCTests: прогон C-ядра протокола")
runTest("varint golden vectors (asm)") { try testVarintGoldenVectors() }
runTest("varint fuzz asm vs C-ref (200k)") { try testVarintAsmMatchesReference() }
runTest("varint decode errors") { try testVarintDecodeErrors() }
runTest("encode: want_config_id → SwiftProtobuf") { try testWantConfigIdCrossValidation() }
runTest("encode/decode: text message ↔ SwiftProtobuf") { try testTextMessageCrossValidation() }
runTest("encode: broadcast text") { try testBroadcastTextMessageCrossValidation() }
runTest("encode: admin set_channel → SwiftProtobuf") { try testAdminSetChannelCrossValidation() }
runTest("encode/decode: reply_id ↔ SwiftProtobuf") { try testReplyIdCrossValidation() }
runTest("decode: my_info/node_info/channel/config/metadata") { try testDecodeMyInfoNodeInfoChannelConfig() }
runTest("decode: routing error") { try testDecodeRoutingError() }
runTest("decode: unknown fields skipped") { try testDecodeUnknownFieldsAreSkipped() }
runTest("decode: extended node_info (pos/metrics/hops/role/hw)") { try testDecodeExtendedNodeInfo() }
runTest("decode: extended my_info (device_id/edition)") { try testDecodeMyInfoExtended() }
runTest("decode: config sections (lora/position/bluetooth)") { try testDecodeConfigSections() }
runTest("decode: LoRa ignore_incoming PACKED ↔ SwiftProtobuf (P-S2)") { try testDecodeLoRaIgnoreIncomingPacked() }
runTest("decode: POSITION_APP payload") { try testDecodePositionApp() }
runTest("decode: NODEINFO_APP mesh-пакет ↔ SwiftProtobuf (S3)") { try testDecodeNodeInfoPacketCrossValidation() }
runTest("SendRateGate: учёт rate-limit прошивки (S9)") { testSendRateGate() }
runTest("routingErrorText: паритет с Routing.Error + код 38 (S9)") { testRoutingErrorText() }
runTest("decode: TELEMETRY_APP ↔ SwiftProtobuf (device/env/power)") { try testTelemetryCrossValidation() }
runTest("decode: TRACEROUTE_APP ↔ SwiftProtobuf (запрос/маршрут)") { try testTracerouteCrossValidation() }
runTest("encode/decode: POSITION_APP геопозиция ↔ SwiftProtobuf") { try testPositionMessageCrossValidation() }
runTest("encode: уровень приёма (POSITION_APP + want_response) ↔ SwiftProtobuf") { try testRxLevelRequestCrossValidation() }
runTest("decode: Data.want_response (ping-запрос vs позиция) ↔ SwiftProtobuf") { try testWantResponseDecoding() }
runTest("decode: метрики приёма пакета (rx_snr/rx_rssi) ↔ SwiftProtobuf") { try testPacketRxMetricsDecoding() }
runTest("decode: reply_id Swift→MeshC") { try testDecodeReplyId() }
runTest("codec: tapback reaction round-trip") { try testReactionCodecRoundTrip() }
runTest("codec: admin encoders ↔ SwiftProtobuf (этап 2)") { try testAdminEncodersCrossValidation() }
runTest("encode/decode: canned messages ↔ SwiftProtobuf") { try testCannedMessagesCrossValidation() }
runTest("encode/decode: module config (ModuleConfig/PositionConfig) ↔ SwiftProtobuf") { try testModuleConfigCrossValidation() }
runTest("decode: captured failing packets (regression)") { try testDecodeCapturedFailingPackets() }
runTest("decode: unknown LEN fields (pio_env, public_key)") { try testDecodeUnknownLenFields() }
runTest("GeoMath: расстояния/пеленги/роза ветров") { testGeoMath() }
runTest("GeoMath: оценка дальности по RSSI (уровень приёма)") { testRxLevelDistanceEstimate() }
runTest("MeshNode.hasValidPosition: (0,0)/nil/реальные координаты") { testNodeHasValidPosition() }
runTest("TraceRoutePath: геометрия маршрута трассировки (цепочка/пропуски/легенда)") { testTraceRoutePath() }
runTest("ManualPosition: Codable round-trip") { try testManualPositionCodableRoundTrip() }
runTest("ChatStore: персист ручной позиции (рестартоустойчивость)") { try testChatStoreManualPositionPersistence() }
runTest("ChatStore: персист настройки показа позиционных рассылок каналов") { try testChatStoreShowChannelPositionsPersistence() }
runTest("ChatStore: персист заглушённых каналов") { try testChatStoreChannelMutedPersistence() }
runTest("ChatStore: персист настроек алертов нод") { try testChatStoreAlertSettingsPersistence() }
runTest("ChatStore: персист известных нод (алерт «появилась»)") { try testChatStoreKnownNodesPersistence() }
runTest("ChatStore: debounce save + flushNow") { try testChatStoreDebouncedSave() }
runTest("ChatStore: миграция chats.json → SQLite (полный формат)") { try testChatStoreMigrationFromJSON() }
runTest("ChatStore: миграция legacy-формата (плоский → direct)") { try testChatStoreMigrationLegacyFormat() }
runTest("ChatStore: SQLite round-trip (сообщения/реакции/настройки)") { try testChatStoreSQLiteRoundTrip() }
runTest("ChatStore: таблица nodes (round-trip + save без нод)") { try testChatStoreNodesPersistence() }
runTest("Session init: предзаполнение нод из БД до подключения") { testSessionInitLoadsNodesFromStore() }
runTest("Экспорт истории: makeSnapshot (имена нод/каналов, фолбэки)") { testChatExportMakeSnapshot() }
runTest("Экспорт истории: JSON — структура, own/reply/геопозиция, порядок чатов") { try testChatExportJsonStructure() }
runTest("Экспорт истории: CSV — заголовок, RFC 4180-экранирование") { testChatExportCsvEscaping() }
runTest("Экспорт истории: HTML — экранирование спецсимволов") { testChatExportHtmlEscaping() }
runTest("Экспорт истории: пустая история (все форматы)") { try testChatExportEmptyHistory() }

// ---- B2: пайплайн сессии через FakeTransport (байты → C-ядро → сессия) ----
// Логика macOS-сессии ранее проверялась только C-кодеком (кросс-валидация
// выше); Android-пайплайн образцово покрыт. FakeTransport гоняет тот же
// пайплайн без живого радио: байты → meshc_dec_from_radio → события
// сессии → состояние. ChatStore изолирован (временный файл — реальный
// chats.json не затрагивается).

/// Тестовый транспорт: пишет исходящие и синхронно дёргает колбэки сессии.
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

/// Прокручивает run loop главного актора, чтобы Task { @MainActor } внутри
/// колбэков сессии были обработаны (харнесс синхронный).
func pumpMain(_ seconds: Double = 0.05) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

func testSessionPipelineFakeTransport() {
    // Харнесс синхронный; тест запускается из top-level кода main.swift
    // (@MainActor) — assumeIsolated привязывает тело к главному актору
    // (MeshSession @MainActor). RunLoop-прокачка внутри обрабатывает
    // Task { @MainActor } колбэков сессии.
    MainActor.assumeIsolated {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshctests-session-\(UUID().uuidString)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        // Изолированный стор: тест не трогает реальный chats.json
        let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
        let ble = FakeTransport()
        let session = MeshSession(store: store, ble: ble)
        pumpMain()

        // 1. Подключение: сессия запрашивает конфигурацию (want_config через
        //    транспорт — handleConnectionChanged(true) → requestConfig)
        ble.emitConnection(true)
        pumpMain()
        check(!ble.sent.isEmpty, "session pipeline: подключение → want_config отправлен")

        // 2. my_info → myNodeNum (FromRadio{my_info}, перехваченные pio_env-байты)
        let myInfo = Data([0x1a, 0x15, 0x08, 0x84, 0xbf, 0xa5, 0xdd, 0x0b,
                           0x40, 0x0c, 0x58, 0xf8, 0xeb, 0x01, 0x6a, 0x05,
                           0x74, 0x62, 0x65, 0x61, 0x6d, 0x78, 0x6e])
        ble.emitFromRadio(myInfo)
        pumpMain()
        expectEqual(session.myNodeNum, UInt32(3148439428),
                    "session pipeline: my_info → myNodeNum")

        // 3. node_info-дамп → нода в базе (FromRadio{node_info: NodeInfo{num=12345,
        //    user{long_name="TestLong"}}}) — путь базы нод при подключении
        let nodeInfo = Data([0x22, 0x0f,
                             0x08, 0xb9, 0x60,                       // num=12345 (field 1)
                             0x12, 0x0a,                             // user (field 2, LEN 10)
                             0x12, 0x08, 0x54, 0x65, 0x73, 0x74,     // long_name="TestLong"
                             0x4c, 0x6f, 0x6e, 0x67])
        ble.emitFromRadio(nodeInfo)
        pumpMain()
        check(session.nodes[12345] != nil,
              "session pipeline: node_info → нода в базе")

        // 4. config_complete → configReady (FromRadio{7: 987654})
        let configComplete = Data([0x38, 0x86, 0xa4, 0x3c])
        ble.emitFromRadio(configComplete)
        pumpMain()
        check(session.configReady,
              "session pipeline: config_complete → configReady")
    }
}

runTest("Пайплайн сессии (B2): FakeTransport — подключение/my_info/node_info/config_complete") {
    testSessionPipelineFakeTransport()
}

// ---- B8: таймауты сессии через ManualScheduler (паритет с Android) ----
// Таймауты ранее не тестировались ни на одной платформе (Task-based
// таймеры — ручно не фаерить). Шов SessionScheduler (B8) + ManualScheduler
// с watermark-фаером: таймауты get_canned/get_module_config, ACK-таймаут
// (S6), отмена по обрыву.

/// Ручной планировщик (паритет с Android ManualScheduler): задачи не
/// фаерятся автоматически; fireNewerThan(mark) фаерит задачи,
/// запланированные не раньше watermark.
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

    /// Водяной знак запланированных задач
    func mark() -> Int { nextIndex }

    func schedule(after seconds: TimeInterval,
                  _ block: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let item = Item(index: nextIndex, block: block)
        nextIndex += 1
        pending.append(item)
        return { [weak self] in
            item.cancelled = true
            self?.pending.removeAll { $0 === item }
        }
    }

    /// Фаерит незаcancelled-задачи, запланированные не раньше watermark
    /// (в порядке планов); перепланированные внутри фаера задачи ждут
    /// следующего вызова.
    @MainActor func fireNewerThan(_ markIndex: Int) {
        let toRun = pending.filter { !$0.cancelled && $0.index >= markIndex }
        pending.removeAll { item in toRun.contains { $0 === item } }
        for item in toRun {
            item.block()
        }
    }
}

/// Фикстура тестов таймаутов: изолированный стор + FakeTransport +
/// ManualScheduler + сессия в подключённом состоянии с my_info (гейты
/// refreshCannedMessages/refreshModuleConfig: state == .connected &&
/// myNodeNum != 0).
private struct TimeoutFixture {
    let session: MeshSession
    let ble: FakeTransport
    let sched: ManualScheduler
}

@MainActor private func makeTimeoutFixture() -> TimeoutFixture {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-timeout-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
    let ble = FakeTransport()
    let sched = ManualScheduler()
    let session = MeshSession(store: store, ble: ble, scheduler: sched)
    ble.emitState(.connected)
    pumpMain()
    // my_info → myNodeNum (перехваченные pio_env-байты; гейт refresh-методов)
    let myInfo = Data([0x1a, 0x15, 0x08, 0x84, 0xbf, 0xa5, 0xdd, 0x0b,
                       0x40, 0x0c, 0x58, 0xf8, 0xeb, 0x01, 0x6a, 0x05,
                       0x74, 0x62, 0x65, 0x61, 0x6d, 0x78, 0x6e])
    ble.emitFromRadio(myInfo)
    pumpMain()
    return TimeoutFixture(session: session, ble: ble, sched: sched)
}

/// B8-1: таймаут get_canned (10 с) — «рация не ответила», busy снят;
/// запоздалый ответ после таймаута — список всё равно обновляется.
func testCannedGetTimeoutManualScheduler() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        // Watermark ДО действия: фаерим задачи, запланированные позже
        // (таймаут get_canned — новее watermark; mark после действия
        // включил бы саму задачу в «старые» и она не фаерилась бы)
        let mark = fx.sched.mark()
        fx.session.refreshCannedMessages()
        pumpMain()
        check(fx.session.cannedMessagesBusy, "canned timeout: busy после get_canned")

        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(!fx.session.cannedMessagesBusy, "canned timeout: busy снят по таймауту")
        check(fx.session.statusText.contains("рация не ответила"),
              "canned timeout: статус «рация не ответила»")

        // Запоздалый ответ после таймаута — данные валидны, список
        // обновляется (комментарий applyCannedMessagesResponse).
        // FromRadio{packet{from=0 (гейт источника), decoded{ADMIN_APP:
        // AdminMessage{11: "A|B"}}, id=0}}
        let cannedResp = Data([0x12, 0x15,
                               0x0D, 0x00, 0x00, 0x00, 0x00,           // from=0 (fixed32)
                               0x22, 0x09,                             // decoded (LEN 9)
                               0x08, 0x06,                             // Data.portnum=6 ADMIN_APP
                               0x12, 0x05,                             // Data.payload (LEN 5)
                               0x5A, 0x03, 0x41, 0x7C, 0x42,           // AdminMessage{11: "A|B"}
                               0x35, 0x00, 0x00, 0x00, 0x00])          // id=0
        fx.ble.emitFromRadio(cannedResp)
        pumpMain()
        check(fx.session.cannedMessages == ["A", "B"],
              "canned timeout: запоздалый ответ после таймаута — список обновлён")
    }
}
runTest("B8: таймаут get_canned (ManualScheduler) — «рация не ответила» + запоздалый ответ") {
    testCannedGetTimeoutManualScheduler()
}

/// B8-2: таймаут get_module_config (10 с) — «рация не ответила», busy снят.
func testModuleGetTimeoutManualScheduler() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()   // watermark до действия (см. B8-1)
        fx.session.refreshModuleConfig(.neighborInfo)
        pumpMain()
        check(fx.session.moduleConfigBusy, "module timeout: busy после get_module_config")

        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(!fx.session.moduleConfigBusy, "module timeout: busy снят по таймауту")
        check(fx.session.statusText.contains("рация не ответила"),
              "module timeout: статус «рация не ответила»")
    }
}
runTest("B8: таймаут get_module_config (ManualScheduler) — «рация не ответила»") {
    testModuleGetTimeoutManualScheduler()
}

/// B8-4: таймаут ACK/NAK set_canned (10 с, P3-хвост ревью 06): busy не
/// виснет при потере ACK — статус «нет подтверждения сохранения» (рация
/// могла применить set); после таймаута новые операции возможны.
func testCannedSetTimeoutManualScheduler() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()   // watermark до действия (см. B8-1)
        fx.session.setCannedMessages(["X"])
        pumpMain()
        check(fx.session.cannedMessagesBusy, "canned set timeout: busy после set_canned")

        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(!fx.session.cannedMessagesBusy, "canned set timeout: busy снят по таймауту")
        check(fx.session.statusText.contains("нет подтверждения сохранения"),
              "canned set timeout: статус «нет подтверждения сохранения»")

        // busy снят — новый get проходит гейт (не завис)
        fx.session.refreshCannedMessages()
        pumpMain()
        check(fx.session.cannedMessagesBusy, "canned set timeout: новый get после таймаута")
    }
}
runTest("B8: таймаут ACK set_canned (ManualScheduler) — busy не завис") {
    testCannedSetTimeoutManualScheduler()
}

/// B8-5: таймаут ACK/NAK set_module_config (10 с, P3-хвост ревью 06):
/// busy не виснет при потере ACK. Кэш телеметрии — golden-ответ
/// AdminMessage{8: ModuleConfig{6: TelemetryConfig{1: 3600, 2: 7200, 3: true}}}
/// (те же байты, что в C-тестах декода).
func testModuleSetTimeoutManualScheduler() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mcResp = Data([
            0x12, 0x1C,
            0x0D, 0x00, 0x00, 0x00, 0x00,           // from=0 (гейт источника P1.3)
            0x22, 0x10,                             // decoded (LEN 16)
            0x08, 0x06,                             // Data.portnum=6 ADMIN_APP
            0x12, 0x0C,                             // Data.payload (LEN 12)
            0x42, 0x0A,                             // AdminMessage{8: ModuleConfig} (LEN 10)
            0x32, 0x08,                             // ModuleConfig{6: TelemetryConfig} (LEN 8)
            0x08, 0x90, 0x1C,                       // device_update_interval=3600
            0x10, 0xA0, 0x38,                       // environment_update_interval=7200
            0x18, 0x01,                             // environment_measurement_enabled=true
            0x35, 0x00, 0x00, 0x00, 0x00,           // id=0
        ])
        fx.ble.emitFromRadio(mcResp)
        pumpMain()
        check(fx.session.telemetryConfig != nil, "module set timeout: кэш телеметрии загружен")

        let mark = fx.sched.mark()
        fx.session.setTelemetryConfig(fx.session.telemetryConfig!)
        pumpMain()
        check(fx.session.moduleConfigBusy, "module set timeout: busy после set_module_config")

        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(!fx.session.moduleConfigBusy, "module set timeout: busy снят по таймауту")
        check(fx.session.statusText.contains("нет подтверждения сохранения"),
              "module set timeout: статус «нет подтверждения сохранения»")
    }
}
runTest("B8: таймаут ACK set_module_config (ManualScheduler) — busy не завис") {
    testModuleSetTimeoutManualScheduler()
}

/// B8-3: ACK-таймаут (60 с, долг S6 — паритет с Android ManualScheduler-
/// тестом): сообщение «⏳» → failed «нет подтверждения доставки»;
/// самоочистка ссылки — повторный фаер no-op.
func testAckTimeoutManualScheduler() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()   // watermark до действия (см. B8-1)
        fx.session.sendText(to: 12345, text: "hi")
        pumpMain()
        check(fx.session.conversations[12345]?.last?.status == .sending,
              "ack timeout: «sending» до таймаута")

        fx.sched.fireNewerThan(mark)   // фаерим 60-секундный ACK-таймаут
        pumpMain()
        check(fx.session.conversations[12345]?.last?.status == .failed,
              "ack timeout: 60 с без ACK → failed (нет подтверждения)")

        // Самоочистка: тело сняло ссылку — повторный фаер no-op
        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(fx.session.conversations[12345]?.last?.status == .failed,
              "ack timeout: самоочистка — повторный фаер no-op")
    }
}
runTest("B8: ACK-таймаут (ManualScheduler) — 60 с → failed «нет подтверждения» (S6)") {
    testAckTimeoutManualScheduler()
}

/// B8-4: обрыв соединения отменяет ACK-таймаут (failPendingOnDisconnect):
/// сообщение failed «соединение разорвано до ACK», фаер таймаута — no-op.
func testDisconnectCancelsAckTimeout() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()   // watermark до действия (см. B8-1)
        fx.session.sendText(to: 12345, text: "hi")
        pumpMain()
        check(fx.session.conversations[12345]?.last?.status == .sending,
              "ack disconnect: «sending» до обрыва")

        fx.ble.emitConnection(false)   // обрыв → failPendingOnDisconnect
        pumpMain()
        check(fx.session.conversations[12345]?.last?.status == .failed,
              "ack disconnect: обрыв → failed (разорвано до ACK)")

        // ACK-таймаут отменён — фаер no-op (статус не меняется)
        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(fx.session.conversations[12345]?.last?.status == .failed,
              "ack disconnect: отменённый таймаут — статус не изменился")
    }
}
runTest("B8: отмена ACK-таймаута при обрыве (failPendingOnDisconnect)") {
    testDisconnectCancelsAckTimeout()
}

/// 0.15.0 (follow-up S6 из 0.10.1 п.1.7): таймаут ACK для реакций — личная
/// реакция не висит «⏳» навсегда: нет ACK/NAK за 60 с → failed «нет
/// подтверждения доставки». Паритет с Android ManualScheduler-тестом.
func testReactionAckTimeoutManualScheduler() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()   // watermark до действия (см. B8-1)
        fx.session.sendReaction(toNode: 12345, emoji: "👍", targetPacketID: 999)
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .sending, "reaction timeout: «sending» до таймаута")

        fx.sched.fireNewerThan(mark)   // фаерим 60-секундный таймаут реакции
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .failed, "reaction timeout: 60 с без ACK → failed")

        // Самоочистка: повторный фаер no-op (запись реестра снята)
        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .failed, "reaction timeout: самоочистка — повторный фаер no-op")
    }
}
runTest("0.15.0: таймаут ACK реакции (ManualScheduler) — 60 с → failed (S6 follow-up)") {
    testReactionAckTimeoutManualScheduler()
}

/// 0.15.0: ACK гасит таймаут реакции — статус delivered, фаер таймаута
/// no-op. packet_id реакции сессия назначает случайно — берём его из
/// закодированного ToRadio (декод SwiftProtobuf, как testReplyCodecRoundTrip).
func testReactionAckCancelsTimeout() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()
        fx.session.sendReaction(toNode: 12345, emoji: "👍", targetPacketID: 999)
        pumpMain()
        guard let sent = fx.ble.sent.last,
              let toRadio = try? ToRadio(serializedBytes: [UInt8](sent)),
              case let .some(.packet(pkt))? = toRadio.payloadVariant else {
            failures.append("reaction ACK: не декодировался отправленный ToRadio")
            return
        }
        // Routing ACK (пустой Routing — без error reason), request_id = packet_id реакции
        do {
            var data = DataMessage()
            data.portnum = .routingApp
            data.requestID = pkt.id
            data.payload = try Routing().serializedData()
            var ackPkt = MeshPacket()
            ackPkt.id = UInt32.random(in: 1...UInt32.max)
            ackPkt.from = 12345
            ackPkt.to = fx.session.myNodeNum
            ackPkt.decoded = data
            var fr = FromRadio()
            fr.payloadVariant = .packet(ackPkt)
            fx.ble.emitFromRadio(try fr.serializedData())
        } catch {
            failures.append("reaction ACK: не закодировался ACK: \(error)")
            return
        }
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .delivered, "reaction ACK: ACK пришёл → delivered")

        // Таймаут отменён — фаер no-op (статус не меняется)
        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .delivered, "reaction ACK: отменённый таймаут — no-op")
    }
}
runTest("0.15.0: ACK реакции гасит таймаут (delivered, без failed)") {
    testReactionAckCancelsTimeout()
}

/// 0.15.0: обрыв соединения гасит таймаут реакции через общий реестр
/// (failPendingOnDisconnect отменяет весь ackTimeoutTasks): реакция failed
/// «разорвано до ACK», фаер таймаута — no-op.
func testDisconnectCancelsReactionTimeout() {
    MainActor.assumeIsolated {
        let fx = makeTimeoutFixture()
        let mark = fx.sched.mark()
        fx.session.sendReaction(toNode: 12345, emoji: "👍", targetPacketID: 999)
        pumpMain()
        fx.ble.emitConnection(false)   // обрыв → failPendingOnDisconnect
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .failed, "reaction disconnect: обрыв → failed")
        // Таймаут отменён — фаер no-op (статус не меняется)
        fx.sched.fireNewerThan(mark)
        pumpMain()
        check(fx.session.reactionChips(convKey: "node:12345", targetPacketID: 999)
            .first?.myStatus == .failed, "reaction disconnect: отменённый таймаут — no-op")
    }
}
runTest("0.15.0: обрыв гасит таймаут реакции (failPendingOnDisconnect)") {
    testDisconnectCancelsReactionTimeout()
}

/// 0.15.0 §3: персист офлайн-очереди (схема v6) — round-trip
/// addOfflineSend → load (новый экземпляр на том же файле) →
/// removeOfflineSends. BLOB (закодированный ToRadio) — побайтовый round-trip.
func testChatStoreOfflineSendsPersistence() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-offline-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let fileURL = tmpDir.appendingPathComponent("chats.json")
    let store = ChatStore(fileURL: fileURL)
    let rec1 = ChatStore.OfflineSendRecord(
        packetID: 111, convKind: "node", convID: 12345, needsAck: true,
        portnum: 1, data: Data([0x0a, 0x05, 0x08, 0x01, 0x10, 0x02]),
        queueNote: "заметка 1", ts: 1000)
    let rec2 = ChatStore.OfflineSendRecord(
        packetID: 222, convKind: "chan", convID: 2, needsAck: false,
        portnum: 1, data: Data([0x0a, 0x03, 0x08, 0x02]),
        queueNote: "заметка 2", ts: 1001)
    store.addOfflineSend(rec1)
    store.addOfflineSend(rec2)
    // Новый экземпляр на том же файле — «рестарт приложения»
    let loaded = ChatStore(fileURL: fileURL).load()
    check(loaded.offlineSends.count == 2, "offline persist: 2 записи после рестарта")
    check(loaded.offlineSends[0].packetID == 111, "offline persist: порядок вставки")
    check(loaded.offlineSends[0].convKind == "node", "offline persist: conv_kind node")
    check(loaded.offlineSends[0].convID == 12345, "offline persist: conv_id")
    check(loaded.offlineSends[0].needsAck == true, "offline persist: needs_ack")
    check(loaded.offlineSends[0].data == rec1.data, "offline persist: BLOB round-trip")
    check(loaded.offlineSends[0].queueNote == "заметка 1", "offline persist: queue_note")
    check(loaded.offlineSends[1].convKind == "chan", "offline persist: conv_kind chan")
    // Удаление сброшенных записей (flushOfflineQueue)
    ChatStore(fileURL: fileURL).removeOfflineSends([111])
    let after = ChatStore(fileURL: fileURL).load()
    check(after.offlineSends.count == 1 && after.offlineSends[0].packetID == 222,
          "offline persist: removeOfflineSends — остаток")
}
runTest("0.15.0 §3: персист офлайн-очереди — round-trip + remove (schema v6)") {
    try testChatStoreOfflineSendsPersistence()
}

/// 0.15.0 §3: восстановление офлайн-очереди при init сессии — вторая сессия
/// с тем же стором видит очередь («sending» + ненулевой offlineQueueCount);
/// при подключении flush обычным путём (пакет в транспорт, запись персиста
/// удалена, pendingAcks + ACK-таймаут на личные).
func testOfflineQueueRestoredAfterRestart() {
    MainActor.assumeIsolated {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshctests-offline-session-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let fileURL = tmpDir.appendingPathComponent("chats.json")
        // Сессия 1: офлайн — sendText встаёт в очередь (персистится сразу)
        let store1 = ChatStore(fileURL: fileURL)
        let ble1 = FakeTransport()
        let session1 = MeshSession(store: store1, ble: ble1)
        session1.sendText(to: 12345, text: "офлайн сообщение")
        pumpMain()
        check(session1.offlineQueueCount == 1, "offline restore: очередь 1 в офлайне")
        check(session1.conversations[12345]?.last?.status == .sending,
              "offline restore: статус sending в архиве")
        let queuedPacketID = session1.conversations[12345]?.last?.packetID ?? 0
        store1.flushNow()   // архив (debounce) — в БД до «рестарта»
        check(store1.load().offlineSends.count == 1, "offline restore: запись персистится")
        // «Рестарт»: сессия 2 на том же сторе
        let store2 = ChatStore(fileURL: fileURL)
        let ble2 = FakeTransport()
        let session2 = MeshSession(store: store2, ble: ble2)
        pumpMain()
        check(session2.offlineQueueCount == 1, "offline restore: очередь восстановлена при init")
        check(session2.conversations[12345]?.last?.status == .sending,
              "offline restore: сообщение восстановлено из архива")
        // Подключение — flush: want_config + пакет очереди в транспорт
        ble2.emitConnection(true)
        pumpMain()
        check(ble2.sent.count == 2, "offline restore: flush при подключении — пакет отправлен")
        check(session2.offlineQueueCount == 0, "offline restore: очередь пуста после flush")
        check(store2.load().offlineSends.isEmpty, "offline restore: запись персиста удалена")
        // Закодированный пакет — то же сообщение (адрес/portnum/packet_id)
        guard ble2.sent.count == 2,
              let toRadio = try? ToRadio(serializedBytes: [UInt8](ble2.sent[1])),
              case let .some(.packet(pkt))? = toRadio.payloadVariant else {
            failures.append("offline restore: flush-пакет не декодировался")
            return
        }
        check(pkt.to == 12345, "offline restore: flush — адрес верный")
        check(pkt.decoded.portnum == .textMessageApp, "offline restore: flush — TEXT portnum")
        check(pkt.id == queuedPacketID, "offline restore: flush — packet_id очереди")
    }
}
runTest("0.15.0 §3: очередь восстановлена после рестарта + flush при подключении") {
    testOfflineQueueRestoredAfterRestart()
}

/// 0.15.0 §2: NodeActivity — векторы паритета почасовых корзин и
/// плюрализации (Android NodeActivityTest.kt, 1:1).
func testNodeActivityParityVectors() {
    let now: Int64 = 1_700_000_000
    func ev(_ ts: Int64) -> ChatStore.HeardEvent {
        ChatStore.HeardEvent(nodeNum: 7, tsSec: ts, rssi: nil, snr: nil)
    }
    // Пусто — 24 нуля
    check(NodeActivity.hourlyBuckets(events: [], now: now) == [Int](repeating: 0, count: 24),
          "node activity: пусто — 24 нуля")
    // Внутри окна: текущий час / 5 ч назад / граница окна (включительно)
    let buckets = NodeActivity.hourlyBuckets(events: [
        ev(now - 3600), ev(now - 3600), ev(now - 5 * 3600), ev(now - 86400),
    ], now: now)
    check(buckets.count == 24, "node activity: 24 корзины")
    check(buckets[23] == 2, "node activity: текущий час — 2")
    check(buckets[19] == 1, "node activity: 5 ч назад — корзина 19")
    check(buckets[0] == 1, "node activity: граница окна (включительно) — корзина 0")
    check(buckets.reduce(0, +) == 4, "node activity: сумма внутри окна")
    // Старше окна — не считается
    let old = NodeActivity.hourlyBuckets(events: [ev(now - 86400 - 1)], now: now)
    check(old.reduce(0, +) == 0, "node activity: старше окна — не считается")
    // Параметр hours
    let two = NodeActivity.hourlyBuckets(events: [ev(now - 3600), ev(now - 7200), ev(now - 7201)],
                                         now: now, hours: 2)
    check(two == [1, 1], "node activity: hours=2 — корзины")
    // Плюрализация (1 событие / 2 события / 5 событий; 11-14 — событий)
    check(NodeActivity.eventsPlural(0) == "событий", "plural: 0 событий")
    check(NodeActivity.eventsPlural(1) == "событие", "plural: 1 событие")
    check(NodeActivity.eventsPlural(2) == "события", "plural: 2 события")
    check(NodeActivity.eventsPlural(5) == "событий", "plural: 5 событий")
    check(NodeActivity.eventsPlural(11) == "событий", "plural: 11 событий")
    check(NodeActivity.eventsPlural(12) == "событий", "plural: 12 событий")
    check(NodeActivity.eventsPlural(21) == "событие", "plural: 21 событие")
    check(NodeActivity.eventsPlural(22) == "события", "plural: 22 события")
    check(NodeActivity.eventsPlural(25) == "событий", "plural: 25 событий")
    check(NodeActivity.eventsPlural(100) == "событий", "plural: 100 событий")
    check(NodeActivity.eventsPlural(101) == "событие", "plural: 101 событие")
    check(NodeActivity.eventsPlural(111) == "событий", "plural: 111 событий")
    // 112 = сто двенадцать СОБЫТИЙ (правило 11-14 смотрит на две последние
    // цифры: 12 — teen → genitive plural); 122 = сто двадцать два события
    check(NodeActivity.eventsPlural(112) == "событий", "plural: 112 событий (teen)")
    check(NodeActivity.eventsPlural(122) == "события", "plural: 122 события")
}
runTest("0.15.0 §2: NodeActivity — почасовые корзины + плюрализация (векторы паритета)") {
    testNodeActivityParityVectors()
}

/// 0.15.0 §4: TelemetryTrends — векторы паритета серий и форматирования
/// (Android TelemetryTrendsTest.kt, 1:1).
func testTelemetryTrendsParityVectors() {
    func s(_ ts: UInt32, battery: UInt32? = nil, voltage: Double? = nil,
           temperature: Double? = nil) -> ChatStore.TelemetrySample {
        var sample = ChatStore.TelemetrySample(nodeNum: 7, ts: ts, kind: 1)
        sample.battery = battery
        sample.voltage = voltage
        sample.temperature = temperature
        return sample
    }
    // Пусто — пустые серии (секция скрывается)
    let empty = TelemetryTrends.series(samples: [])
    check(empty.battery.isEmpty && empty.voltage.isEmpty && empty.temperature.isEmpty,
          "trends: пусто — пустые серии")
    // Вход свежие-первыми → серии старая→новая; поля без данных пропущены;
    // спец-значения батареи (101 = USB, 1001 = неизвестно) исключены —
    // только реальные проценты 0...100 (граница 100 включительно)
    let series = TelemetryTrends.series(samples: [
        s(500, battery: 101),
        s(400, battery: 100),
        s(300, battery: 80, temperature: 21.0),
        s(200, battery: 85, voltage: 4.1),
        s(100, voltage: 4.2, temperature: 20.5),
        s(50, battery: 1001),
    ])
    check(series.battery.map { $0.ts } == [200, 300, 400], "trends: батарея — сортировка по ts")
    check(series.battery.map { $0.value } == [85.0, 80.0, 100.0], "trends: батарея — значения")
    check(series.battery.count == 3, "trends: батарея — спец-значения 101/1001 исключены")
    check(series.voltage.map { $0.ts } == [100, 200], "trends: напряжение — ts")
    check(series.temperature.map { $0.value } == [20.5, 21.0], "trends: температура — значения")
    // Форматирование (паритет строк на обеих платформах)
    check(TelemetryTrends.formatBattery(87.0) == "87%", "trends fmt: батарея")
    check(TelemetryTrends.formatVoltage(4.05) == "4.05 V", "trends fmt: напряжение")
    check(TelemetryTrends.formatTemperature(23.46) == "23.5 °C", "trends fmt: температура")
}
runTest("0.15.0 §4: TelemetryTrends — серии + форматирование (векторы паритета)") {
    testTelemetryTrendsParityVectors()
}

// ---- 0.13.0 §1: PSK-аудит — векторы паритета с Android PskAuditTest ----
func testPskAudit() {
    func vector(_ psk: Data, _ expected: PskAudit, _ expectWarning: Bool, _ what: String) {
        expectEqual(PskAudit.audit(psk), expected, "psk audit: \(what)")
        let w = PskAudit.warning(psk)
        if expectWarning { check(w != nil, "psk audit: \(what) — предупреждение есть") }
        else { check(w == nil, "psk audit: \(what) — предупреждения нет") }
    }
    vector(Data(), .none, true, "пустой — без шифрования")
    vector(Data([0x01]), .defaultKey, true, "0x01 — дефолтный публичный")
    vector(Data([0x02]), .weak, true, "0x02 — слабый (1 байт)")
    vector(Data([0x00, 0x00]), .weak, true, "нули — слабый")
    vector(Data([0x01, 0x02]), .ok, false, "свой 2 байта — ok")
    vector(Data(repeating: 0x01, count: 16), .ok, false, "16×0x01 — свой")
    vector(Data(repeating: 0x00, count: 32), .weak, true, "32 нуля — слабый")
    vector(Data([0x01, 0x00]), .ok, false, "0x01+0x00 — свой")

    // Тексты предупреждений — паритет побайтово с Android PskAuditTest
    check(PskAudit.warning(Data()) ==
              "Канал без шифрования — любой в сети прочтёт трафик. Задайте PSK.",
          "psk audit: текст none")
    check(PskAudit.warning(Data([0x01])) ==
              "Публичный дефолтный ключ (AQ==) — любой может читать и писать в канал. Задайте свой PSK (16 или 32 байта).",
          "psk audit: текст default")
    check(PskAudit.warning(Data([0x02])) ==
              "Слабый ключ (1 байт или нули) — задайте случайный PSK 16 или 32 байта.",
          "psk audit: текст weak")
}
runTest("PSK-аудит (0.13.0 §1): классификация и тексты — векторы паритета с Android") {
    testPskAudit()
}

// ---- 0.13.0 §3: экспорт позиций — векторы паритета с Android ----
// NodePositionsExportTest.kt (Android) содержит те же векторы
func testNodePositionsExport() {
    // Фикстура: 999 с высотой, 555 без — вход перепутан (проверка сортировки)
    let pts = [
        NodePositionsExport.Point(num: 999, name: "Тест-нода (!000003e7)",
                                  latitude: 53.24431, longitude: 50.18583, altitude: 150),
        NodePositionsExport.Point(num: 555, name: "Ретранслятор (!0000022b)",
                                  latitude: 53.25, longitude: 50.2),
    ]
    let gpxExpected = """
    <?xml version="1.0" encoding="UTF-8"?>
    <gpx version="1.1" creator="MeshClient" xmlns="http://www.topografix.com/GPX/1/1">
      <wpt lat="53.2500000" lon="50.2000000">
        <name>Ретранслятор (!0000022b)</name>
      </wpt>
      <wpt lat="53.2443100" lon="50.1858300">
        <ele>150</ele>
        <name>Тест-нода (!000003e7)</name>
      </wpt>
    </gpx>

    """
    let gpx = String(decoding: NodePositionsExport.gpx(points: pts), as: UTF8.self)
    expectEqual(gpx, gpxExpected, "gpx: точное совпадение (сортировка по num, ele, name)")
    let gpxFromSorted = String(decoding: NodePositionsExport.gpx(points: [pts[1], pts[0]]),
                               as: UTF8.self)
    expectEqual(gpxFromSorted, gpxExpected, "gpx: порядок входа не важен (сортировка)")

    let kmlExpected = """
    <?xml version="1.0" encoding="UTF-8"?>
    <kml xmlns="http://www.opengis.net/kml/2.2">
      <Document>
        <name>MeshClient — позиции нод</name>
        <Placemark>
          <name>Ретранслятор (!0000022b)</name>
          <Point><coordinates>50.2000000,53.2500000</coordinates></Point>
        </Placemark>
        <Placemark>
          <name>Тест-нода (!000003e7)</name>
          <Point><coordinates>50.1858300,53.2443100,150</coordinates></Point>
        </Placemark>
      </Document>
    </kml>

    """
    let kml = String(decoding: NodePositionsExport.kml(points: pts), as: UTF8.self)
    expectEqual(kml, kmlExpected, "kml: точное совпадение (lon,lat[,alt])")

    // Экранирование XML в name
    let esc = String(decoding: NodePositionsExport.gpx(points: [
        NodePositionsExport.Point(num: 1, name: "a&b<c>\"d", latitude: 0, longitude: 0),
    ]), as: UTF8.self)
    check(esc.contains("<name>a&amp;b&lt;c&gt;&quot;d</name>"), "gpx: xml-экранирование name")

    // Имя файла и !hex8
    expectEqual(NodePositionsExport.suggestedFilename(.gpx), "meshclient-positions.gpx",
                "suggestedFilename gpx")
    expectEqual(NodePositionsExport.suggestedFilename(.kml), "meshclient-positions.kml",
                "suggestedFilename kml")
    expectEqual(NodePositionsExport.nodeIDString(999), "!000003e7", "nodeIDString")
}
runTest("Экспорт позиций (0.13.0 §3): GPX/KML — векторы паритета с Android") {
    testNodePositionsExport()
}

// ---- 0.13.0 §4/§5: ChatStore — FTS5-поиск и персист телеметрии ----
// Паритет с ChatStoreTest.kt (Android): testFtsSearchFindsMessages /
// testFtsSearchPrefixAndDeleteSync / testTelemetryPersistenceAndRetention
func testChatStoreFtsAndTelemetry() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))

    func msg(_ id: UInt32, _ from: UInt32, _ text: String,
             incoming: Bool = false) -> ChatMessage {
        ChatMessage(packetID: id, fromNode: from, text: text, date: Date(),
                    isIncoming: incoming, status: .delivered, channelIndex: 0)
    }
    let m1 = msg(1, 7, "привет mesh")
    let m3 = msg(3, 9, "канал mesh-сообщение", incoming: true)
    store.save(direct: [7: [m1, msg(2, 7, "совсем другой текст")]],
               channels: [0: [m3]],
               reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()

    let hits = store.search("mesh")
    check(hits.contains { $0.convKey == "node:7" && $0.packetID == 1 },
          "fts: личный чат найден")
    check(hits.contains { $0.convKey == "chan:0" && $0.packetID == 3 },
          "fts: канал найден")
    check(!hits.contains { $0.packetID == 2 }, "fts: нерелевантное исключено")
    check(store.search("xyzнет").isEmpty, "fts: пустой результат")
    store.search("\"- OR (") // спецсимволы FTS5 экранируются — без исключения

    // Удаление (0.16.0 §1: инкрементальная запись — явное удаление строк) —
    // FTS синхронизируется триггером; те же экземпляры сообщений (msg()
    // использует Date() — новый экземпляр дал бы другой msg_key)
    store.deleteMessageRow(convKey: "node:7", m1)
    store.deleteMessageRow(convKey: "chan:0", m3)
    check(store.search("mesh").isEmpty, "fts: удаление синхронизировано")

    // Телеметрия: round-trip + ретенция per-node
    var s = ChatStore.TelemetrySample(nodeNum: 7, ts: 1000, kind: 1)
    s.battery = 87
    s.voltage = 4.05
    s.temperature = 21.5
    s.ch1Voltage = 4.1
    store.addTelemetrySample(s)
    let samples = store.telemetrySamples(nodeNum: 7)
    check(samples.count == 1, "telemetry: один образец")
    check(samples.first?.battery == 87, "telemetry: battery")
    check(samples.first?.voltage == 4.05, "telemetry: voltage")
    check(samples.first?.temperature == 21.5, "telemetry: temperature")
    check(samples.first?.ch1Voltage == 4.1, "telemetry: ch1Voltage")
    for i in 0..<600 {
        var t = ChatStore.TelemetrySample(nodeNum: 7, ts: UInt32(2000 + i), kind: 1)
        t.battery = UInt32(i % 100)
        store.addTelemetrySample(t)
    }
    let kept = store.telemetrySamples(nodeNum: 7)
    check(kept.count == 500, "telemetry: ретенция 500 на ноду")
    check(kept.first?.ts == 2599, "telemetry: свежие первыми")
    var other = ChatStore.TelemetrySample(nodeNum: 8, ts: 1, kind: 1)
    other.battery = 50
    store.addTelemetrySample(other)
    check(store.telemetrySamples(nodeNum: 8).count == 1, "telemetry: другие ноды не затронуты")

    // Конфигурация каналов (0.13.1): имена/роли без PSK — round-trip
    store.save(direct: [7: [msg(1, 7, "привет")]], channels: [:],
               reactions: [:], unread: [:], prefs: NodePrefs(),
               channelInfos: [
                   ChannelInfo(index: 0, name: "LongFast", uplinkEnabled: true, roleRaw: 1),
                   ChannelInfo(index: 1, name: "Samara", uplinkEnabled: true, roleRaw: 2,
                               pskSize: 1, psk: Data([0x01])),
               ])
    store.flushNow()
    let store2 = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
    let archive2 = store2.load()
    check(archive2.channelInfos.count == 2, "channels: round-trip 2 записи")
    let ch1 = archive2.channelInfos.first { $0.index == 1 }
    check(ch1?.name == "Samara", "channels: имя восстановлено")
    check(ch1?.roleRaw == 2, "channels: роль восстановлена")
    check(ch1?.psk.isEmpty == true, "channels: PSK не персистится")
    check(ch1?.pskKnown == false, "channels: pskKnown=false")
    check(ch1?.pskWarning == nil, "channels: нет предупреждения при неизвестном PSK")
    // save с channelInfos=nil не стирает таблицу (дамп/обрыв — таблицы не трогаем)
    store.save(direct: [7: [msg(2, 7, "текст")]], channels: [:],
               reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()
    let archive3 = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json")).load()
    check(archive3.channelInfos.count == 2, "channels: nil не стирает таблицу")
}
runTest("ChatStore (0.13.0 §4/§5): FTS5-поиск + персист телеметрии — паритет с Android") {
    try testChatStoreFtsAndTelemetry()
}

/// Покрытие справочника схемы: все таблицы/колонки имеют русское описание
/// (паритет с Android ChatStoreTest.testSchemaDocsCoverAllTablesAndColumns;
/// ревью 28.12: неэкранированные кавычки в schemaDocsSQL обнулили бы
/// справочник на живой БД — тест поймал бы такое и здесь).
func testChatStoreSchemaDocsCoverage() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-docs-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
    store.save(direct: [:], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs()) // инициализация схемы + schema_docs
    let missing = store.undocumentedSchemaObjects()
    check(missing.isEmpty,
          "schema_docs: полное покрытие таблиц/полей (нет описаний: \(missing))")
}
runTest("ChatStore: покрытие schema_docs — все таблицы/колонки описаны (паритет с Android)") {
    try testChatStoreSchemaDocsCoverage()
}

/// heard-events (v5): запись, выборка, дедупликация PK (node_num, ts) —
/// паритет с Android ChatStoreTest.testHeardEventsAddQueryDedup.
func testChatStoreHeardEvents() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-heard-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
    let now = Int64(Date().timeIntervalSince1970)
    store.addHeardEvent(nodeNum: 42, tsSec: now)
    store.addHeardEvent(nodeNum: 42, tsSec: now) // точный дубликат — PK (node_num, ts)
    store.addHeardEvent(nodeNum: 43, tsSec: now - 60)
    let all = store.heardEvents(limit: 10)
    check(all.count == 2, "heard-events: дедупликация та же нода+ts → одна строка (получено \(all.count))")
    let byNode = store.heardEvents(nodeNum: 42)
    check(byNode.count == 1 && byNode[0].nodeNum == 42 && byNode[0].tsSec == now,
          "heard-events: выборка по ноде")
}
runTest("ChatStore: heard-events — время ↔ активность нод (паритет с Android)") {
    try testChatStoreHeardEvents()
}

// ---- Пагинация истории (0.16.0 §1, схема v7) ----
// Окно load() (historyPageSize на чат), курсорные страницы messagesPage,
// явные удаления (deleteMessageRow/deleteConversationRows — запись стала
// инкрементальной: INSERT OR REPLACE по msg_key). Паритет с Android
// ChatStoreTest.testHistoryPagination.

func testChatStoreHistoryPagination() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-pagination-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let fileURL = tmpDir.appendingPathComponent("chats.json")
    let store = ChatStore(fileURL: fileURL)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let pageSize = ChatStore.historyPageSize

    // 125 сообщений в личном чате (больше окна)
    let total = 125
    var msgs: [ChatMessage] = []
    for i in 0..<total {
        msgs.append(ChatMessage(packetID: UInt32(1000 + i), fromNode: 5,
                                text: "msg-\(i)", date: base.addingTimeInterval(TimeInterval(i)),
                                isIncoming: true, status: .delivered, channelIndex: 0))
    }
    store.save(direct: [5: msgs], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()

    // load(): окно из последних pageSize сообщений + курсор (rowid старой
    // загруженной строки)
    let loaded = store.load()
    let window = loaded.direct[5] ?? []
    check(window.count == pageSize, "пагинация: окно = historyPageSize (получено \(window.count))")
    check(window.first?.text == "msg-\(total - pageSize)", "пагинация: начало окна")
    check(window.last?.text == "msg-\(total - 1)", "пагинация: последнее сообщение в окне")
    check(loaded.messageCursors["node:5"] != nil, "пагинация: курсор есть")

    // Полная выборка (экспорт, 0.16.0 §1): оконная загрузка сессии на неё
    // не влияет — все 125 сообщений
    let full = store.allMessages(convKey: "node:5")
    check(full.count == total, "пагинация: allMessages — полная выборка (получено \(full.count))")
    check(full.first?.text == "msg-0" && full.last?.text == "msg-\(total - 1)",
          "пагинация: allMessages — порядок по возрастанию id")

    // Страницы мозаикой всю историю без дублей и пропусков: страница 1 =
    // msg-25..msg-74 (pageSize шт., hasMore), страница 2 = msg-0..msg-24
    // (остаток, без hasMore), дальше — пусто
    let page1 = store.messagesPage(convKey: "node:5", beforeID: loaded.messageCursors["node:5"])
    check(page1.messages.count == pageSize && page1.hasMore, "пагинация: страница 1 = pageSize шт. + hasMore")
    check(page1.messages.first?.text == "msg-\(total - 2 * pageSize)"
          && page1.messages.last?.text == "msg-\(total - pageSize - 1)",
          "пагинация: страница 1 мозаикой (старые → новые)")
    let page2 = store.messagesPage(convKey: "node:5", beforeID: page1.oldestLoadedID)
    check(page2.messages.count == total - 2 * pageSize && !page2.hasMore,
          "пагинация: последняя страница — остаток, без hasMore")
    check(page2.messages.first?.text == "msg-0", "пагинация: начало истории")
    let page3 = store.messagesPage(convKey: "node:5", beforeID: page2.oldestLoadedID)
    check(page3.messages.isEmpty && !page3.hasMore, "пагинация: за началом — пустая страница")

    // hasMoreMessages: курсор nil — нет; за началом — нет
    check(store.hasMoreMessages(convKey: "node:5", beforeID: loaded.messageCursors["node:5"]),
          "пагинация: hasMoreMessages — есть")
    check(!store.hasMoreMessages(convKey: "node:5", beforeID: page2.oldestLoadedID),
          "пагинация: hasMoreMessages — за началом")
    check(!store.hasMoreMessages(convKey: "node:5", beforeID: nil),
          "пагинация: hasMoreMessages — курсор nil")

    // INSERT OR REPLACE: обновление статуса — одна строка, без дублей
    var mStatus = ChatMessage(packetID: 555, fromNode: 8, text: "статус", date: base,
                              isIncoming: false, status: .sending, channelIndex: 0)
    store.save(direct: [8: [mStatus]], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()
    mStatus.status = .delivered
    store.save(direct: [8: [mStatus]], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()
    let afterStatus = ChatStore(fileURL: fileURL).load()
    check(afterStatus.direct[8]?.count == 1, "пагинация: OR REPLACE — без дублей при обновлении статуса")
    check(afterStatus.direct[8]?.first?.status == .delivered, "пагинация: статус обновлён")

    // deleteMessageRow: строка удалена, остальная история цела
    let mDel = ChatMessage(packetID: 999, fromNode: 7, text: "удалить", date: base,
                           isIncoming: true, status: .delivered, channelIndex: 0)
    store.save(direct: [7: [mDel]], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()
    store.deleteMessageRow(convKey: "node:7", mDel)
    let afterDelete = ChatStore(fileURL: fileURL).load()
    check(afterDelete.direct[7] == nil, "пагинация: deleteMessageRow — строка удалена")
    check(afterDelete.direct[5]?.count == pageSize, "пагинация: deleteMessageRow — другие чаты целы")

    // deleteConversationRows: чат целиком, включая сообщения вне окна
    store.deleteConversationRows(convKey: "node:5")
    let afterClear = ChatStore(fileURL: fileURL).load()
    check(afterClear.direct[5] == nil, "пагинация: deleteConversationRows — чат исчез (включая вне окна)")
    check(afterClear.direct[8]?.count == 1, "пагинация: deleteConversationRows — другие чаты целы")
}
runTest("ChatStore: пагинация истории — окно/курсоры/страницы/удаления (паритет с Android)") {
    try testChatStoreHistoryPagination()
}

/// Миграция v6→v7 на существующей БД: бэкфилл msg_key (формула
/// «<ключ чата>-fromNode-packetID-dateISO» — та же, что Swift msgKey) +
/// UNIQUE-индекс + схлопывание точных дублей ключа; deleteMessageRow
/// работает по бэкфилленному ключу. Паритет с Android
/// ChatStoreTest.testHistoryPaginationMigration.
func testChatStoreHistoryPaginationMigrationV6toV7() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-pagination-mig-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let fileURL = tmpDir.appendingPathComponent("chats.json")
    let dbPath = tmpDir.appendingPathComponent("chats.db").path

    // БД старой схемы (v6: в messages нет msg_key; есть точный дубль
    // ключа — одна доставка пакета дважды в ту же секунду)
    var handle: OpaquePointer?
    guard sqlite3_open(dbPath, &handle) == SQLITE_OK, let handle else {
        check(false, "миграция v7: не удалось создать тестовую БД")
        return
    }
    defer { sqlite3_close(handle) }
    let ddl = """
        CREATE TABLE messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            conv_key TEXT NOT NULL,
            packet_id INTEGER NOT NULL,
            from_node INTEGER NOT NULL,
            text TEXT NOT NULL,
            date TEXT NOT NULL,
            is_incoming INTEGER NOT NULL,
            status TEXT NOT NULL,
            channel_index INTEGER NOT NULL DEFAULT 0,
            reply_id INTEGER, lat REAL, lon REAL, alt INTEGER);
        INSERT INTO messages (conv_key, packet_id, from_node, text, date, is_incoming, status, channel_index) VALUES
            ('node:5', 101, 5, 'old-1', '2023-11-14T22:13:20Z', 1, 'delivered', 0),
            ('node:5', 102, 5, 'old-2', '2023-11-14T22:13:21Z', 1, 'delivered', 0),
            ('node:5', 101, 5, 'old-1-dup', '2023-11-14T22:13:20Z', 1, 'delivered', 0);
        PRAGMA user_version = 6;
        """
    guard sqlite3_exec(handle, ddl, nil, nil, nil) == SQLITE_OK else {
        check(false, "миграция v7: не удалось создать тестовую схему v6")
        return
    }

    // load() мигрирует v6→v7: дубль схлопнут (осталась ранняя строка),
    // msg_key заполнен формулой Swift-слоя
    let loaded = ChatStore(fileURL: fileURL).load()
    check(loaded.direct[5]?.count == 2, "миграция v7: дубль ключа схлопнут (получено \(loaded.direct[5]?.count ?? -1))")
    check(loaded.direct[5]?.first?.text == "old-1", "миграция v7: осталась ранняя строка дубля")
    check(loaded.messageCursors["node:5"] != nil, "миграция v7: курсор окна")

    // deleteMessageRow по бэкфилленному ключу (формула совпала)
    let m1 = ChatMessage(packetID: 101, fromNode: 5, text: "old-1",
                         date: Date(timeIntervalSince1970: 1_700_000_000),
                         isIncoming: true, status: .delivered, channelIndex: 0)
    let store = ChatStore(fileURL: fileURL)
    store.deleteMessageRow(convKey: "node:5", m1)
    let after = ChatStore(fileURL: fileURL).load()
    check(after.direct[5]?.count == 1 && after.direct[5]?.first?.text == "old-2",
          "миграция v7: deleteMessageRow по бэкфилленному ключу")
}
runTest("ChatStore: миграция v6→v7 — бэкфилл msg_key + дедуп (паритет с Android)") {
    try testChatStoreHistoryPaginationMigrationV6toV7()
}

/// Round-trip даунгрейд-пути (ревью 30.12, P3-покрытие): старый билд
/// (до-0.16.0) пишет строки без msg_key (NULL) в v7-БД; якорь user_version=1
/// сбрасывает версию при открытии → v7-блок перемигрируется → бэкфилл
/// заполняет ключи NULL-строк → deleteMessageRow работает по бэкфилленному
/// ключу. На Android якоря нет (ступенчатые версии) — путь даунгрейда не
/// перемигрируется; задокументировано в 14-code-review (редкий edge:
/// понижение установки блокируется versionCode).
func testChatStoreMsgKeyNullRoundTrip() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-nullkey-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let fileURL = tmpDir.appendingPathComponent("chats.json")
    let date = Date(timeIntervalSince1970: 1_700_000_000)

    let store = ChatStore(fileURL: fileURL)
    let m1 = ChatMessage(packetID: 101, fromNode: 5, text: "обычное", date: date,
                         isIncoming: true, status: .delivered, channelIndex: 0)
    store.save(direct: [5: [m1]], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()

    // Старый билд: сырой INSERT без msg_key (NULL) — БД уже v7
    let dbPath = fileURL.deletingPathExtension().appendingPathExtension("db").path
    var handle: OpaquePointer?
    guard sqlite3_open(dbPath, &handle) == SQLITE_OK, let handle else {
        check(false, "msg_key NULL: не удалось открыть БД для сырого INSERT")
        return
    }
    defer { sqlite3_close(handle) }
    let ddl = "INSERT INTO messages (conv_key, packet_id, from_node, text, date, is_incoming, status, channel_index) " +
        "VALUES ('node:5', 202, 5, 'из старого билда', '2023-11-14T22:13:20Z', 1, 'delivered', 0)"
    guard sqlite3_exec(handle, ddl, nil, nil, nil) == SQLITE_OK else {
        check(false, "msg_key NULL: сырой INSERT не удался")
        return
    }

    // Новый билд: load() → перемигрирует (якорь) → бэкфилл заполняет ключ
    let reloaded = ChatStore(fileURL: fileURL).load()
    check(reloaded.direct[5]?.count == 2, "msg_key NULL: бэкфилл — 2 сообщения (получено \(reloaded.direct[5]?.count ?? -1))")

    // deleteMessageRow по бэкфилленному ключу (формула совпала)
    let m2 = ChatMessage(packetID: 202, fromNode: 5, text: "из старого билда", date: date,
                         isIncoming: true, status: .delivered, channelIndex: 0)
    ChatStore(fileURL: fileURL).deleteMessageRow(convKey: "node:5", m2)
    let after = ChatStore(fileURL: fileURL).load()
    check(after.direct[5]?.count == 1 && after.direct[5]?.first?.text == "обычное",
          "msg_key NULL: deleteMessageRow по бэкфилленному ключу")
}
runTest("ChatStore: msg_key NULL round-trip (даунгрейд-путь — строки старого билда)") {
    try testChatStoreMsgKeyNullRoundTrip()
}

/// FTS-синхронность после INSERT OR REPLACE (ревью 30.12, P3-покрытие):
/// REPLACE = delete+insert → ad/ai-триггеры держат external-content
/// консистентным; поиск находит сообщение после обновления статуса, дублей
/// нет. (FTS-тест удалений переключён с save-replace на deleteMessageRow —
/// путь REPLACE ранее не проверялся.)
func testChatStoreFtsAfterReplace() throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-ftsq-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let store = ChatStore(fileURL: tmpDir.appendingPathComponent("chats.json"))
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var m = ChatMessage(packetID: 301, fromNode: 6, text: "mesh-статус-апдейт", date: date,
                        isIncoming: false, status: .sending, channelIndex: 0)
    store.save(direct: [6: [m]], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()
    check(store.search("mesh-статус-апдейт").contains { $0.packetID == 301 },
          "FTS REPLACE: найдено до обновления статуса")

    // Обновление статуса: тот же msg_key → OR REPLACE (delete+insert)
    m.status = .delivered
    store.save(direct: [6: [m]], channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    store.flushNow()
    check(store.search("mesh-статус-апдейт").contains { $0.packetID == 301 },
          "FTS REPLACE: найдено после обновления статуса (триггеры синхронны)")
    let reloaded = store.load()
    check(reloaded.direct[6]?.count == 1, "FTS REPLACE: без дублей после OR REPLACE")
    check(reloaded.direct[6]?.first?.status == .delivered, "FTS REPLACE: статус обновлён")
}
runTest("ChatStore: FTS-синхронность после INSERT OR REPLACE (обновление статуса)") {
    try testChatStoreFtsAfterReplace()
}

// ---- Локализация UI (0.16.0 §3) ----
// L10n: разрешение языка (ru/en/system), seed-ключи, fallback на ключ при
// отсутствии записи, rootIdentifier для rebuild. Конвенция ключей —
// docs/analysis/12-localization-design-0.16.0.md (паритет с Android
// strings.xml: составы локалей проверяет компилятор Android-сборки).

func testL10nSeedKeys() throws {
    let saved = UserDefaults.standard.string(forKey: "appLanguage")
    defer {
        if let saved { UserDefaults.standard.set(saved, forKey: "appLanguage") }
        else { UserDefaults.standard.removeObject(forKey: "appLanguage") }
    }

    // ru: seed-ключи по-русски
    L10n.preference = .ru
    check(L10n.language == "ru", "L10n: preference ru → язык ru")
    check(L("menu_settings") == "Настройки…", "L10n: ru menu_settings")
    check(L("settings_language_title") == "Язык", "L10n: ru settings_language_title")

    // en: seed-ключи по-английски
    L10n.preference = .en
    check(L10n.language == "en", "L10n: preference en → язык en")
    check(L("menu_settings") == "Settings…", "L10n: en menu_settings")
    check(L("settings_language_system") == "System", "L10n: en settings_language_system")

    // Отсутствующий ключ → ключ виден (сигнал разработки, не пустота)
    check(L("no_such_key_xyz") == "no_such_key_xyz", "L10n: отсутствующий ключ → ключ")

    // system: разрешение в ru/en (локаль тест-процесса не контролируется)
    L10n.preference = .system
    check(L10n.language == "ru" || L10n.language == "en", "L10n: system → ru/en")

    // rootIdentifier меняется при переключении (rebuild корневого вью)
    L10n.preference = .ru
    let idRu = L10n.rootIdentifier
    L10n.preference = .en
    let idEn = L10n.rootIdentifier
    check(idRu != idEn, "L10n: rootIdentifier меняется при смене языка")
}
runTest("L10n: seed-ключи ru/en + fallback + rootIdentifier (0.16.0 §3)") {
    try testL10nSeedKeys()
}

// ---- Шифрование БД at rest (долг D2) ----
// Контейнер MCHDBE1: magic(7) + nonce(12) + AES-256-GCM(файл). Вектор
// паритета: Android DbCipherTest/ChatStoreTest — golden-вектор формата
// (ключ 0x01×32, nonce 0x02×12, «GoldenVector») и сценарии 1:1.

/// Golden-вектор формата контейнера (побайтовый паритет macOS ↔ Android):
/// ключ 0x01×32, nonce 0x02×12, открытый текст "GoldenVector"
let dbGoldenHex = "4d43484442453102020202020202020202020240b9a52d2f399798b0b8d3ba061bc6cf6ffb07c3adf14c0d89d5338e"

func dataFromHex(_ hex: String) -> Data {
    var data = Data(capacity: hex.count / 2)
    var i = hex.startIndex
    while i < hex.endIndex {
        let next = hex.index(i, offsetBy: 2)
        data.append(UInt8(hex[i..<next], radix: 16)!)
        i = next
    }
    return data
}

func testDbContainerRoundTrip() throws {
    let cipher = TestDbCipher()
    let plain = Data("MeshClient chats.db — тест контейнера".utf8)
    let container = try cipher.encrypt(plain)
    check(DbContainer.isContainer(container), "D2: контейнер распознан по магии")
    check(!DbContainer.isPlaintextSqlite(container), "D2: контейнер — не открытый SQLite")
    check(try cipher.decrypt(container) == plain, "D2: round-trip шифр→дешифр")
    // Чужой ключ — аутентификация не проходит
    let other = TestDbCipher()
    do {
        _ = try other.decrypt(container)
        check(false, "D2: чужой ключ должен отклоняться")
    } catch {
        check(true, "")
    }
    // Битый тег — отклоняется
    var broken = container
    broken[broken.count - 1] ^= 0xFF
    do {
        _ = try cipher.decrypt(broken)
        check(false, "D2: битый тег должен отклоняться")
    } catch {
        check(true, "")
    }
    // Не-контейнер — отклоняется
    do {
        _ = try cipher.decrypt(Data("не контейнер".utf8))
        check(false, "D2: не-контейнер должен отклоняться")
    } catch {
        check(true, "")
    }
}
runTest("D2: контейнер MCHDBE1 — round-trip + чужой ключ/битый тег/мусор") {
    try testDbContainerRoundTrip()
}

func testDbContainerGoldenVector() throws {
    // Побайтовый паритет с Android DbContainerTest: фиксированные
    // ключ/nonce → детерминированный контейнер (общий golden)
    let key = SymmetricKey(data: Data(repeating: 0x01, count: 32))
    let nonce = try AES.GCM.Nonce(data: Data(repeating: 0x02, count: 12))
    let cipher = TestDbCipher(key: key, nonce: nonce)
    let plain = Data("GoldenVector".utf8)
    let expected = dataFromHex(dbGoldenHex)
    let got = try cipher.encrypt(plain)
    check(got == expected, "D2 golden: контейнер == эталон (получено \(got.map { String(format: "%02x", $0) }.joined()))")
    check(try cipher.decrypt(expected) == plain, "D2 golden: эталон дешифруется")
}
runTest("D2: golden-вектор контейнера (паритет формата с Android)") {
    try testDbContainerGoldenVector()
}

/// Файл-хелпер D2-тестов: зашифрованный стор + данные
func testChatStoreEncryptedRoundTrip() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-d2-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("chats.json")
    let cipher = TestDbCipher()
    let date = Date(timeIntervalSince1970: 1_700_000_100)

    // Запись в зашифрованное хранилище
    let store = ChatStore(fileURL: fileURL, encryption: .cipher(cipher))
    let msg = ChatMessage(packetID: 21, fromNode: 5, text: "зашифрованный текст",
                          date: date, isIncoming: true, status: .delivered, channelIndex: 0)
    store.save(direct: [5: [msg]], channels: [:], reactions: [:], unread: [:],
               prefs: NodePrefs(favorites: [5]))
    store.flushNow()

    // На диске — контейнер (магия), открытый SQLite — в рабочем файле
    let dbURL = fileURL.deletingPathExtension().appendingPathExtension("db")
    let diskData = try Data(contentsOf: dbURL)
    check(DbContainer.isContainer(diskData), "D2 round-trip: chats.db — контейнер")
    check(!DbContainer.isPlaintextSqlite(diskData), "D2 round-trip: на диске нет открытого SQLite")
    let workURL = dbURL.appendingPathExtension("work")
    check(FileManager.default.fileExists(atPath: workURL.path), "D2 round-trip: рабочий файл есть")

    // Чтение свежим экземпляром (тот же шир) — данные целы
    let fresh = ChatStore(fileURL: fileURL, encryption: .cipher(cipher))
    let l = fresh.load()
    check(l.direct[5]?.count == 1 && l.direct[5]?.first?.text == "зашифрованный текст",
          "D2 round-trip: данные восстановлены")
    check(l.nodePrefs.favorites == [5], "D2 round-trip: настройки восстановлены")

    // Другой шир — данные не читаются (fail-closed: loadFailed, запись
    // пропускается — контейнер цел)
    let wrong = ChatStore(fileURL: fileURL, encryption: .cipher(TestDbCipher()))
    let empty = wrong.load()
    check(empty.direct.isEmpty, "D2 round-trip: чужой шир — пустой архив")
    wrong.save(direct: [9: [ChatMessage(packetID: 1, fromNode: 1, text: "x",
                                        date: date, isIncoming: true,
                                        status: .sending, channelIndex: 0)]],
               channels: [:], reactions: [:], unread: [:], prefs: NodePrefs())
    wrong.flushNow()
    let afterDisk = try Data(contentsOf: dbURL)
    check(afterDisk == diskData, "D2 round-trip: после неудачной записи контейнер не тронут")
}
runTest("D2: ChatStore — шифрованный round-trip + fail-closed при чужом шире") {
    try testChatStoreEncryptedRoundTrip()
}

func testChatStoreMigrateFromPlaintext() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meshctests-d2-mig-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("chats.json")
    let date = Date(timeIntervalSince1970: 1_700_000_200)

    // Старое хранилище (до D2): открытый SQLite
    let legacy = ChatStore(fileURL: fileURL, encryption: .none)
    let msg = ChatMessage(packetID: 31, fromNode: 7, text: "legacy",
                          date: date, isIncoming: true, status: .delivered, channelIndex: 0)
    legacy.save(direct: [7: [msg]], channels: [:], reactions: [:], unread: [:],
                prefs: NodePrefs(favorites: [7]))
    legacy.flushNow()
    let dbURL = fileURL.deletingPathExtension().appendingPathExtension("db")
    let legacyData = try Data(contentsOf: dbURL)
    check(DbContainer.isPlaintextSqlite(legacyData), "D2 миграция: до — открытый SQLite")

    // Тот же файл — зашифрованным хранилищем: миграция + данные целы
    let cipher = TestDbCipher()
    let migrated = ChatStore(fileURL: fileURL, encryption: .cipher(cipher))
    let l = migrated.load()
    check(l.direct[7]?.count == 1 && l.direct[7]?.first?.text == "legacy",
          "D2 миграция: данные перенесены")
    check(l.nodePrefs.favorites == [7], "D2 миграция: настройки перенесены")
    let afterData = try Data(contentsOf: dbURL)
    check(DbContainer.isContainer(afterData), "D2 миграция: chats.db — контейнер")
    check(!DbContainer.isPlaintextSqlite(afterData), "D2 миграция: открытого SQLite на диске нет")
    check(try cipher.decrypt(afterData).count > 0, "D2 миграция: контейнер дешифруется")

    // Повторное открытие (идемпотентность): данные те же
    let again = ChatStore(fileURL: fileURL, encryption: .cipher(cipher))
    check(again.load().direct[7]?.first?.text == "legacy", "D2 миграция: повторное открытие")
}
runTest("D2: миграция открытой БД в контейнер (паритет с Android)") {
    try testChatStoreMigrateFromPlaintext()
}

// ---- MapClustering: сеточная кластеризация карты (ROADMAP 1.0.0 п.7) ----
// Вектор паритета: Android MapClustererTest.kt — сценарии 1:1.

func nodeAt(_ num: UInt32, _ lat: Double, _ lon: Double) -> MeshNode {
    var n = MeshNode(num: num, longName: "Node\(num)", shortName: "N\(num)",
                     userID: "test-\(num)", lastHeard: nil)
    n.latitude = lat
    n.longitude = lon
    return n
}

func testMapClustering() {
    // 1. Близкие ноды (одна ячейка) → 1 кластер, центроид = среднее
    let a = nodeAt(1, 55.7510, 37.6170)
    let b = nodeAt(2, 55.7515, 37.6175)
    let c = nodeAt(3, 55.7505, 37.6165)
    let items = MapClustering.cluster([a, b, c], cellLon: 0.01)
    check(items.count == 1, "clustering: 3 близкие ноды → 1 кластер (получено \(items.count))")
    if case .cluster(let g) = items[0] {
        check(g.members.count == 3, "clustering: в кластере 3 члена")
        check(abs(g.centroidLat - 55.7510) < 1e-9 && abs(g.centroidLon - 37.6170) < 1e-9,
              "clustering: центроид = среднее арифметическое")
    } else {
        check(false, "clustering: ожидался кластер")
    }
    // 2. Далёкие ноды (разные ячейки) → одиночные
    let far = MapClustering.cluster([nodeAt(1, 55.0, 37.0), nodeAt(2, 56.0, 38.0)], cellLon: 0.01)
    check(far.count == 2 && far.allSatisfy { if case .single = $0 { true } else { false } },
          "clustering: далёкие ноды → одиночные")
    // 3. Размер ячейки влияет на группировку: широкая ячейка → 1 кластер
    let wide = MapClustering.cluster([nodeAt(1, 55.0, 37.0), nodeAt(2, 56.0, 38.0)], cellLon: 5.0)
    check(wide.count == 1, "clustering: cellLon=5° группировал обе ноды")
    // 4. excluded (своя/фокусная) всегда одиночные, остальные — без пары
    let own = nodeAt(7, 55.7510, 37.6170)
    let other = nodeAt(8, 55.7512, 37.6172)
    let withExcl = MapClustering.cluster([own, other], cellLon: 0.01, excluded: [7])
    check(withExcl.count == 2, "clustering: excluded не кластеризуется (получено \(withExcl.count))")
    check(withExcl.contains { if case .single(let n) = $0 { n.num == 7 } else { false } },
          "clustering: excluded-нода одиночная")
    check(withExcl.allSatisfy { if case .single = $0 { true } else { false } },
          "clustering: без пары остальные тоже одиночные")
    // 5. Разная широта (одна долгота) — ордината Меркатора разносит ячейки
    let latPair = MapClustering.cluster([nodeAt(1, 55.0, 37.0), nodeAt(2, 56.0, 37.0)], cellLon: 0.01)
    check(latPair.count == 2, "clustering: 1° широты → разные ячейки")
    // 6. Пустой список / cellLon ≤ 0
    check(MapClustering.cluster([], cellLon: 0.01).isEmpty, "clustering: пустой список")
    let noCell = MapClustering.cluster([a, b], cellLon: 0)
    check(noCell.count == 2 && noCell.allSatisfy { if case .single = $0 { true } else { false } },
          "clustering: cellLon=0 → одиночные")
    // 7. Детерминированность: одинаковый вход → одинаковый порядок (id)
    let r1 = MapClustering.cluster([a, b, c, nodeAt(4, 55.9, 37.9)], cellLon: 0.05)
    let r2 = MapClustering.cluster([a, b, c, nodeAt(4, 55.9, 37.9)], cellLon: 0.05)
    check(r1.map(\.id) == r2.map(\.id), "clustering: порядок детерминирован")
    // 8. Независимость от порядка входа (абсолютная сетка — паритет:
    //    панель не перестраивает кластеры)
    let sh1 = MapClustering.cluster([a, b], cellLon: 0.01)
    let sh2 = MapClustering.cluster([b, a], cellLon: 0.01)
    check(sh1.map(\.id) == sh2.map(\.id), "clustering: порядок входа не влияет")
    // 9. Тиры размера маркера (паритет с Android clusterSizeDp)
    check(MapClustering.clusterSize(count: 2) == 30 && MapClustering.clusterSize(count: 9) == 30,
          "clustering: 2–9 → 30pt")
    check(MapClustering.clusterSize(count: 10) == 36 && MapClustering.clusterSize(count: 49) == 36,
          "clustering: 10–49 → 36pt")
    check(MapClustering.clusterSize(count: 50) == 42, "clustering: ≥50 → 42pt")
    // 10. Ордината Меркатора: 0° → 0; симметрия; зажим ±85°
    check(abs(MapClustering.mercYDeg(lat: 0)) < 1e-12, "clustering: mercY(0°) = 0")
    check(abs(MapClustering.mercYDeg(lat: 45) + MapClustering.mercYDeg(lat: -45)) < 1e-9,
          "clustering: mercY симметрична")
    check(MapClustering.mercYDeg(lat: 89) == MapClustering.mercYDeg(lat: 85),
          "clustering: mercY зажат ±85°")
}
runTest("MapClustering: сеточная кластеризация — паритет с Android MapClusterer") {
    try testMapClustering()
}

print("")
print("Проверок выполнено: \(checksRun)")
if failures.isEmpty {
    print("ВСЕ ТЕСТЫ ПРОЙДЕНЫ ✓")
    exit(0)
} else {
    print("ПРОВАЛЕНО: \(failures.count)")
    for f in failures { print("  ✗ \(f)") }
    exit(1)
}
