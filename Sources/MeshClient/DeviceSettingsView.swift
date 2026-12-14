import SwiftUI
import MeshClientCore
import MeshtasticProto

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

    private func prefill() {
        if let my = session.nodes[session.myNodeNum] {
            longName = my.longName
            shortName = my.shortName
        }
        if let bt = session.bluetoothConfig {
            btModeRaw = Int32(bt.mode.rawValue)
            fixedPinText = bt.fixedPin > 0 ? String(bt.fixedPin) : ""
        }
        if let lora = session.loraConfig {
            loraRegionRaw = Int32(lora.region.rawValue)
            modemPresetRaw = Int32(lora.modemPreset.rawValue)
            hopLimitValue = Int(lora.hopLimit)
        }
    }
}
