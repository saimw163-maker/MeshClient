import SwiftUI
import MeshClientCore

/// Режим открытия редактора канала
enum ChannelEditorMode: Equatable {
    case edit(ChannelInfo)
    case create
}

/// Редактор канала: имя, PSK (base64/hex), роль.
/// Сохранение — AdminMessage{set_channel} на локальную рацию.
struct ChannelEditorView: View {
    @EnvironmentObject var session: MeshSession
    @Environment(\.dismiss) private var dismiss
    let mode: ChannelEditorMode

    @State private var name = ""
    @State private var pskText = ""
    /// PSK маскирован по умолчанию (ROADMAP 1.5): ключ не виден на экране
    /// (защита от подглядывания); «глаз» — разовый показ для проверки/копирования.
    @State private var showPSK = false
    @State private var role: ChannelRole = .secondary
    @State private var errorMsg: String?
    @State private var warningMsg: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)

            Form {
                TextField("Имя канала", text: $name)
                HStack {
                    Group {
                        if showPSK {
                            TextField("PSK (base64 или hex)", text: $pskText)
                        } else {
                            SecureField("PSK (base64 или hex)", text: $pskText)
                        }
                    }
                    .font(.body.monospaced())
                    Button {
                        showPSK.toggle()
                    } label: {
                        Image(systemName: showPSK ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showPSK ? "Скрыть PSK" : "Показать PSK")
                }

                // PSK-аудит (0.13.0 §1): предупреждение о публичном/слабом
                // ключе — порт Android Screens.kt (диалог канала)
                if let auditWarning = pskAuditWarning {
                    Text("⚠️ \(auditWarning)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Picker("Роль", selection: $role) {
                    ForEach(ChannelRole.allCases) { r in
                        Text(r.label).tag(r)
                    }
                }
                .disabled(mode == .create)

                if let warningMsg {
                    Text(warningMsg)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let errorMsg {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Text(hintText)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 420, minHeight: 300)
        .onAppear(perform: prefill)
    }

    private var title: String {
        switch mode {
        case .edit(let info): return "Канал \(info.index): \(info.name)"
        case .create: return "Новый канал"
        }
    }

    private var hintText: String {
        switch mode {
        case .edit(let info):
            return "Ключ: \(info.keyKindText). PSK можно скопировать из приложения Meshtastic с другого устройства сети — он должен совпадать у всех участников канала."
        case .create:
            return "Новый канал будет secondary на первом свободном индексе. Укажите тот же PSK, что у канала вашей сети (например, LongFast), чтобы сообщения доходили до других нод."
        }
    }

    /// Live-аудит PSK (0.13.0 §1): режим редактирования — сохранённый ключ
    /// канала; режим создания — разбор текущего ввода (nil — ввод пуст или
    /// не декодируется: аудит молчит). Порт Android Screens.kt.
    private var pskAuditWarning: String? {
        switch mode {
        case .edit(let info):
            // pskWarning учитывает pskKnown: канал из БД (без PSK, 0.13.1)
            // не даёт ложного «без шифрования»
            return info.pskWarning
        case .create:
            let trimmed = pskText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            guard let decoded = Self.decodePSK(trimmed) else { return nil }
            return PskAudit.warning(decoded)
        }
    }

    /// Декодирование PSK (base64/hex, приоритет стандартного размера
    /// 16/32/1 байт) — общий для save() и live-аудита. nil — ошибка
    /// декодирования; пустой ввод — nil (аудит молчит, save не трогает ключ).
    private static func decodePSK(_ input: String) -> Data? {
        let pskInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if pskInput.isEmpty { return nil }
        // Приоритет — интерпретация стандартного размера (16/32/1 байт).
        // Hex-строка (32/64 символа) валидна и как base64 (даёт 24/48
        // байт), поэтому наивный «base64 первым» сохранял hex-ключ
        // неверной длины. Base64 — канонический формат (prefill его),
        // но стандартный размер важнее: сначала base64→стандартный,
        // затем hex→стандартный, затем «как есть» с предупреждением.
        let asBase64 = Data(base64Encoded: pskInput)
        let asHex = Self.dataFromHex(pskInput)
        func isStandardSize(_ d: Data?) -> Bool {
            guard let d else { return false }
            return d.count == 16 || d.count == 32 || d.count == 1
        }
        if let decoded = asBase64, isStandardSize(decoded) { return decoded }
        if let decoded = asHex, isStandardSize(decoded) { return decoded }
        if let decoded = asBase64 { return decoded }
        if let decoded = asHex { return decoded }
        return nil
    }

    private func prefill() {
        if case .edit(let info) = mode {
            name = info.name.hasPrefix("channel ") ? "" : info.name
            if !info.psk.isEmpty {
                pskText = info.psk.base64EncodedString()
            }
            role = ChannelRole(rawValue: info.roleRaw) ?? .secondary
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        let pskInput = pskText.trimmingCharacters(in: .whitespacesAndNewlines)
        var psk = Data()
        if !pskInput.isEmpty {
            // Приоритет — интерпретация стандартного размера (16/32/1 байт):
            // hex-строка валидна и как base64 (даёт неверную длину), поэтому
            // base64→стандартный, затем hex→стандартный, затем «как есть».
            // Общий декодер — live-аудит ниже (0.13.0 §1).
            guard let decoded = Self.decodePSK(pskInput) else {
                errorMsg = "Не удалось декодировать PSK — ожидается base64 или hex"
                return
            }
            psk = decoded
            if psk.count != 16 && psk.count != 32 && psk.count != 1 {
                warningMsg = "Нестандартный размер ключа (\(psk.count) байт) — сохранено, но проверьте ключ"
            }
        }

        switch mode {
        case .edit(let info):
            session.setChannel(index: info.index, name: trimmedName, psk: psk, role: role)
        case .create:
            session.createChannel(name: trimmedName, psk: psk)
        }
        dismiss()
    }

    /// Hex-строка → Data (с необязательным префиксом 0x)
    private static func dataFromHex(_ string: String) -> Data? {
        var hex = string.hasPrefix("0x") || string.hasPrefix("0X") ? String(string.dropFirst(2)) : string
        if hex.hasPrefix(" ") { hex = String(hex.drop(while: { $0 == " " })) }
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
