import SwiftUI
import MeshClientCore

/// Настройки устройства (рации): имя узла, Bluetooth, LoRa.
/// Сохранение — AdminMessage{set_owner / set_config} на локальную рацию.
struct DeviceSettingsView: View {
    @EnvironmentObject var session: MeshSession
    @Environment(\.dismiss) private var dismiss

    // Имя узла (owner)
    @State private var longName = ""
    @State private var shortName = ""
    // Bluetooth
    @State private var btModeRaw: Int32 = 0
    @State private var fixedPinText = ""
    // LoRa
    @State private var loraRegionRaw: Int32 = 0
    @State private var modemPresetRaw: Int32 = 0
    @State private var hopLimitValue = 3
    // Координаты
    @State private var latText = ""
    @State private var lonText = ""
    @State private var altText = ""
    @State private var posError: String?

    /// Регионы LoRa (raw value из proto RegionCode)
    static let regionOptions: [(Int32, String)] = [
        (0, "Не задан"), (1, "США (US 915)"), (2, "Европа 433 (EU_433)"),
        (3, "Европа 868 (EU_868)"), (4, "Китай (CN 470)"), (5, "Япония (JP 920)"),
        (6, "ANZ (AU/NZ/BR)"), (7, "Корея (KR 920)"), (8, "Тайвань (TW 920)"),
        (9, "Россия (RU 868)"), (10, "Индия (IN 865)"), (11, "Новая Зеландия 865"),
        (12, "Таиланд (TH 920)"), (13, "2.4 ГГц (LORA_24)"),
        (14, "Украина 433 (UA_433)"), (15, "Украина 868 (UA_868)"),
    ]

    /// Modem-пресеты (raw value из proto ModemPreset)
    static let presetOptions: [(Int32, String)] = [
        (0, "LongFast"), (1, "LongSlow"), (2, "VeryLongSlow"), (3, "MediumSlow"),
        (4, "MediumFast"), (5, "ShortSlow"), (6, "ShortFast"), (7, "LongModerate"),
        (8, "ShortTurbo"), (9, "LongTurbo"), (10, "LiteFast"), (11, "LiteSlow"),
        (12, "NarrowFast"), (13, "NarrowSlow"),
    ]

    private var longNameInvalid: Bool {
        longName.trimmingCharacters(in: .whitespaces).count > 40
    }
    private var shortNameInvalid: Bool {
        shortName.trimmingCharacters(in: .whitespaces).count > 4
    }
    private var fixedPinInvalid: Bool {
        btModeRaw == 1 && UInt32(fixedPinText.trimmingCharacters(in: .whitespaces)) == nil
    }

