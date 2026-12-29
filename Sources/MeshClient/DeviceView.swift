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
            return session.configReady ? "Подключено, готово к работе" : "Подключено, загрузка конфигурации…"
        case .connecting:
            return "Подключение…"
        case .scanning:
            return "Поиск устройств…"
        case .disconnected:
            return "Соединение потеряно"
        case .off:
            return "Bluetooth выключен или недоступен"
        case .poweredOn:
            return "Bluetooth включён, устройство не подключено"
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
                        infoRow("ID узла", String(format: "!%08x  (%u)", num, num))
                    }
                    if let fw = device.firmwareVersion {
                        infoRow("Прошивка", fw)
                    }
                    if let edition = device.firmwareEdition {
                        infoRow("Выпуск прошивки", edition)
                    }
                    if let mode = device.pairingModeText {
                        GridRow {
                            Text("Спаривание Bluetooth").foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Text(mode)
                                if device.pairingIsOpen {
                                    Text("открытый API")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 4)
                                        .background(Capsule().fill(Color.orange.opacity(0.15)))
                                }
                            }
                        }
                    }
                    if let reboots = device.rebootCount {
                        infoRow("Перезагрузок", "\(reboots)")
                    }
                    if let nodedb = device.nodedbCount {
                        infoRow("Узлов в базе рации", "\(nodedb)")
                    }
                    if let deviceID = device.deviceID, !deviceID.isEmpty {
                        infoRow("Device ID", deviceID)
                    }
                    if let connectedAt = device.connectedAt {
                        GridRow {
                            Text("Соединено с").foregroundStyle(.secondary)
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
                    Text("Телеметрия")
                        .font(.headline)
                    TelemetryInfoGrid(node: myNode)
                }

                if session.state != .connected {
                    Text("Подключитесь к рации, чтобы увидеть больше информации.")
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
                Label("Настройки устройства", systemImage: "gearshape")
            }
            .help("Имя узла, Bluetooth, LoRa")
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
            .first { $0.0 == lora.regionRaw }?.1 ?? "код \(lora.regionRaw)"
        let preset = DeviceSettingsView.presetOptions
            .first { $0.0 == lora.modemPresetRaw }?.1 ?? "код \(lora.modemPresetRaw)"
        return "регион: \(region); preset: \(preset); hop limit: \(lora.hopLimit)"
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}
