import Foundation

/// Детерминированный снапшот состояния сессии — паритет-харнесс волны 1
/// (docs/analysis/09-systemic-recommendation §3.1.3): раннеры macOS и Android
/// проигрывают один и тот же сценарий (Tests/Scenarios/) и сверяют снапшоты
/// с золотыми файлами Tests/Scenarios/expected/<имя>.json.
///
/// КОНТРАКТ (зеркало MeshSession.snapshotJson(), Android):
/// - ключи и порядок полей фиксированы (см. Tests/Scenarios/README.md);
/// - НЕТ wall-clock-полей (lastHeard/дата-время) и локализованных строк —
///   снапшот должен совпадать побайтово на обеих платформах;
/// - координаты — целые latitude_i/longitude_i (единицы 1e-7 градуса);
/// - float (snr/voltage/rx_snr) — формат "%.6g" (значения сценариев
///   подобраны так, что форматтеры Swift и Java совпадают);
/// - статусы сообщений — raw-значения ("sending"/"delivered"/"failed");
/// - сообщения в чатах — в порядке поступления (порядок сценария);
/// - списки нод/каналов/ключей чатов/реакций — отсортированы.
public extension MeshSession {

    func debugSnapshotJSON() -> String {
        var out = "{"
        // channels (сортировка по индексу)
        out += "\"channels\":["
        for (i, ch) in channels.sorted(by: { $0.key < $1.key }).enumerated() {
            if i > 0 { out += "," }
            out += "{\"index\":\(ch.value.index)"
            out += ",\"name\":\(jsonString(ch.value.name))"
            out += ",\"role\":\(ch.value.roleRaw)"
            out += ",\"psk_hex\":\(jsonString(ch.value.psk.map { String(format: "%02x", $0) }.joined()))"
            out += ",\"uplink\":\(ch.value.uplinkEnabled ? "true" : "false")}"
        }
        out += "],"

        // chats (ключи "node:<num>"/"chan:<idx>", сортировка; сообщения —
        // в порядке поступления)
        out += "\"chats\":{"
        var chatKeys: [String] = []
        for (num, msgs) in conversations where !msgs.isEmpty {
            chatKeys.append("node:\(num)")
        }
        for (idx, msgs) in channelMessages where !msgs.isEmpty {
            chatKeys.append("chan:\(idx)")
        }
        chatKeys.sort()
        for (ci, key) in chatKeys.enumerated() {
            if ci > 0 { out += "," }
            let msgs: [ChatMessage]
            if key.hasPrefix("node:") {
                msgs = conversations[UInt32(String(key.dropFirst(5))) ?? 0] ?? []
            } else {
                msgs = channelMessages[Int32(String(key.dropFirst(5))) ?? 0] ?? []
            }
            out += "\(jsonString(key)):["
            out += snapshotMessages(msgs)
            out += "]"
        }
        out += "},"

        out += "\"connected\":\(state == .connected ? "true" : "false"),"
        out += "\"config_ready\":\(configReady ? "true" : "false"),"
        out += "\"canned\":["
        out += cannedMessages.map { jsonString($0) }.joined(separator: ",")
        out += "],"
        // busy-флаг canned-цикла: доказывает, что таймаут get_canned фаерил
        // (иначе busy висит true — сценарий 14-canned-timeout)
        out += "\"canned_busy\":\(cannedMessagesBusy ? "true" : "false"),"
        out += "\"my_node_num\":\(myNodeNum),"

        // node_prefs (сортированные списки)
        out += "\"node_prefs\":{\"favorites\":[\(snapshotU32List(favoriteNodes))],"
        out += "\"ignored\":[\(snapshotU32List(ignoredNodes))],"
        out += "\"muted\":[\(snapshotU32List(mutedNodes))]},"

        // nodes (сортировка по номеру)
        out += "\"nodes\":["
        for (ni, (num, node)) in nodes.sorted(by: { $0.key < $1.key }).enumerated() {
            if ni > 0 { out += "," }
            out += snapshotNode(num: num, node: node)
        }
        out += "],"
        // офлайн-очередь отправки (0.13.0 §2): число сообщений, ожидающих
        // соединения (контракт паритета — Android offlineQueueCount)
        out += "\"offline_queue\":\(offlineQueueCount),"

        // reactions (ключи "node:<num>|<packetID>", сортировка; внутри —
        // по packetID, затем fromNode)
        out += "\"reactions\":{"
        let reactionKeys = reactions.keys.sorted()
        for (ri, key) in reactionKeys.enumerated() {
            if ri > 0 { out += "," }
            let list = (reactions[key] ?? []).sorted {
                if $0.packetID != $1.packetID { return $0.packetID < $1.packetID }
                if $0.fromNode != $1.fromNode { return $0.fromNode < $1.fromNode }
                return $0.emoji < $1.emoji
            }
            out += "\(jsonString(key)):["
            for (li, r) in list.enumerated() {
                if li > 0 { out += "," }
                out += "{\"emoji\":\(jsonString(r.emoji)),\"from\":\(r.fromNode),"
                out += "\"status\":\(jsonString(r.status.rawValue))}"
            }
            out += "]"
        }
        out += "},"

        // unread (сортировка ключей)
        out += "\"unread\":{"
        let unreadKeys = unreadCounts.keys.sorted()
        for (ui, key) in unreadKeys.enumerated() {
            if ui > 0 { out += "," }
            out += "\(jsonString(key)):\(unreadCounts[key] ?? 0)"
        }
        out += "}"

        out += "}"
        return out
    }

