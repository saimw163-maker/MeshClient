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

    /// Регионы LoRa (raw value из proto RegionCode)
    static let regionOptions: [(Int32, String)] = [
        (0, "Не задан"), (1, "США (US 915)"), (2, "Европа 433 (EU_433)"),
        (3, "Европа 868 (EU_868)"), (4, "Китай (CN 470)"), (5, "Япония (JP 920)"),
        (6, "ANZ (AU/NZ/BR)"), (7, "Корея (KR 920)"), (8, "Тайвань (TW 920)"),
        (9, "Россия (RU 868)"), (10, "Индия (IN 865)"), (11, "Новая Зеландия 865"),
        (12, "Таиланд (TH 920)"), (13, "2.4 ГГц (LORA_24)"),
        (14, "Украина 433 (UA_433)"), (15, "Украина 868 (UA_868)"),
        (16, "Малайзия 433 (MY_433)"), (17, "Малайзия 919 (MY_919)"),
        (18, "Сингапур 923 (SG_923)"), (19, "Филиппины 433 (PH_433)"),
        (20, "Филиппины 868 (PH_868)"), (21, "Филиппины 915 (PH_915)"),
        (22, "ANZ 433 (ANZ_433)"), (23, "Казахстан 433 (KZ_433)"),
        (24, "Казахстан 863 (KZ_863)"), (25, "Непал 865 (NP_865)"),
        (26, "Бразилия 902 (BR_902)"), (27, "ITU 1 / amateur 2m (ITU1_2M)"),
        (28, "ITU 2 / amateur 2m (ITU2_2M)"), (29, "Евросоюз 866 (EU_866)"),
        (30, "Евросоюз 874 (EU_874)"), (31, "Евросоюз 917 (EU_917)"),
        (32, "Евросоюз 868 narrow (EU_N_868)"), (33, "ITU 3 / amateur 2m (ITU3_2M)"),
        (34, "ITU 1 / amateur 70cm (ITU1_70CM)"), (35, "ITU 2 / amateur 70cm (ITU2_70CM)"),
    ]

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
        optionsWithFallback(regionOptions, current, prefix: "Регион")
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

            // Быстрые заготовки сообщений рации (CannedMessageModule):
            // список строк хранится на рации одной строкой через '|'
            Section("Быстрые сообщения") {
                if session.cannedMessagesBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Обновление с рации…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(cannedDraft.enumerated()), id: \.offset) { idx, msg in
                    HStack(spacing: 8) {
                        TextField("Сообщение \(idx + 1)", text: Binding(
                            get: { cannedDraft[idx] },
                            set: { cannedDraft[idx] = $0 }
                        ))
                        Button {
                            cannedDraft.remove(at: idx)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Удалить сообщение")
                    }
                }
                if cannedDraft.isEmpty && !session.cannedMessagesBusy {
                    Text(session.state != .connected
                         ? "Подключитесь к рации — список быстрых сообщений загрузится автоматически"
                         : session.cannedMessages.isEmpty
                             ? "Заготовки не заданы — рация отвечает на кнопки быстрого ответа без сообщений"
                             : "Пустой список сохранить нельзя: рация оставит текущий (прошивка игнорирует пустую строку)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Добавить") { cannedDraft.append("") }
                    Button("Обновить с рации") { session.refreshCannedMessages() }
                        .disabled(session.cannedMessagesBusy)
                    Button("Сохранить на рации") { saveCanned() }
                        .disabled(session.cannedMessagesBusy
                            || cannedDraftEmpty
                            || cannedJoinedLength > DeviceSettingsView.cannedLimit)
                }
                if cannedJoinedLength > DeviceSettingsView.cannedLimit {
                    Text(String(format: "Суммарная длина %d байт — больше лимита рации (%d байт). Сократите список.",
                                cannedJoinedLength, DeviceSettingsView.cannedLimit))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("Заготовки видны по кнопке «быстрый ответ» (⚡) в чатах и на экране рации (модуль CannedMessageModule).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Конфигурации модулей рации (ModuleConfig): чтение —
            // get_module_config_request, установка — set_module_config
            // (полная секция, copy-modify-send) с подтверждением ACK/NAK.
            // Прошивка после установки перезагружает рацию (~7 c) —
            // приложение переподключится автоматически
            Section("Телеметрия") {
                moduleSectionBody("Конфигурация телеметрии ещё не загружена — нажмите «Обновить с рации»",
                                  busy: session.moduleConfigBusy,
                                  loaded: telemetryDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.telemetry) },
                                  onSave: { saveTelemetry() }) {
                    TextField("Интервал метрик устройства, c (0 — не рассылать)", text: $telDeviceIntervalText)
                    TextField("Интервал метрик среды, c (0 — не рассылать)", text: $telEnvIntervalText)
                    TextField("Интервал качества воздуха, c (0 — не рассылать)", text: $telAirIntervalText)
                    TextField("Интервал метрик питания, c (0 — не рассылать)", text: $telPowerIntervalText)
                    TextField("Интервал метрик здоровья, c (0 — не рассылать)", text: $telHealthIntervalText)
                    Toggle("Сбор метрик среды", isOn: Binding(
                        get: { telemetryDraft?.environmentMeasurementEnabled ?? false },
                        set: { telemetryDraft?.environmentMeasurementEnabled = $0 }
                    ))
                    Toggle("Вещание метрик устройства в mesh", isOn: Binding(
                        get: { telemetryDraft?.deviceTelemetryEnabled ?? false },
                        set: { telemetryDraft?.deviceTelemetryEnabled = $0 }
                    ))
                    Toggle("Сбор метрик качества воздуха", isOn: Binding(
                        get: { telemetryDraft?.airQualityEnabled ?? false },
                        set: { telemetryDraft?.airQualityEnabled = $0 }
                    ))
                    Text("Интервалы — периодичность рассылки метрик в mesh-сеть; 0 — не рассылать (метрики всё равно доступны подключённому клиенту). После сохранения рация перезагрузится.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Соседи (Neighbor Info)") {
                moduleSectionBody("Конфигурация Neighbor Info ещё не загружена — нажмите «Обновить с рации»",
                                  busy: session.moduleConfigBusy,
                                  loaded: neighborDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.neighborInfo) },
                                  onSave: { saveNeighborInfo() }) {
                    Toggle("Вещать информацию о соседях", isOn: Binding(
                        get: { neighborDraft?.enabled ?? false },
                        set: { neighborDraft?.enabled = $0 }
                    ))
                    Toggle("Передать также по LoRa", isOn: Binding(
                        get: { neighborDraft?.transmitOverLora ?? false },
                        set: { neighborDraft?.transmitOverLora = $0 }
                    ))
                    TextField("Интервал обновления, c (минимум 14400 = 4 часа)", text: $neighborIntervalText)
                    if let interval = UInt32(neighborIntervalText.trimmingCharacters(in: .whitespaces)),
                       interval > 0, interval < 14400 {
                        Text("Меньше минимума (4 часа) — рация заменит значение на значение по умолчанию (6 часов)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text("Модуль периодически рассылает информацию о напрямую слышимых соседях (топология mesh). «По LoRa» — также в эфир (недоступно на каналах с ключом и именем по умолчанию).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Хранение и пересылка") {
                moduleSectionBody("Конфигурация Store & Forward ещё не загружена — нажмите «Обновить с рации»",
                                  busy: session.moduleConfigBusy,
                                  loaded: storeForwardDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.storeForward) },
                                  onSave: { saveStoreForward() }) {
                    Toggle("Включить модуль", isOn: Binding(
                        get: { storeForwardDraft?.enabled ?? false },
                        set: { storeForwardDraft?.enabled = $0 }
                    ))
                    Toggle("Отправлять heartbeat (сервер доступен)", isOn: Binding(
                        get: { storeForwardDraft?.heartbeat ?? false },
                        set: { storeForwardDraft?.heartbeat = $0 }
                    ))
                    Toggle("Режим сервера (хранить и пересылать по запросу)", isOn: Binding(
                        get: { storeForwardDraft?.isServer ?? false },
                        set: { storeForwardDraft?.isServer = $0 }
                    ))
                    TextField("Число записей (0 — 3/4 свободной памяти)", text: $sfRecordsText)
                    TextField("Записей на выдачу (0 — 25)", text: $sfHistoryMaxText)
                    TextField("Окно выдачи, минут (0 — 240)", text: $sfHistoryWindowText)
                    Text("Рация-сервер хранит входящие сообщения и пересылает их по запросу. Режим сервера требует устройства с PSRAM.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Внешнее уведомление") {
                moduleSectionBody("Конфигурация внешнего уведомления ещё не загружена — нажмите «Обновить с рации»",
                                  busy: session.moduleConfigBusy,
                                  loaded: extNotifDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.externalNotification) },
                                  onSave: { saveExternalNotification() }) {
                    Toggle("Включить внешнее уведомление", isOn: Binding(
                        get: { extNotifDraft?.enabled ?? false },
                        set: { extNotifDraft?.enabled = $0 }
                    ))
                    Toggle("Использовать PWM-зуммер", isOn: Binding(
                        get: { extNotifDraft?.usePwm ?? false },
                        set: { extNotifDraft?.usePwm = $0 }
                    ))
                    Toggle("Оповещать о входящих сообщениях", isOn: Binding(
                        get: { extNotifDraft?.alertMessage ?? false },
                        set: { extNotifDraft?.alertMessage = $0 }
                    ))
                    Toggle("Оповещать о символе bell", isOn: Binding(
                        get: { extNotifDraft?.alertBell ?? false },
                        set: { extNotifDraft?.alertBell = $0 }
                    ))
                    TextField("Длительность импульса, мс (по умолчанию 1000)", text: $enOutputMsText)
                    TextField("Длительность оповещения, c (0 — без повтора)", text: $enNagTimeoutText)
                    Text("Управление выводами buzzer/вибро/звонка на плате рации (GPIO или PWM-зуммер). «Символ bell» — ASCII-символ в начале сообщения (например, от кнопок быстрых сообщений).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Позиционные биены") {
                moduleSectionBody("Позиционные настройки ещё не загружены — нажмите «Обновить с рации»",
                                  busy: session.moduleConfigBusy,
                                  loaded: positionDraft != nil,
                                  onRefresh: { session.refreshModuleConfig(.position) },
                                  onSave: { savePositionBroadcast() }) {
                    TextField("Интервал позиционных биенов, c", text: $posBroadcastSecsText)
                    Toggle("Умное вещание (по движению/дистанции)", isOn: Binding(
                        get: { positionDraft?.positionBroadcastSmartEnabled ?? false },
                        set: { positionDraft?.positionBroadcastSmartEnabled = $0 }
                    ))
                    TextField("Минимальный интервал умного вещания, c", text: $posSmartMinIntervalText)
                    Text("Интервал, с которым рация автоматически рассылает свою позицию в mesh. «Умное вещание» пропускает биены при отсутствии движения/изменения позиции. После сохранения рация перезагрузится.")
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
                Text("Обновление с рации…")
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
            Button("Обновить с рации", action: onRefresh)
                .disabled(busy)
            Button("Сохранить на рации", action: onSave)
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
            moduleError = "Интервалы телеметрии: целое число секунд"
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
            moduleError = "Интервал обновления: целое число секунд"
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
            moduleError = "Store & Forward: целое число"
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
            moduleError = "Внешнее уведомление: целое число"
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
            moduleError = "Позиционные биены: целое число секунд"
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