    var body: some View {
        Form {
            Section("Имя узла") {
                TextField("Длинное имя (до 40 символов)", text: $longName)
                TextField("Короткое имя (до 4 символов)", text: $shortName)
                if longNameInvalid || shortNameInvalid {
                    Text("Слишком длинное имя — прошивка отклонит (лимиты: 40/4 символа)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button("Сохранить имя") { saveOwner() }
                    .disabled(longName.trimmingCharacters(in: .whitespaces).isEmpty
                              || longNameInvalid || shortNameInvalid)
            }

            Section("Bluetooth") {
                Picker("Режим спаривания", selection: $btModeRaw) {
                    Text("Random PIN — код показывается на экране рации").tag(Int32(0))
                    Text("Fixed PIN — постоянный код").tag(Int32(1))
                    Text("No PIN — открытый API (небезопасно)").tag(Int32(2))
                }
                if btModeRaw == 1 {
                    TextField("PIN (например, 123456)", text: $fixedPinText)
                }
                if btModeRaw == 2 {
                    Label("Внимание: любое устройство в радиусе Bluetooth сможет читать базу нод и отправлять пакеты через вашу рацию.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button("Сохранить Bluetooth") { saveBluetooth() }
                    .disabled(fixedPinInvalid)
            }

            Section("Координаты") {
                if let manual = session.manualPosition {
                    Label(String(format: "Позиция зафиксирована вручную: %.5f, %.5f — карта жёстко использует эти координаты",
                                 manual.latitude, manual.longitude),
                          systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if session.manualPosition == nil, session.state != .connected {
                    // Раньше «Сохранить координаты» без подключения молча
                    // проигрывало (ошибка жила в панели устройства) — явно
                    // предупреждаем здесь
                    Text("Нет подключения к рации — координаты можно сохранить только после подключения")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("Широта (напр. 53.195718)", text: $latText)
                TextField("Долгота (напр. 50.100193)", text: $lonText)
                TextField("Высота, м (необязательно)", text: $altText)
                if let posError {
                    Text(posError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Button("Сохранить координаты") { savePosition() }
                        .disabled(parseCoord(latText) == nil || parseCoord(lonText) == nil)
                    Button("Сбросить фиксированную позицию") {
                        session.removeFixedPosition()
                        latText = ""
                        lonText = ""
                        altText = ""
                    }
                    .disabled(session.positionFixed != true
                              && session.manualPosition == nil)
                }
                Text(session.positionFixed == true || session.manualPosition != nil
                     ? "Рация распространяет фиксированную позицию в mesh-сеть. «Сбросить» снимет фиксацию на рации и снова начнёт принимать позиции по GPS/broadcast."
                     : "Фиксированная позиция не задана (используется GPS, если он есть). После сохранения координаты жёстко фиксируются на карте: broadcast-позиции своей ноды будут игнорироваться, пока не нажмёте «Сбросить».")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("LoRa") {
                Picker("Регион", selection: $loraRegionRaw) {
                    ForEach(DeviceSettingsView.regionOptions, id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                Picker("Modem preset", selection: $modemPresetRaw) {
                    ForEach(DeviceSettingsView.presetOptions, id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                Stepper("Hop limit: \(hopLimitValue)", value: $hopLimitValue, in: 0...7)
                Text("Смена региона или preset обычно перезагружает рацию — приложение переподключится автоматически. Убедитесь, что preset совпадает с сетью (например, LongFast), иначе сообщения перестанут ходить.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button("Сохранить LoRa") { saveLoRa() }
            }

            Section {
                Button("Закрыть") { dismiss() }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Настройки устройства")
        .frame(minWidth: 540, minHeight: 640)
        .onAppear(perform: prefill)
    }

    // MARK: Actions

    private func saveOwner() {
        let long = longName.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !long.isEmpty, !longNameInvalid, !shortNameInvalid else { return }
        session.setDeviceOwnerNames(longName: long, shortName: short)
    }

    private func saveBluetooth() {
        var pin: UInt32 = 0
        if btModeRaw == 1 {
            guard let parsed = UInt32(fixedPinText.trimmingCharacters(in: .whitespaces)) else { return }
            pin = parsed
        }
        session.setBluetoothPairing(mode: btModeRaw, fixedPin: pin)
    }

    private func saveLoRa() {
        session.setLoRa(region: loraRegionRaw,
                        modemPreset: modemPresetRaw,
                        hopLimit: UInt32(hopLimitValue))
    }

    private func parseCoord(_ text: String) -> Double? {
        let normalized = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard !normalized.isEmpty, let value = Double(normalized), value.isFinite else {
            return nil
        }
        return value
    }

    private func savePosition() {
        posError = nil
        guard let lat = parseCoord(latText), lat >= -90, lat <= 90 else {
            posError = "Широта: число от -90 до 90 (запятая допустима как разделитель)"
            return
        }
        guard let lon = parseCoord(lonText), lon >= -180, lon <= 180 else {
            posError = "Долгота: число от -180 до 180"
            return
        }
        var alt: Int32?
        let altTrimmed = altText.trimmingCharacters(in: .whitespaces)
        if !altTrimmed.isEmpty {
            guard let parsed = Int32(altTrimmed) else {
                posError = "Высота: целое число метров"
                return
            }
            alt = parsed
        }
        session.setFixedPosition(latitude: lat, longitude: lon, altitude: alt)
    }

    private func prefill() {
        if let my = session.nodes[session.myNodeNum] {
            longName = my.longName
            shortName = my.shortName
        }
        // Ручная фиксация приоритетнее broadcast-позиции
        if let manual = session.manualPosition {
            latText = String(format: "%.6f", manual.latitude)
            lonText = String(format: "%.6f", manual.longitude)
            altText = manual.altitude.map { String($0) } ?? ""
        } else if let my = session.nodes[session.myNodeNum] {
            if let lat = my.latitude { latText = String(format: "%.6f", lat) }
            if let lon = my.longitude { lonText = String(format: "%.6f", lon) }
            if let alt = my.altitude { altText = String(alt) }
        }
        if let bt = session.bluetoothInfo {
            btModeRaw = bt.modeRaw
            fixedPinText = bt.fixedPin > 0 ? String(bt.fixedPin) : ""
        }
        if let lora = session.loraInfo {
            loraRegionRaw = lora.regionRaw
            modemPresetRaw = lora.modemPresetRaw
            hopLimitValue = Int(lora.hopLimit)
        }
    }
}