    // MARK: - Вспомогательные

    private func snapshotMessages(_ msgs: [ChatMessage]) -> String {
        var out = ""
        for (i, m) in msgs.enumerated() {
            if i > 0 { out += "," }
            // Исходящие: packet_id сессии генерируется случайно
            // (UInt32.random) — нормализован в 0 (контракт: README сценариев);
            // корреляция ACK проверяется статусом сообщения.
            out += "{\"packet_id\":\(m.isIncoming ? String(m.packetID) : "0"),\"from\":\(m.fromNode),"
            out += "\"incoming\":\(m.isIncoming ? "true" : "false"),"
            out += "\"text\":\(jsonString(m.text)),"
            out += "\"status\":\(jsonString(m.status.rawValue)),"
            out += "\"channel\":\(m.channelIndex),"
            out += "\"reply_id\":\(m.replyID.map { String($0) } ?? "null"),"
            if let lat = m.latitude {
                out += "\"lat_i\":\(Int((lat * 1e7).rounded())),"
                out += "\"lon_i\":\(Int(((m.longitude ?? 0) * 1e7).rounded())),"
                out += "\"alt\":\(m.altitude.map { String($0) } ?? "null")}"
            } else {
                out += "\"lat_i\":null,\"lon_i\":null,\"alt\":null}"
            }
        }
        return out
    }

    private func snapshotNode(num: UInt32, node: MeshNode) -> String {
        var out = "{\"num\":\(num)"
        out += ",\"long_name\":\(jsonString(node.longName))"
        out += ",\"short_name\":\(jsonString(node.shortName))"
        out += ",\"user_id\":\(jsonString(node.userID))"
        out += ",\"channel\":\(node.channel)"
        out += ",\"lat_i\":\(node.latitude.map { String(Int(($0 * 1e7).rounded())) } ?? "null")"
        out += ",\"lon_i\":\(node.longitude.map { String(Int(($0 * 1e7).rounded())) } ?? "null")"
        out += ",\"alt\":\(node.altitude.map { String($0) } ?? "null")"
        out += ",\"snr\":\(node.snr.map { g6(Double($0)) } ?? "null")"
        out += ",\"hops_away\":\(node.hopsAway.map { String($0) } ?? "null")"
        out += ",\"battery\":\(node.batteryLevel.map { String($0) } ?? "null")"
        out += ",\"voltage\":\(node.voltage.map { g6(Double($0)) } ?? "null")"
        out += ",\"uptime_seconds\":\(node.uptimeSeconds.map { String($0) } ?? "null")"
        out += ",\"via_mqtt\":\(node.viaMqtt ? "true" : "false")"
        out += ",\"traceroute_route\":\(node.tracerouteRoute.map { snapshotU32List(Set($0)) } ?? "null")"
        out += ",\"rx_snr\":\(node.rxLevelSnr.map { g6(Double($0)) } ?? "null")"
        out += ",\"rx_rssi\":\(node.rxLevelRssi.map { String($0) } ?? "null")}"
        return out
    }

    private func snapshotU32List(_ set: Set<UInt32>) -> String {
        set.sorted().map { String($0) }.joined(separator: ",")
    }

    /// "%.6g" + усечение значимых нулей — паритет с Kotlin g6()
    /// (контракт снапшота: Tests/Scenarios/README.md). Значения сценариев —
    /// простые (без экспоненциальной нотации).
    private func g6(_ v: Double) -> String {
        var s = String(format: "%.6g", v)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s
    }

    /// JSON-экранирование строки (UTF-8; управляющие < 0x20 — \u00XX).
    private func jsonString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}
