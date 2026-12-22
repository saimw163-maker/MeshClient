// MeshCTests — автономный прогон тестов C-ядра (без XCTest: в CLT его нет).
// Запуск: swift run MeshCTests  (exit 0 = все тесты пройдены)

import Foundation
import MeshC
import MeshClientCore
import MeshtasticProto
import SwiftProtobuf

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
runTest("decode: POSITION_APP payload") { try testDecodePositionApp() }
runTest("decode: TELEMETRY_APP ↔ SwiftProtobuf (device/env/power)") { try testTelemetryCrossValidation() }
runTest("decode: TRACEROUTE_APP ↔ SwiftProtobuf (запрос/маршрут)") { try testTracerouteCrossValidation() }
runTest("encode/decode: POSITION_APP геопозиция ↔ SwiftProtobuf") { try testPositionMessageCrossValidation() }
runTest("encode: уровень приёма (POSITION_APP + want_response) ↔ SwiftProtobuf") { try testRxLevelRequestCrossValidation() }
runTest("decode: Data.want_response (ping-запрос vs позиция) ↔ SwiftProtobuf") { try testWantResponseDecoding() }
runTest("decode: метрики приёма пакета (rx_snr/rx_rssi) ↔ SwiftProtobuf") { try testPacketRxMetricsDecoding() }
runTest("decode: reply_id Swift→MeshC") { try testDecodeReplyId() }
runTest("codec: tapback reaction round-trip") { try testReactionCodecRoundTrip() }
runTest("codec: admin encoders ↔ SwiftProtobuf (этап 2)") { try testAdminEncodersCrossValidation() }
runTest("decode: captured failing packets (regression)") { try testDecodeCapturedFailingPackets() }
runTest("decode: unknown LEN fields (pio_env, public_key)") { try testDecodeUnknownLenFields() }
runTest("GeoMath: расстояния/пеленги/роза ветров") { testGeoMath() }
runTest("GeoMath: оценка дальности по RSSI (уровень приёма)") { testRxLevelDistanceEstimate() }
runTest("MeshNode.hasValidPosition: (0,0)/nil/реальные координаты") { testNodeHasValidPosition() }
runTest("ManualPosition: Codable round-trip") { try testManualPositionCodableRoundTrip() }
runTest("ChatStore: персист ручной позиции (рестартоустойчивость)") { try testChatStoreManualPositionPersistence() }
runTest("ChatStore: персист настройки показа позиционных рассылок каналов") { try testChatStoreShowChannelPositionsPersistence() }
runTest("ChatStore: персист заглушённых каналов") { try testChatStoreChannelMutedPersistence() }
runTest("ChatStore: персист настроек алертов нод") { try testChatStoreAlertSettingsPersistence() }
runTest("ChatStore: персист известных нод (алерт «появилась»)") { try testChatStoreKnownNodesPersistence() }
runTest("ChatStore: debounce save + flushNow") { try testChatStoreDebouncedSave() }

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
