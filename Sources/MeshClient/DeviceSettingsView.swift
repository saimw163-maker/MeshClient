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
    // Быстрые сообщения (CannedMessageModule): черновик списка — правки
    // пользователя до нажатия «Сохранить на рации»
    @State private var cannedDraft: [String] = []
    // Конфигурации модулей (ModuleConfig/PositionConfig): черновики —
    // инициализируются из кэшей сессии; числовые поля — текстом (парсинг
    // при сохранении, как у координат). PositionConfig обычно уже загружен
    // из config-дампа при подключении
    @State private var telemetryDraft: ModuleTelemetryConfig?
    @State private var telDeviceIntervalText = ""
    @State private var telEnvIntervalText = ""
    @State private var telAirIntervalText = ""
    @State private var telPowerIntervalText = ""
    @State private var telHealthIntervalText = ""
    @State private var neighborDraft: ModuleNeighborInfoConfig?
    @State private var neighborIntervalText = ""
    @State private var storeForwardDraft: ModuleStoreForwardConfig?
    @State private var sfRecordsText = ""
    @State private var sfHistoryMaxText = ""
    @State private var sfHistoryWindowText = ""
    @State private var extNotifDraft: ModuleExternalNotificationConfig?
    @State private var enOutputMsText = ""
    @State private var enNagTimeoutText = ""
    @State private var positionDraft: RadioPositionConfig?
    @State private var posBroadcastSecsText = ""
    @State private var posSmartMinIntervalText = ""
    @State private var moduleError: String?

    /// Регионы LoRa (raw value из proto RegionCode). Вычисляемое (не
    /// static let): названия локализованы и пересчитываются при смене языка
    static var regionOptions: [(Int32, String)] {
        [
            (0, L("device_settings_region_unset")), (1, L("device_settings_region_us")),
            (2, L("device_settings_region_eu433")), (3, L("device_settings_region_eu868")),
            (4, L("device_settings_region_cn")), (5, L("device_settings_region_jp")),
            (6, L("device_settings_region_anz")), (7, L("device_settings_region_kr")),
            (8, L("device_settings_region_tw")), (9, L("device_settings_region_ru")),
            (10, L("device_settings_region_in")), (11, L("device_settings_region_nz")),
            (12, L("device_settings_region_th")), (13, L("device_settings_region_24ghz")),
            (14, L("device_settings_region_ua433")), (15, L("device_settings_region_ua868")),
            (16, L("device_settings_region_my433")), (17, L("device_settings_region_my919")),
            (18, L("device_settings_region_sg")), (19, L("device_settings_region_ph433")),
            (20, L("device_settings_region_ph868")), (21, L("device_settings_region_ph915")),
            (22, L("device_settings_region_anz433")), (23, L("device_settings_region_kz433")),
            (24, L("device_settings_region_kz863")), (25, L("device_settings_region_np")),
            (26, L("device_settings_region_br")), (27, L("device_settings_region_itu1_2m")),
            (28, L("device_settings_region_itu2_2m")), (29, L("device_settings_region_eu866")),
            (30, L("device_settings_region_eu874")), (31, L("device_settings_region_eu917")),
            (32, L("device_settings_region_eu868n")), (33, L("device_settings_region_itu3_2m")),
            (34, L("device_settings_region_itu1_70cm")), (35, L("device_settings_region_itu2_70cm")),
        ]
    }

    /// Modem-пресеты (raw value из proto ModemPreset)
    static let presetOptions: [(Int32, String)] = [
        (0, "LongFast"), (1, "LongSlow"), (2, "VeryLongSlow"), (3, "MediumSlow"),
        (4, "MediumFast"), (5, "ShortSlow"), (6, "ShortFast"), (7, "LongModerate"),
        (8, "ShortTurbo"), (9, "LongTurbo"), (10, "LiteFast"), (11, "LiteSlow"),
        (12, "NarrowFast"), (13, "NarrowSlow"),
        (14, "TinyFast"), (15, "TinySlow"), (16, "MediumTurbo"),
    ]

    /// Подстановка неизвестного значения в список опций: новая прошивка
    /// может репортить регион/preset, отсутствующего в статическом списке —
    /// пикер не должен быть пустым, а текущее значение — теряться при сохранении
    static func regionOptionsWithCurrent(_ current: Int32) -> [(Int32, String)] {
        optionsWithFallback(regionOptions, current, prefix: L("device_settings_region"))
    }

    static func presetOptionsWithCurrent(_ current: Int32) -> [(Int32, String)] {
        optionsWithFallback(presetOptions, current, prefix: "Preset")
    }

    private static func optionsWithFallback(_ options: [(Int32, String)],
                                            _ current: Int32,
                                            prefix: String) -> [(Int32, String)] {
        options.contains(where: { $0.0 == current })
            ? options
            : options + [(current, "\(prefix) \(current)")]
    }

    private var longNameInvalid: Bool {
        longName.trimmingCharacters(in: .whitespaces).count > 40
    }
    private var shortNameInvalid: Bool {
        shortName.trimmingCharacters(in: .whitespaces).count > 4
    }
    private var fixedPinInvalid: Bool {
        btModeRaw == 1 && UInt32(fixedPinText.trimmingCharacters(in: .whitespaces)) == nil
    }

    /// Лимит admin-поля рации для строки быстрых сообщений: прошивка хранит
    /// char[201] — 200 БАЙТ + NUL; лимит считается в БАЙТАХ (ревью P1.2:
    /// символьный лимит не защищает от обрезки UTF-8 посередине)
    static let cannedLimit = 200

    /// Суммарная длина черновика в БАЙТАХ (объединённая строка с '|' —
    /// ровно то, что уходит на рацию)
    private var cannedJoinedLength: Int {
        cannedDraft.joined(separator: "|").utf8.count
    }

    /// Черновик пуст после тримма (сохранять нечего)
    private var cannedDraftEmpty: Bool {
        cannedDraft.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .allSatisfy(\.isEmpty)
    }

    var body: some View {
        Form {
            Section(L("device_settings_node_name")) {
                TextField(L("device_settings_long_name"), text: $longName)
                TextField(L("device_settings_short_name"), text: $shortName)
                if longNameInvalid || shortNameInvalid {
                    Text(L("device_settings_name_too_long"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button(L("device_settings_save_name")) { saveOwner() }
                    .disabled(longName.trimmingCharacters(in: .whitespaces).isEmpty
                              || longNameInvalid || shortNameInvalid)
            }

            // Быстрые заготовки сообщений рации (CannedMessageModule):
            // список строк хранится на рации одной строкой через '|'
            Section(L("canned_title")) {
                if session.cannedMessagesBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L("device_settings_refreshing"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(cannedDraft.enumerated()), id: \.offset) { idx, msg in
                    HStack(spacing: 8) {
                        TextField(L("canned_row_placeholder", idx + 1), text: Binding(
                            get: { cannedDraft[idx] },
                            set: { cannedDraft[idx] = $0 }
                        ))
                        Button {
                            cannedDraft.remove(at: idx)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help(L("canned_remove_help"))
                    }
                }
                if cannedDraft.isEmpty && !session.cannedMessagesBusy {
                    Text(session.state != .connected
                         ? L("canned_empty_disconnected")
                         : session.cannedMessages.isEmpty
                             ? L("canned_empty_none")
                             : L("canned_empty_unsavable"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button(L("common_add")) { cannedDraft.append("") }
                    Button(L("device_settings_refresh_radio")) { session.refreshCannedMessages() }
                        .disabled(session.cannedMessagesBusy)
                    Button(L("device_settings_save_radio")) { saveCanned() }
                        .disabled(session.cannedMessagesBusy
                            || cannedDraftEmpty
                            || cannedJoinedLength > DeviceSettingsView.cannedLimit)
                }
                if cannedJoinedLength > DeviceSettingsView.cannedLimit {
                    Text(L("canned_limit_exceeded", cannedJoinedLength, DeviceSettingsView.cannedLimit))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text(L("canned_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Конфигурации модулей рации (ModuleConfig): чтение —
            // get_module_config_request, установка — set_module_config
            // (полная секция, copy-modify-send) с подтверждением ACK/NAK.
            // Прошивка после установки перезагружает рацию (~7 c) —
            // приложение переподключится автоматически
            Section(L("node_card_telemetry_label")) {
                moduleSectionBody(L("device_settings_telemetry_not_loaded"),
                                  busy: session.moduleConfigBusy,
                                  loaded: telemetryDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.telemetry) },
                                  onSave: { saveTelemetry() }) {
                    TextField(L("device_settings_tel_device_interval"), text: $telDeviceIntervalText)
                    TextField(L("device_settings_tel_env_interval"), text: $telEnvIntervalText)
                    TextField(L("device_settings_tel_air_interval"), text: $telAirIntervalText)
                    TextField(L("device_settings_tel_power_interval"), text: $telPowerIntervalText)
                    TextField(L("device_settings_tel_health_interval"), text: $telHealthIntervalText)
                    Toggle(L("device_settings_tel_env_measure"), isOn: Binding(
                        get: { telemetryDraft?.environmentMeasurementEnabled ?? false },
                        set: { telemetryDraft?.environmentMeasurementEnabled = $0 }
                    ))
                    Toggle(L("device_settings_tel_device_broadcast"), isOn: Binding(
                        get: { telemetryDraft?.deviceTelemetryEnabled ?? false },
                        set: { telemetryDraft?.deviceTelemetryEnabled = $0 }
                    ))
                    Toggle(L("device_settings_tel_air_collect"), isOn: Binding(
                        get: { telemetryDraft?.airQualityEnabled ?? false },
                        set: { telemetryDraft?.airQualityEnabled = $0 }
                    ))
                    Text(L("device_settings_tel_caption"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(L("device_settings_neighbor_title")) {
                moduleSectionBody(L("device_settings_neighbor_not_loaded"),
                                  busy: session.moduleConfigBusy,
                                  loaded: neighborDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.neighborInfo) },
                                  onSave: { saveNeighborInfo() }) {
                    Toggle(L("device_settings_neighbor_broadcast"), isOn: Binding(
                        get: { neighborDraft?.enabled ?? false },
                        set: { neighborDraft?.enabled = $0 }
                    ))
                    Toggle(L("device_settings_neighbor_over_lora"), isOn: Binding(
                        get: { neighborDraft?.transmitOverLora ?? false },
                        set: { neighborDraft?.transmitOverLora = $0 }
                    ))
                    TextField(L("device_settings_neighbor_interval"), text: $neighborIntervalText)
                    if let interval = UInt32(neighborIntervalText.trimmingCharacters(in: .whitespaces)),
                       interval > 0, interval < 14400 {
                        Text(L("device_settings_neighbor_interval_warning"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text(L("device_settings_neighbor_caption"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(L("device_settings_sf_title")) {
                moduleSectionBody(L("device_settings_sf_not_loaded"),
                                  busy: session.moduleConfigBusy,
                                  loaded: storeForwardDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.storeForward) },
                                  onSave: { saveStoreForward() }) {
                    Toggle(L("device_settings_sf_enable"), isOn: Binding(
                        get: { storeForwardDraft?.enabled ?? false },
                        set: { storeForwardDraft?.enabled = $0 }
                    ))
                    Toggle(L("device_settings_sf_heartbeat"), isOn: Binding(
                        get: { storeForwardDraft?.heartbeat ?? false },
                        set: { storeForwardDraft?.heartbeat = $0 }
                    ))
                    Toggle(L("device_settings_sf_server_mode"), isOn: Binding(
                        get: { storeForwardDraft?.isServer ?? false },
                        set: { storeForwardDraft?.isServer = $0 }
                    ))
                    TextField(L("device_settings_sf_records"), text: $sfRecordsText)
                    TextField(L("device_settings_sf_history_max"), text: $sfHistoryMaxText)
                    TextField(L("device_settings_sf_history_window"), text: $sfHistoryWindowText)
                    Text(L("device_settings_sf_caption"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(L("device_settings_extnotif_title")) {
                moduleSectionBody(L("device_settings_extnotif_not_loaded"),
                                  busy: session.moduleConfigBusy,
                                  loaded: extNotifDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.externalNotification) },
                                  onSave: { saveExternalNotification() }) {
                    Toggle(L("device_settings_extnotif_enable"), isOn: Binding(
                        get: { extNotifDraft?.enabled ?? false },
                        set: { extNotifDraft?.enabled = $0 }
                    ))
                    Toggle(L("device_settings_extnotif_pwm"), isOn: Binding(
                        get: { extNotifDraft?.usePwm ?? false },
                        set: { extNotifDraft?.usePwm = $0 }
                    ))
                    Toggle(L("device_settings_extnotif_alert_message"), isOn: Binding(
                        get: { extNotifDraft?.alertMessage ?? false },
                        set: { extNotifDraft?.alertMessage = $0 }
                    ))
                    Toggle(L("device_settings_extnotif_alert_bell"), isOn: Binding(
                        get: { extNotifDraft?.alertBell ?? false },
                        set: { extNotifDraft?.alertBell = $0 }
                    ))
                    TextField(L("device_settings_extnotif_output_ms"), text: $enOutputMsText)
                    TextField(L("device_settings_extnotif_nag_timeout"), text: $enNagTimeoutText)
                    Text(L("device_settings_extnotif_caption"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(L("position_beacons_title")) {
                moduleSectionBody(L("device_settings_position_not_loaded"),
                                  busy: session.moduleConfigBusy,
                                  loaded: positionDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.position) },
                                  onSave: { savePositionBroadcast() }) {
                    TextField(L("position_beacon_interval"), text: $posBroadcastSecsText)
                    Toggle(L("position_smart_broadcast"), isOn: Binding(
                        get: { positionDraft?.positionBroadcastSmartEnabled ?? false },
                        set: { positionDraft?.positionBroadcastSmartEnabled = $0 }
                    ))
                    TextField(L("position_smart_min_interval"), text: $posSmartMinIntervalText)
                    Text(L("position_beacons_caption"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let moduleError {
                Section {
                    Text(moduleError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Bluetooth") {
                Picker(L("device_settings_bt_mode"), selection: $btModeRaw) {
                    Text(L("device_settings_bt_mode_random")).tag(Int32(0))
                    Text(L("device_settings_bt_mode_fixed")).tag(Int32(1))
                    Text(L("device_settings_bt_mode_open")).tag(Int32(2))
                }
                if btModeRaw == 1 {
                    TextField(L("device_settings_bt_pin_placeholder"), text: $fixedPinText)
                }
                if btModeRaw == 2 {
                    Label(L("device_settings_bt_open_warning"),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button(L("device_settings_save_bt")) { saveBluetooth() }
                    .disabled(fixedPinInvalid)
            }

            Section(L("device_settings_position_title")) {
                if let manual = session.manualPosition {
                    Label(L("position_fixed_manual", manual.latitude, manual.longitude),
                          systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if session.manualPosition == nil, session.state != .connected {
                    // Раньше «Сохранить координаты» без подключения молча
                    // проигрывало (ошибка жила в панели устройства) — явно
                    // предупреждаем здесь
                    Text(L("position_no_connection"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField(L("position_lat_placeholder"), text: $latText)
                TextField(L("position_lon_placeholder"), text: $lonText)
                TextField(L("position_alt_placeholder"), text: $altText)
                if let posError {
                    Text(posError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Button(L("position_save")) { savePosition() }
                        .disabled(parseCoord(latText) == nil || parseCoord(lonText) == nil)
                    Button(L("position_reset")) {
                        session.removeFixedPosition()
                        latText = ""
                        lonText = ""
                        altText = ""
                    }
                    .disabled(session.positionFixed != true
                              && session.manualPosition == nil)
                }
                Text(session.positionFixed == true || session.manualPosition != nil
                     ? L("position_fixed_caption")
                     : L("position_unset_caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("LoRa") {
                Picker(L("device_settings_region"), selection: $loraRegionRaw) {
                    ForEach(DeviceSettingsView.regionOptionsWithCurrent(loraRegionRaw), id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                Picker("Modem preset", selection: $modemPresetRaw) {
                    ForEach(DeviceSettingsView.presetOptionsWithCurrent(modemPresetRaw), id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                Stepper("Hop limit: \(hopLimitValue)", value: $hopLimitValue, in: 0...7)
                Text(L("device_settings_lora_caption"))
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button(L("device_settings_save_lora")) { saveLoRa() }
            }

            Section {
                Button(L("common_close")) { dismiss() }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(L("device_settings_nav_title"))
        .frame(minWidth: 540, minHeight: 640)
        .onAppear(perform: prefill)
        .onChange(of: session.state) { _, newState in
            // Авто-подключение могло завершиться уже ПОСЛЕ открытия экрана
            // настроек — тогда prefill() пропускал запрос (state != .connected)
            // и список не загружался до ручного «Обновить с рации». Запросим
            // список, как только подключение появится (паритет с Android).
            if newState == .connected, session.myNodeNum != 0,
               session.cannedMessages.isEmpty, !session.cannedMessagesBusy {
                session.refreshCannedMessages()
            }
        }
        .onChange(of: session.myNodeNum) { _, _ in
            // myNodeNum приходит ПОСЛЕ перехода в .connected (событие my_info
            // в потоке конфигурации), а refreshCannedMessages требует его != 0 —
            // повторяем попытку и на этом изменении (паритет с Android).
            if session.state == .connected, session.myNodeNum != 0,
               session.cannedMessages.isEmpty, !session.cannedMessagesBusy {
                session.refreshCannedMessages()
            }
        }
        .onChange(of: session.cannedMessages) { loaded in
            // Синхронизация черновика с сессией: загрузка с рации (get) или
            // подтверждение сохранения (ACK) — список приходит из сессии
            cannedDraft = loaded
        }
        // Изоляция секций (ревью P1.5): onChange каждого конфига синхронизирует
        // ТОЛЬКО черновик своей секции — иначе ACK-рефреш одной секции (через
        // ~3 с после сохранения) затирал бы правки, начатые в других секциях.
        // Полный syncModuleDrafts() остаётся для prefill при открытии.
        .onChange(of: session.telemetryConfig) { _ in syncTelemetryDraft() }
        .onChange(of: session.neighborInfoConfig) { _ in syncNeighborInfoDraft() }
        .onChange(of: session.storeForwardConfig) { _ in syncStoreForwardDraft() }
        .onChange(of: session.externalNotificationConfig) { _ in syncExtNotifDraft() }
        .onChange(of: session.positionConfig) { _ in syncPositionDraft() }
    }

    /// Общий скелет секции конфига модуля: индикатор загрузки, поля,
    /// кнопки «Обновить с рации» / «Сохранить на рации» (паритет с секцией
    /// «Быстрые сообщения»). loaded=false и не busy — плейсхолдер-подсказка
    @ViewBuilder
    private func moduleSectionBody<Content: View>(
        _ emptyPlaceholder: String,
        busy: Bool,
        loaded: Bool,
        onRefresh: @escaping () -> Void,
        onSave: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if busy {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(L("device_settings_refreshing"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if loaded {
            content()
        } else {
            Text(emptyPlaceholder)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        HStack {
            Button(L("device_settings_refresh_radio"), action: onRefresh)
                .disabled(busy)
            Button(L("device_settings_save_radio"), action: onSave)
                .disabled(busy || !loaded)
        }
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

    /// Сохранение быстрых сообщений: пустые строки отбрасываются, сессия
    /// отправляет AdminMessage{set_canned_...} и ждёт ACK/NAK (статус —
    /// в statusText сессии; синхронизация черновика — через onChange)
    private func saveCanned() {
        let msgs = cannedDraft
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        session.setCannedMessages(msgs)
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
            posError = L("position_lat_error")
            return
        }
        guard let lon = parseCoord(lonText), lon >= -180, lon <= 180 else {
            posError = L("position_lon_error")
            return
        }
        var alt: Int32?
        let altTrimmed = altText.trimmingCharacters(in: .whitespaces)
        if !altTrimmed.isEmpty {
            guard let parsed = Int32(altTrimmed) else {
                posError = L("position_alt_error")
                return
            }
            alt = parsed
        }
        session.setFixedPosition(latitude: lat, longitude: lon, altitude: alt)
    }

    /// Числовое поле конфига модуля: пустая строка → 0 (proto3 default);
    /// непустая — должна быть UInt32, иначе nil (сохранение блокируется,
    /// ошибка показывается в moduleError)
    private func parseModuleUInt(_ text: String) -> UInt32? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 0 }
        return UInt32(trimmed)
    }

    /// Синхронизация черновиков конфигов модулей с сессией: текстовые поля
    /// заполняются из кэшей, тумблеры читают черновик напрямую (при загрузке
    /// с рации или после подтверждения сохранения — как у cannedDraft)
    /// Синхронизация ВСЕХ черновиков из кэшей сессии (prefill при открытии
    /// окна). Для onChange секций — только sync*Draft() своей секции (P1.5).
    private func syncModuleDrafts() {
        syncTelemetryDraft()
        syncNeighborInfoDraft()
        syncStoreForwardDraft()
        syncExtNotifDraft()
        syncPositionDraft()
    }

    private func syncTelemetryDraft() {
        if let t = session.telemetryConfig {
            telemetryDraft = t
            telDeviceIntervalText = String(t.deviceUpdateInterval)
            telEnvIntervalText = String(t.environmentUpdateInterval)
            telAirIntervalText = String(t.airQualityInterval)
            telPowerIntervalText = String(t.powerUpdateInterval)
            telHealthIntervalText = String(t.healthUpdateInterval)
        }
    }

    private func syncNeighborInfoDraft() {
        if let n = session.neighborInfoConfig {
            neighborDraft = n
            neighborIntervalText = String(n.updateInterval)
        }
    }

    private func syncStoreForwardDraft() {
        if let s = session.storeForwardConfig {
            storeForwardDraft = s
            sfRecordsText = String(s.records)
            sfHistoryMaxText = String(s.historyReturnMax)
            sfHistoryWindowText = String(s.historyReturnWindow)
        }
    }

    private func syncExtNotifDraft() {
        if let e = session.externalNotificationConfig {
            extNotifDraft = e
            enOutputMsText = String(e.outputMs)
            enNagTimeoutText = String(e.nagTimeout)
        }
    }

    private func syncPositionDraft() {
        if let p = session.positionConfig {
            positionDraft = p
            posBroadcastSecsText = String(p.positionBroadcastSecs)
            posSmartMinIntervalText = String(p.broadcastSmartMinimumIntervalSecs)
        }
    }

    /// Сохранение конфига телеметрии: полная секция (черновик = кэш + правки
    /// полей) → session.setTelemetryConfig → ACK/NAK (статус — в statusText
    /// сессии; рация перезагрузится ~7 c после ACK)
    private func saveTelemetry() {
        moduleError = nil
        guard var draft = telemetryDraft else { return }
        guard let dev = parseModuleUInt(telDeviceIntervalText),
              let env = parseModuleUInt(telEnvIntervalText),
              let air = parseModuleUInt(telAirIntervalText),
              let pow = parseModuleUInt(telPowerIntervalText),
               let health = parseModuleUInt(telHealthIntervalText) else {
            moduleError = L("device_settings_tel_error")
            return
        }
        draft.deviceUpdateInterval = dev
        draft.environmentUpdateInterval = env
        draft.airQualityInterval = air
        draft.powerUpdateInterval = pow
        draft.healthUpdateInterval = health
        session.setTelemetryConfig(draft)
    }

    private func saveNeighborInfo() {
        moduleError = nil
        guard var draft = neighborDraft else { return }
        guard let interval = parseModuleUInt(neighborIntervalText) else {
            moduleError = L("device_settings_neighbor_error")
            return
        }
        draft.updateInterval = interval
        session.setNeighborInfoConfig(draft)
    }

    private func saveStoreForward() {
        moduleError = nil
        guard var draft = storeForwardDraft else { return }
        guard let records = parseModuleUInt(sfRecordsText),
              let histMax = parseModuleUInt(sfHistoryMaxText),
               let histWin = parseModuleUInt(sfHistoryWindowText) else {
            moduleError = L("device_settings_sf_error")
            return
        }
        draft.records = records
        draft.historyReturnMax = histMax
        draft.historyReturnWindow = histWin
        session.setStoreForwardConfig(draft)
    }

    private func saveExternalNotification() {
        moduleError = nil
        guard var draft = extNotifDraft else { return }
        guard let outputMs = parseModuleUInt(enOutputMsText),
               let nag = parseModuleUInt(enNagTimeoutText) else {
            moduleError = L("device_settings_extnotif_error")
            return
        }
        draft.outputMs = outputMs
        draft.nagTimeout = nag
        session.setExternalNotificationConfig(draft)
    }

    private func savePositionBroadcast() {
        moduleError = nil
        guard var draft = positionDraft else { return }
        guard let secs = parseModuleUInt(posBroadcastSecsText),
               let smartMin = parseModuleUInt(posSmartMinIntervalText) else {
            moduleError = L("device_settings_position_error")
            return
        }
        draft.positionBroadcastSecs = secs
        draft.broadcastSmartMinimumIntervalSecs = smartMin
        session.setPositionConfig(draft)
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
        // Быстрые сообщения: черновик из кэша сессии; если кэш пуст —
        // запрашиваем список с рации при открытии экрана настроек.
        // myNodeNum != 0: до прихода my_info refreshCannedMessages выставит
        // ложный lastError «Рация не подключена» (соединение есть, номер ноды
        // ещё не пришёл) — Android-аналог гейтит (ревью 0.11.0, finding 11).
        cannedDraft = session.cannedMessages
        if session.cannedMessages.isEmpty, !session.cannedMessagesBusy,
           session.state == .connected, session.myNodeNum != 0 {
            session.refreshCannedMessages()
        }
        // Конфиги модулей: черновики из кэшей сессии (positionConfig обычно
        // уже загружен из config-дампа; остальные — по кнопке «Обновить»)
        syncModuleDrafts()
    }
}
