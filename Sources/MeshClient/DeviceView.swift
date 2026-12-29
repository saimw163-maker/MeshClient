import SwiftUI
import MeshClientCore

/// Панель информации о подключённой рации — открывается кликом
/// по строке устройства в секции «Устройство»
struct DeviceView: View {
    @EnvironmentObject var session: MeshSession
    @State private var showSettings = false

    private var device: DeviceInfo { session.deviceInfo }

    private var stateText: String {
        switch session.state {
        case .connected:
            return session.configReady ? L("device_state_ready") : L("device_state_config_loading")
        case .connecting:
            return L("device_state_connecting")
        case .scanning:
            return L("device_state_scanning")
        case .disconnected:
            return L("device_state_disconnected")
        case .off:
            return L("device_state_bt_off")
        case .poweredOn:
            return L("device_state_bt_on")
        }
    }

    private var stateColor: Color {
        switch session.state {
        case .connected: return session.configReady ? .green : .orange
        case .connecting, .scanning: return .orange
        case .disconnected: return .red
        default: return .gray
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 10, height: 10)
                    Text(device.name.isEmpty ? "Meshtastic" : device.name)
                        .font(.title2.bold())
                }
                Text(stateText)
                    .foregroundStyle(.secondary)

                Grid(horizontalSpacing: 14, verticalSpacing: 6) {
                    if let num = device.nodeNum {
                        infoRow(L("node_card_id"), String(format: "!%08x  (%u)", num, num))
                    }
                    if let fw = device.firmwareVersion {
                        infoRow(L("device_firmware"), fw)
                    }
                    if let edition = device.firmwareEdition {
                        infoRow(L("device_firmware_edition"), edition)
                    }
                    if let mode = device.pairingModeText {
                        GridRow {
                            Text(L("device_bt_pairing")).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Text(mode)
                                if device.pairingIsOpen {
                                    Text(L("device_open_api"))
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 4)
                                        .background(Capsule().fill(Color.orange.opacity(0.15)))
                                }
                            }
                        }
                    }
                    if let reboots = device.rebootCount {
                        infoRow(L("device_reboots"), "\(reboots)")
                    }
                    if let nodedb = device.nodedbCount {
                        infoRow(L("device_nodedb_count"), "\(nodedb)")
                    }
                    if let deviceID = device.deviceID, !deviceID.isEmpty {
                        infoRow("Device ID", deviceID)
                    }
                    if let connectedAt = device.connectedAt {
                        GridRow {
                            Text(L("device_connected_at")).foregroundStyle(.secondary)
                            Text(connectedAt.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    if let lora = loraSummary() {
                        infoRow("LoRa", lora)
                    }
                }
                .font(.callout)

                // Телеметрия своей ноды: батарея, напряжение, загрузка
                // канала, эфирное время, аптайм, датчики (TELEMETRY_APP)
                if session.state == .connected,
                   let myNode = session.nodes[session.myNodeNum],
                   TelemetryInfoGrid.hasData(myNode) {
                    Divider()
                    Text(L("node_card_telemetry_label"))
                        .font(.headline)
                    TelemetryInfoGrid(node: myNode)
                }

                if session.state != .connected {
                    Text(L("device_more_info_hint"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        // Без navigationTitle: заголовок окна держит ContentView.windowTitle
        // («MeshClient <версия> · <место>», 0.15.0) — внутренний перекрывал бы его
        .toolbar {
            Button {
                showSettings = true
            } label: {
                Label(L("device_settings_nav_title"), systemImage: "gearshape")
            }
            .help(L("device_settings_entry_help"))
            .disabled(session.state != .connected || !session.configReady)
        }
        .sheet(isPresented: $showSettings) {
            DeviceSettingsView()
                .environmentObject(session)
        }
    }

    private func loraSummary() -> String? {
        guard let lora = session.loraInfo else { return nil }
        let region = DeviceSettingsView.regionOptions
            .first { $0.0 == lora.regionRaw }?.1 ?? L("device_code_fallback", lora.regionRaw)
        let preset = DeviceSettingsView.presetOptions
            .first { $0.0 == lora.modemPresetRaw }?.1 ?? L("device_code_fallback", lora.modemPresetRaw)
        return L("device_lora_summary", region, preset, lora.hopLimit)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
