import Foundation

/// Локализация UI (0.16.0 §3; дизайн — `docs/analysis/12-localization-design-0.16.0.md`).
///
/// Чистый Swift (без платформенных зависимостей — годится и для тестов):
/// таблица ключ → (ru, en) + выбор языка. Скоуп v1: статические UI-строки
/// (app-слой); статусы/ошибки сессии и уведомления — фаза 2 (follow-up:
/// Android-стороне нужен инжектируемый string-resolver, паритет важнее
/// половинчатой полноты).
///
/// Схема ключей: `<area>_<item>` (common_, chat_, settings_, …); имена ключей
/// совпадают с Android-ресурсами (конвенция паритета). Формат с аргументами —
/// printf-стиль (`%@`, `%d`, `%lld`) — `String(format:)`.
public enum L10n {
    /// Выбор языка (Настройки → Язык): системный по умолчанию или принудительный.
    public enum Preference: String, CaseIterable {
        case system, ru, en
    }

    private static let prefsKey = "appLanguage"

    public static var preference: Preference {
        get { Preference(rawValue: UserDefaults.standard.string(forKey: prefsKey) ?? "") ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: prefsKey) }
    }

    /// Разрешённый язык: "ru"/"en". system → первичный язык устройства
    /// (en→en; ru и прочие→ru — ru дефолт продукта, текущее поведение
    /// сохранено).
    public static var language: String {
        switch preference {
        case .ru: return "ru"
        case .en: return "en"
        case .system:
            let primary = (Locale.preferredLanguages.first ?? "ru").lowercased()
            return primary.hasPrefix("en") ? "en" : "ru"
        }
    }

    /// Идентификатор корневого вью (`.id(...)`): меняется при переключении
    /// языка — полный rebuild UI (просто и надёжно для v1).
    public static var rootIdentifier: String { "\(preference.rawValue)-\(language)" }

    public static func t(_ key: String) -> String {
        guard let entry = table[key] else { return key } // нет ключа — ключ виден (сигнал разработки)
        return language == "en" ? entry.en : entry.ru
    }

    public static func t(_ key: String, _ args: [CVarArg]) -> String {
        String(format: t(key), arguments: args)
    }

    /// Таблица ключ → (ru, en). v1: статические UI-строки (0.16.0 §3);
    /// заполняется выносом строк; ключи совпадают с Android-ресурсами.
    static let table: [String: (ru: String, en: String)] = [
        // Seed (инфраструктура локализации, 0.16.0 §3):
        "menu_settings": (ru: "Настройки…", en: "Settings…"),
        "menu_help": (ru: "Справка", en: "Help"),
        "window_settings": (ru: "Настройки", en: "Settings"),
        "window_help": (ru: "Справка", en: "Help"),
        "settings_language_title": (ru: "Язык", en: "Language"),
        "settings_language_system": (ru: "Системный", en: "System"),
        "settings_language_caption": (ru: "Перевод интерфейса применяется мгновенно; «Системный» следует языку macOS.",
                                          en: "Interface language applies instantly; \"System\" follows the macOS language."),
        // Вынос статических UI-строк app-таргета (0.16.0 §3; скоуп и схема —
        // 12-localization-design-0.16.0.md). Формат с аргументами — printf-
        // стиль: Int→%ld, UInt32→%u, Double→%.Nf, String→%@ (Int32 на вызове
        // конвертируется в Int). Статусы/ошибки сессии, уведомления, контент
        // экспорта и диагностика — фаза 2 (см. шапку файла).

        // — Общие строки (один ключ на все вхождения) —
        "common_cancel": (ru: "Отмена", en: "Cancel"),
        "common_delete": (ru: "Удалить", en: "Delete"),
        "common_clear": (ru: "Очистить", en: "Clear"),
        "common_ok": (ru: "ОК", en: "OK"),
        "common_save": (ru: "Сохранить", en: "Save"),
        "common_save_ellipsis": (ru: "Сохранить…", en: "Save…"),
        "common_copy": (ru: "Копировать", en: "Copy"),
        "common_close": (ru: "Закрыть", en: "Close"),
        "common_done": (ru: "Готово", en: "Done"),
        "common_send": (ru: "Отправить", en: "Send"),
        "common_add": (ru: "Добавить", en: "Add"),
        "common_refresh": (ru: "Обновить", en: "Refresh"),
        "common_connect": (ru: "Подключить", en: "Connect"),
        "common_disconnect": (ru: "Отключить", en: "Disconnect"),
        "common_stop": (ru: "Стоп", en: "Stop"),
        "common_you": (ru: "Вы", en: "You"),
        "common_channel_fallback": (ru: "Канал %ld", en: "Channel %ld"),
        "common_mute_notifications": (ru: "Заглушить уведомления", en: "Mute notifications"),
        "common_unmute_notifications": (ru: "Включить уведомления", en: "Unmute notifications"),

        // — Навигация: sidebar, тулбар, заголовки секций, пустые состояния —
        "nav_device": (ru: "Устройство", en: "Device"),
        "nav_map": (ru: "Карта", en: "Map"),
        "nav_channels_count": (ru: "Каналы (%ld)", en: "Channels (%ld)"),
        "nav_messages_count": (ru: "Сообщения (%ld)", en: "Messages (%ld)"),
        "nav_nodes_count": (ru: "Узлы (%ld)", en: "Nodes (%ld)"),
        "nav_find_radio": (ru: "Найти рацию", en: "Find radio"),
        "nav_no_radio": (ru: "Нет подключения к рации", en: "Not connected to the radio"),
        "nav_no_radio_scan": (ru: "Нет подключения к рации. Нажмите «%@».", en: "Not connected to the radio. Tap \"%@\"."),
        "nav_scanning": (ru: "Сканирую…", en: "Scanning…"),
        "nav_pairing_mode": (ru: "Спаривание: %@", en: "Pairing: %@"),
        "nav_firmware": (ru: "Прошивка: %@", en: "Firmware: %@"),
        "nav_updating": (ru: "Идет обновление", en: "Updating"),
        "nav_heard_summary": (ru: "Слышу за час: %ld из %ld", en: "Heard in the last hour: %ld of %ld"),
        "nav_search_no_results": (ru: "Ничего не найдено по запросу «%@»", en: "Nothing found for \"%@\""),
        "nav_channels_loading": (ru: "Каналы появятся после загрузки конфигурации", en: "Channels appear after the configuration loads"),
        "nav_no_nodes_yet": (ru: "Пока нет узлов. Они появятся, когда рация услышит другие ноды в mesh-сети.", en: "No nodes yet. They appear when the radio hears other nodes on the mesh."),
        "nav_loading_nodes": (ru: "Загружаю базу узлов…", en: "Loading the node database…"),
        "nav_loading_nodes_packets": (ru: "Загружаю базу узлов… (%ld пакетов)", en: "Loading the node database… (%ld packets)"),
        "nav_filter_empty": (ru: "По фильтру «%@» нод нет", en: "No nodes match the \"%@\" filter"),
        "nav_filter_empty_and_search": (ru: "По фильтру «%@» нод нет — и по запросу «%@» тоже", en: "No nodes match filter \"%1$@\" or search \"%2$@\""),
        "nav_filter_all": (ru: "Все", en: "All"),
        "nav_filter_all_help": (ru: "Без фильтров — все ноды", en: "No filters — all nodes"),
        "nav_filter_favorite": (ru: "Избранные", en: "Favorites"),
        "nav_filter_favorite_help": (ru: "Только избранные ноды", en: "Favorite nodes only"),
        "nav_filter_heard": (ru: "Слышимые", en: "Heard"),
        "nav_filter_heard_help": (ru: "Ноды, слышанные за последний час («в эфире»)", en: "Nodes heard in the last hour (\"on air\")"),
        "nav_sort_by_distance": (ru: "По расстоянию", en: "By distance"),
        "nav_sort_by_distance_help": (ru: "Сортировать ноды по расстоянию от нашей позиции", en: "Sort nodes by distance from our position"),
        "nav_no_messages": (ru: "Нет сообщений", en: "No messages"),
        "nav_node_note_quoted": (ru: "«%@»", en: "“%@”"),
        "nav_row_on_air_help": (ru: "В эфире: nodeinfo слышался за последний час", en: "On air: nodeinfo heard in the last hour"),
        "nav_row_off_air_help": (ru: "Позиция/nodeinfo не слышался за последний час", en: "Position/nodeinfo not heard in the last hour"),
        "nav_row_hops_help": (ru: "Хопов от этой ноды до нас (NodeInfo.hops_away)", en: "Hops from this node to us (NodeInfo.hops_away)"),
        "nav_row_is_favorite": (ru: "Избранная нода", en: "Favorite node"),
        "nav_row_is_muted": (ru: "Уведомления заглушены", en: "Notifications muted"),
        "nav_row_is_ignored": (ru: "Игнорируется: рация игнорирует пакеты этой ноды", en: "Ignored: the radio ignores this node's packets"),
        "nav_channel_muted_help": (ru: "Уведомления канала заглушены", en: "Channel notifications muted"),
        "nav_channel_group_chat": (ru: "Групповой чат канала", en: "Channel group chat"),
        "nav_map_tooltip": (ru: "Карта узлов mesh-сети (позиции из NodeInfo)", en: "Map of mesh-network nodes (positions from NodeInfo)"),
        "nav_nodes_refresh": (ru: "Обновить ноды", en: "Refresh nodes"),
        "nav_nodes_refreshing": (ru: "Обновляю…", en: "Refreshing…"),
        "nav_nodes_refresh_tooltip": (ru: "Принудительно запросить базу узлов с рации (полный дамп node_info)", en: "Force-request the node database from the radio (full node_info dump)"),
        "nav_help_tooltip": (ru: "Справка по всем возможностям приложения", en: "Help on all app features"),

        // — Карточка/панель ноды (инфо, телеметрия, активность, тренды) —
        "node_card_id": (ru: "ID узла", en: "Node ID"),
        "node_card_name": (ru: "Имя", en: "Name"),
        "node_card_short_name": (ru: "Сокр. имя", en: "Short name"),
        "node_card_hw": (ru: "Аппаратное обеспечение", en: "Hardware"),
        "node_card_role": (ru: "Роль", en: "Role"),
        "node_card_position": (ru: "Позиция", en: "Position"),
        "node_card_altitude": (ru: "выс. %ld м", en: "%ld m alt"),
        "node_card_position_manual": (ru: "зафиксирована вручную", en: "manually fixed"),
        "node_card_on_map": (ru: "На карте", en: "Show on map"),
        "node_card_online": (ru: "В сети", en: "Online"),
        "node_card_distance": (ru: "Расстояние", en: "Distance"),
        "node_card_hops_to_us": (ru: "Хопов до нас", en: "Hops to us"),
        "node_card_channel": (ru: "Канал", en: "Channel"),
        "node_card_channel_index": (ru: "индекс %u", en: "index %u"),
        "node_card_via_mqtt": (ru: "через MQTT-шлюз", en: "via MQTT gateway"),
        "node_card_note": (ru: "Заметка", en: "Note"),
        "node_card_note_placeholder": (ru: "локальная метка ноды", en: "local node label"),
        "node_card_geo_tooltip": (ru: "Геопозиция: %.4f, %.4f — показывается на карте", en: "Location: %.4f, %.4f — shown on the map"),
        "node_card_add_favorite": (ru: "В избранное", en: "Add to Favorites"),
        "node_card_unfavorite": (ru: "Не избранное", en: "Remove from Favorites"),
        "node_card_unfavorite_ctx": (ru: "Убрать из избранного", en: "Remove from Favorites"),
        "node_card_mute": (ru: "Заглушить", en: "Mute"),
        "node_card_unmute": (ru: "Разглушить", en: "Unmute"),
        "node_card_ignore": (ru: "Игнорировать", en: "Ignore"),
        "node_card_unignore": (ru: "Не игнорировать", en: "Stop ignoring"),
        "node_card_stop_ignoring": (ru: "Прекратить игнорировать", en: "Stop ignoring"),
        "node_card_delete": (ru: "Удалить ноду…", en: "Delete node…"),
        "node_card_delete_confirm_title": (ru: "Удалить ноду?", en: "Delete node?"),
        "node_card_delete_confirm_message": (ru: "Нода будет удалена из памяти рации (admin remove_by_nodenum), а её история чата — на этом устройстве. Это действие необратимо.", en: "The node is removed from the radio's memory (admin remove_by_nodenum), and its chat history from this device. This action cannot be undone."),
        "node_card_activity": (ru: "Активность", en: "Activity"),
        "node_card_activity_empty": (ru: "Данных об активности пока нет", en: "No activity data yet"),
        "node_card_activity_empty_hint": (ru: "История накапливается во время работы приложения", en: "History builds up while the app runs"),
        "node_card_activity_24h": (ru: "За 24 ч: %ld %@", en: "Last 24 h: %ld %@"),
        "node_card_event_one": (ru: "событие", en: "event"),
        "node_card_event_many": (ru: "событий", en: "events"),
        "node_card_trends": (ru: "Тренды", en: "Trends"),
        "node_card_trends_period": (ru: "%ld наблюдений · %@ — %@", en: "%ld samples · %@ — %@"),
        "node_card_battery": (ru: "Батарея", en: "Battery"),
        "node_card_voltage": (ru: "Напряжение", en: "Voltage"),
        "node_card_temperature": (ru: "Температура", en: "Temperature"),
        "node_card_channel_util": (ru: "Загрузка канала", en: "Channel utilization"),
        "node_card_airtime": (ru: "Эфирное время (Tx)", en: "Airtime (Tx)"),
        "node_card_uptime_label": (ru: "Аптайм", en: "Uptime"),
        "node_card_telemetry_label": (ru: "Телеметрия", en: "Telemetry"),
        "node_card_humidity": (ru: "Влажность", en: "Humidity"),
        "node_card_pressure": (ru: "Давление", en: "Pressure"),
        "node_card_pressure_value": (ru: "%.0f гПа", en: "%.0f hPa"),
        "node_card_gas_resistance": (ru: "Газ (сопротивление)", en: "Gas (resistance)"),
        "node_card_gas_value": (ru: "%.1f МОм", en: "%.1f MΩ"),
        "node_card_sensor_voltage": (ru: "Напряжение датчика", en: "Sensor voltage"),
        "node_card_current": (ru: "Ток", en: "Current"),
        "node_card_iaq": (ru: "Качество воздуха (IAQ)", en: "Air quality (IAQ)"),
        "node_card_power_channel": (ru: "Питание, канал %ld", en: "Power, channel %ld"),
        "node_card_uptime_d": (ru: "%ldд %ldч %ldм", en: "%ldd %ldh %ldm"),
        "node_card_uptime_h": (ru: "%ldч %ldм", en: "%ldh %ldm"),
        "node_card_uptime_m": (ru: "%ldм %ldс", en: "%ldm %lds"),
        "node_card_uptime_s": (ru: "%ldс", en: "%lds"),

        // — Личный чат: пузыри, алерты, тулбар, ввод, панель ноды —
        "chat_node_info": (ru: "Информация о ноде", en: "Node information"),
        "chat_load_older": (ru: "Загрузить более старые", en: "Load older messages"),
        "chat_load_older_hint": (ru: "Загрузить предыдущие сообщения этого чата", en: "Load this chat's previous messages"),
        "chat_scroll_latest": (ru: "К последним сообщениям", en: "To latest messages"),
        "chat_scroll_latest_help": (ru: "Прокрутить к последним сообщениям", en: "Scroll to the latest messages"),
        "chat_delete_confirm_title": (ru: "Удалить сообщение?", en: "Delete message?"),
        "chat_delete_confirm_message": (ru: "Сообщение исчезнет только из истории на этом устройстве. Протокол Meshtastic не передаёт удаления — на других устройствах оно останется.", en: "The message disappears only from the history on this device. The Meshtastic protocol doesn't transmit deletions — it stays on other devices."),
        "chat_clear_confirm_title": (ru: "Очистить историю чата?", en: "Clear chat history?"),
        "chat_clear_confirm_message": (ru: "Вся история этого чата на этом устройстве будет удалена. На других устройствах сообщения останутся.", en: "All history of this chat on this device is deleted. Messages stay on other devices."),
        "chat_clear_history": (ru: "Очистить историю чата…", en: "Clear chat history…"),
        "chat_clear_help": (ru: "Удалить всю историю этого чата на этом устройстве (локально)", en: "Delete all history of this chat on this device (locally)"),
        "chat_search": (ru: "Поиск в чате", en: "Search in chat"),
        "chat_search_help": (ru: "Поиск по сообщениям этого чата", en: "Search this chat's messages"),
        "chat_input_placeholder": (ru: "Сообщение…", en: "Message…"),
        "chat_reply": (ru: "Ответ", en: "Reply"),
        "chat_reply_action": (ru: "Ответить", en: "Reply"),
        "chat_cancel_reply": (ru: "Отменить ответ", en: "Cancel reply"),
        "chat_reaction_remove_help": (ru: "Убрать мою реакцию", en: "Remove my reaction"),
        "chat_reaction_count_help": (ru: "Реакций: %ld", en: "%ld reactions"),
        "chat_hops_one": (ru: "%u хоп.", en: "%u hop"),
        "chat_hops_many": (ru: "%u хоп.", en: "%u hops"),
        "chat_location_tap_hint": (ru: "Тап — показать на карте", en: "Tap to show on the map"),
        "chat_show_on_map": (ru: "Показать на карте", en: "Show on map"),
        "chat_custom_reaction": (ru: "Своя реакция…", en: "Custom reaction…"),
        "chat_share": (ru: "Поделиться", en: "Share"),
        "chat_forward_title": (ru: "Переслать сообщение", en: "Forward message"),
        "chat_forward_destination": (ru: "Назначение", en: "Destination"),
        "chat_forward_text_placeholder": (ru: "Текст сообщения", en: "Message text"),
        "chat_forward": (ru: "Переслать…", en: "Forward…"),
        "chat_forward_action": (ru: "Переслать", en: "Forward"),

        // — Групповой чат канала —
        "group_chat_subtitle": (ru: "Групповой чат · все участники канала %ld", en: "Channel group chat · all channel members %ld"),
        "group_chat_load_older_hint": (ru: "Загрузить предыдущие сообщения этого канала", en: "Load this channel's previous messages"),
        "group_chat_search_help": (ru: "Поиск по сообщениям канала", en: "Search channel messages"),
        "group_chat_clear_history": (ru: "Очистить историю канала…", en: "Clear channel history…"),
        "group_chat_clear_help": (ru: "Удалить всю историю канала на этом устройстве (локально)", en: "Delete all channel history on this device (locally)"),
        "group_chat_clear_confirm_title": (ru: "Очистить историю канала?", en: "Clear channel history?"),
        "group_chat_clear_confirm_message": (ru: "Вся история канала на этом устройстве будет удалена. На других устройствах сообщения останутся.", en: "All channel history on this device is deleted. Messages stay on other devices."),
        "group_chat_mute_channel": (ru: "Заглушить уведомления канала", en: "Mute channel notifications"),
        "group_chat_unmute_channel": (ru: "Включить уведомления канала", en: "Unmute channel notifications"),
        "group_chat_mute_help": (ru: "Не уведомлять о сообщениях этого канала (сообщения остаются в истории)", en: "Don't notify about this channel's messages (messages stay in history)"),
        "group_chat_unmute_help": (ru: "Уведомлять о сообщениях этого канала", en: "Notify about this channel's messages"),
        "group_chat_edit_channel": (ru: "Редактировать канал", en: "Edit channel"),
        "group_chat_edit_channel_help": (ru: "Изменить имя, ключ и роль канала", en: "Change the channel's name, key and role"),
        "group_chat_reply_label": (ru: "Ответ • %@", en: "Reply • %@"),
        "group_chat_input_placeholder": (ru: "Сообщение в канал…", en: "Message to channel…"),

        // — Панель информации о рации (DeviceView) —
        "device_state_ready": (ru: "Подключено, готово к работе", en: "Connected, ready"),
        "device_state_config_loading": (ru: "Подключено, загрузка конфигурации…", en: "Connected, loading configuration…"),
        "device_state_connecting": (ru: "Подключение…", en: "Connecting…"),
        "device_state_scanning": (ru: "Поиск устройств…", en: "Searching for devices…"),
        "device_state_disconnected": (ru: "Соединение потеряно", en: "Connection lost"),
        "device_state_bt_off": (ru: "Bluetooth выключен или недоступен", en: "Bluetooth is off or unavailable"),
        "device_state_bt_on": (ru: "Bluetooth включён, устройство не подключено", en: "Bluetooth on, no device connected"),
        "device_firmware": (ru: "Прошивка", en: "Firmware"),
        "device_firmware_edition": (ru: "Выпуск прошивки", en: "Firmware edition"),
        "device_bt_pairing": (ru: "Спаривание Bluetooth", en: "Bluetooth pairing"),
        "device_open_api": (ru: "открытый API", en: "open API"),
        "device_reboots": (ru: "Перезагрузок", en: "Reboots"),
        "device_nodedb_count": (ru: "Узлов в базе рации", en: "Nodes in the radio database"),
        "device_connected_at": (ru: "Соединено с", en: "Connected since"),
        "device_more_info_hint": (ru: "Подключитесь к рации, чтобы увидеть больше информации.", en: "Connect to the radio to see more information."),
        "device_code_fallback": (ru: "код %d", en: "code %d"),
        "device_lora_summary": (ru: "регион: %@; preset: %@; hop limit: %u", en: "region: %@; preset: %@; hop limit: %u"),

        // — Настройки приложения —
        "settings_appearance": (ru: "Внешний вид", en: "Appearance"),
        "settings_theme_label": (ru: "Тема", en: "Theme"),
        "settings_theme_system": (ru: "Системная", en: "System"),
        "settings_theme_light": (ru: "Светлая", en: "Light"),
        "settings_theme_dark": (ru: "Тёмная", en: "Dark"),
        "settings_appearance_caption": (ru: "Применяется мгновенно: окно, пузыри чатов и фон в стиле Telegram следуют выбранной теме. «Системная» переключается вместе с темой macOS.", en: "Applies instantly: the window, chat bubbles and the Telegram-style background follow the selected theme. \"System\" switches along with the macOS theme."),
        "settings_chats": (ru: "Чаты", en: "Chats"),
        "settings_show_channel_positions": (ru: "Показывать позиционные рассылки каналов", en: "Show channel position broadcasts"),
        "settings_channel_positions_caption": (ru: "Выключено (по умолчанию): позиции, которые рации других узлов транслируют в канал (LongFast и др.), обновляют их координаты на карте, но не создают сообщения в чатах каналов — как в официальном клиенте Meshtastic. Личные позиции (отправленные в личный чат) показываются всегда.", en: "Off (default): positions other nodes' radios broadcast to a channel (LongFast etc.) update their coordinates on the map but don't create messages in channel chats — like the official Meshtastic client. Personal positions (sent in a personal chat) are always shown."),
        "settings_export_history": (ru: "Экспорт истории", en: "Export history"),
        "settings_export_caption": (ru: "Все личные чаты и каналы одним файлом в формате JSON, CSV или HTML. Tapback-реакции не экспортируются.", en: "All personal chats and channels in one file as JSON, CSV or HTML. Tapback reactions are not exported."),
        "settings_diagnostics": (ru: "Диагностика", en: "Diagnostics"),
        "settings_diagnostics_open": (ru: "Открыть журнал диагностики…", en: "Open diagnostics log…"),
        "settings_diagnostics_caption": (ru: "Журнал работы приложения: подключения, трассировка, ошибки. Копируйте или сохраняйте копию для отчёта о проблеме.", en: "Application activity log: connections, tracing, errors. Copy or save a copy for a bug report."),
        "settings_diagnostics_log_title": (ru: "Журнал диагностики", en: "Diagnostics log"),
        "settings_diagnostics_empty": (ru: "(журнал пуст)", en: "(log is empty)"),
        "settings_diagnostics_not_found": (ru: "журнал не найден", en: "log not found"),
        "settings_diagnostics_copied": (ru: "Скопировано в буфер (~%ld КБ)", en: "Copied to clipboard (~%ld KB)"),
        "settings_diagnostics_saved": (ru: "Сохранено: %@", en: "Saved: %@"),
        "settings_diagnostics_save_error": (ru: "Ошибка сохранения: %@", en: "Save failed: %@"),
        "settings_help_open": (ru: "Открыть справку…", en: "Open Help…"),
        "settings_help_caption": (ru: "Описание всех возможностей приложения: подключение, чаты, карта, управление нодами, трассировка маршрута, уровень приёма, телеметрия и настройки.", en: "Description of all app features: connection, chats, map, node management, route tracing, receive level, telemetry and settings."),
        "settings_app_label": (ru: "Настройки приложения", en: "App settings"),
        "settings_app_help": (ru: "Настройки приложения (⌘,): внешний вид, чаты, алерты, диагностика", en: "App settings (⌘,): appearance, chats, alerts, diagnostics"),

        // — Алерты (настройки) —
        "alerts_title": (ru: "Алерты", en: "Alerts"),
        "alerts_enable": (ru: "Включить алерты нод", en: "Enable node alerts"),
        "alerts_new_node": (ru: "Новая нода в сети", en: "New node on the network"),
        "alerts_not_heard": (ru: "Нода пропала (не слышна N часов)", en: "Node gone (not heard for N hours)"),
        "alerts_favorites_only": (ru: "Только для избранных нод", en: "Favorites only"),
        "alerts_battery_threshold": (ru: "Порог батареи: %ld%%", en: "Battery threshold: %ld%%"),
        "alerts_not_heard_hours": (ru: "Не слышна: %ld ч", en: "Not heard for: %ld h"),
        "alerts_caption": (ru: "Уведомление, когда батарея ноды опускается ниже порога или нода не слышна N часов (сообщения в истории не погибают). Учитываются только реальные проценты батареи: питание USB и неизвестный уровень игнорируются. Своя нода не алертится. Новая нода уведомляется при первом упоминании в сети после загрузки базы — вне зависимости от «только для избранных»; при переподключении дамп базы молчит, чтобы не заспамить уведомлениями.", en: "Notifies when a node's battery drops below the threshold or a node hasn't been heard for N hours (messages in history aren't lost). Only real battery percentages count: USB power and unknown levels are ignored. Your own node is never alerted. A new node is announced on first appearance on the network after the database loads — regardless of \"favorites only\"; on reconnection the database dump stays silent to avoid spamming notifications."),

        // — Быстрые сообщения (CannedMessageModule) —
        "canned_title": (ru: "Быстрые сообщения", en: "Quick messages"),
        "canned_loading": (ru: "Загрузка с рации…", en: "Loading from radio…"),
        "canned_empty_add_hint": (ru: "Заготовки не заданы — добавьте их в настройках устройства (секция «Быстрые сообщения»)", en: "No templates yet — add them in device settings (the \"Quick messages\" section)"),
        "canned_empty_disconnected": (ru: "Подключитесь к рации — список быстрых сообщений загрузится автоматически", en: "Connect to the radio — the quick-message list loads automatically"),
        "canned_empty_none": (ru: "Заготовки не заданы — рация отвечает на кнопки быстрого ответа без сообщений", en: "No templates set — the radio answers quick-reply buttons without messages"),
        "canned_empty_unsavable": (ru: "Пустой список сохранить нельзя: рация оставит текущий (прошивка игнорирует пустую строку)", en: "An empty list can't be saved: the radio keeps the current one (firmware ignores an empty string)"),
        "canned_row_placeholder": (ru: "Сообщение %ld", en: "Message %ld"),
        "canned_remove_help": (ru: "Удалить сообщение", en: "Delete message"),
        "canned_quick_reply_help": (ru: "Быстрый ответ (заготовки рации)", en: "Quick reply (radio templates)"),
        "canned_limit_exceeded": (ru: "Суммарная длина %ld байт — больше лимита рации (%ld байт). Сократите список.", en: "Total length %ld bytes — over the radio limit (%ld bytes). Shorten the list."),
        "canned_caption": (ru: "Заготовки видны по кнопке «быстрый ответ» (⚡) в чатах и на экране рации (модуль CannedMessageModule).", en: "Templates are available via the \"quick reply\" (⚡) button in chats and on the radio screen (CannedMessageModule)."),

        // — Редактор канала —
        "channel_editor_new": (ru: "Новый канал", en: "New channel"),
        "channel_editor_title": (ru: "Канал %ld: %@", en: "Channel %ld: %@"),
        "channel_editor_name_placeholder": (ru: "Имя канала", en: "Channel name"),
        "channel_editor_psk_placeholder": (ru: "PSK (base64 или hex)", en: "PSK (base64 or hex)"),
        "channel_editor_hide_psk": (ru: "Скрыть PSK", en: "Hide PSK"),
        "channel_editor_show_psk": (ru: "Показать PSK", en: "Show PSK"),
        "channel_editor_role": (ru: "Роль", en: "Role"),
        "channel_editor_hint_edit": (ru: "Ключ: %@. PSK можно скопировать из приложения Meshtastic с другого устройства сети — он должен совпадать у всех участников канала.", en: "Key: %@. You can copy the PSK from the Meshtastic app on another device in the network — it must match for all channel members."),
        "channel_editor_hint_create": (ru: "Новый канал будет secondary на первом свободном индексе. Укажите тот же PSK, что у канала вашей сети (например, LongFast), чтобы сообщения доходили до других нод.", en: "The new channel will be secondary on the first free index. Use the same PSK as your network's channel (e.g. LongFast) so messages reach other nodes."),
        "channel_editor_psk_decode_error": (ru: "Не удалось декодировать PSK — ожидается base64 или hex", en: "Couldn't decode the PSK — base64 or hex expected"),
        "channel_editor_psk_size_warning": (ru: "Нестандартный размер ключа (%ld байт) — сохранено, но проверьте ключ", en: "Non-standard key size (%ld bytes) — saved, but double-check the key"),

        // — Трассировка маршрута и уровень приёма —
        "trace_building": (ru: "Построение маршрута до %@…", en: "Building route to %@…"),
        "trace_route_label": (ru: "Маршрут", en: "Route"),
        "trace_requested": (ru: "запрошено %@", en: "requested %@"),
        "trace_failed": (ru: "Маршрут не построен: %@", en: "Route failed: %@"),
        "trace_request": (ru: "Запросить маршрут", en: "Request route"),
        "trace_rxlevel_pending": (ru: "Запрашиваю уровень приёма…", en: "Requesting receive level…"),
        "trace_rxlevel_label": (ru: "Уровень приёма", en: "Receive level"),
        "trace_rxlevel_distance": (ru: "≈ %@ по уровню приёма — грубая оценка (модель затухания; точное расстояние — по GPS выше)", en: "≈ %@ by receive level — rough estimate (path-loss model; exact distance comes from GPS above)"),
        "trace_rxlevel_request": (ru: "Запросить уровень приёма", en: "Request receive level"),

        // — Эмодзи —
        "emoji_reaction_title": (ru: "Реакция", en: "Reaction"),
        "emoji_help": (ru: "Эмодзи", en: "Emoji"),
        "emoji_cat_smileys": (ru: "Смайлы", en: "Smileys"),
        "emoji_cat_gestures": (ru: "Жесты", en: "Gestures"),
        "emoji_cat_hearts": (ru: "Сердца", en: "Hearts"),
        "emoji_cat_nature": (ru: "Природа и погода", en: "Nature & weather"),
        "emoji_cat_misc": (ru: "Сеть и разное", en: "Network & misc"),

        // — Геопозиция —
        "position_send_confirm_title": (ru: "Отправить геопозицию?", en: "Send location?"),
        "position_confirm_plain": (ru: "Вы хотите отправить своё местонахождение?", en: "Do you want to send your location?"),
        "position_confirm_node": (ru: "Вы хотите отправить своё местонахождение?\n\nБудут переданы координаты: %@\n\nКоординаты получит собеседник в этом чате.", en: "Do you want to send your location?\n\nCoordinates to send: %@\n\nThe person you're chatting with will see them."),
        "position_confirm_channel": (ru: "Вы хотите отправить своё местонахождение?\n\nБудут переданы координаты: %@\n\nКоординаты увидят ВСЕ участники канала.", en: "Do you want to send your location?\n\nCoordinates to send: %@\n\nALL channel members will see them."),
        "position_confirm_channel_short": (ru: "Вы хотите отправить своё местонахождение?\n\nКоординаты увидят ВСЕ участники канала.", en: "Do you want to send your location?\n\nALL channel members will see them."),
        "position_send_message_help": (ru: "Отправить геопозицию сообщением (POSITION_APP)", en: "Send location as a message (POSITION_APP)"),
        "position_send_channel_help": (ru: "Отправить геопозицию в канал (POSITION_APP)", en: "Send location to the channel (POSITION_APP)"),
        "position_beacons_title": (ru: "Позиционные биены", en: "Position beacons"),
        "position_beacon_interval": (ru: "Интервал позиционных биенов, c", en: "Position beacon interval, s"),
        "position_smart_broadcast": (ru: "Умное вещание (по движению/дистанции)", en: "Smart broadcast (on movement/distance)"),
        "position_smart_min_interval": (ru: "Минимальный интервал умного вещания, c", en: "Smart broadcast minimum interval, s"),
        "position_beacons_caption": (ru: "Интервал, с которым рация автоматически рассылает свою позицию в mesh. «Умное вещание» пропускает биены при отсутствии движения/изменения позиции. После сохранения рация перезагрузится.", en: "How often the radio automatically broadcasts its position to the mesh. \"Smart broadcast\" skips beacons when there's no movement/position change. The radio reboots after saving."),
        "position_fixed_manual": (ru: "Позиция зафиксирована вручную: %.5f, %.5f — карта жёстко использует эти координаты", en: "Position manually fixed: %.5f, %.5f — the map strictly uses these coordinates"),
        "position_no_connection": (ru: "Нет подключения к рации — координаты можно сохранить только после подключения", en: "Not connected to the radio — coordinates can only be saved after connecting"),
        "position_lat_placeholder": (ru: "Широта (напр. 53.195718)", en: "Latitude (e.g. 53.195718)"),
        "position_lon_placeholder": (ru: "Долгота (напр. 50.100193)", en: "Longitude (e.g. 50.100193)"),
        "position_alt_placeholder": (ru: "Высота, м (необязательно)", en: "Altitude, m (optional)"),
        "position_save": (ru: "Сохранить координаты", en: "Save coordinates"),
        "position_reset": (ru: "Сбросить фиксированную позицию", en: "Reset fixed position"),
        "position_fixed_caption": (ru: "Рация распространяет фиксированную позицию в mesh-сеть. «Сбросить» снимет фиксацию на рации и снова начнёт принимать позиции по GPS/broadcast.", en: "The radio broadcasts the fixed position to the mesh. \"Reset\" clears the fix on the radio and resumes accepting GPS/broadcast positions."),
        "position_unset_caption": (ru: "Фиксированная позиция не задана (используется GPS, если он есть). После сохранения координаты жёстко фиксируются на карте: broadcast-позиции своей ноды будут игнорироваться, пока не нажмёте «Сбросить».", en: "No fixed position set (GPS is used, if available). After saving, coordinates are hard-locked on the map: your node's broadcast positions are ignored until you tap \"Reset\"."),
        "position_lat_error": (ru: "Широта: число от -90 до 90 (запятая допустима как разделитель)", en: "Latitude: a number from -90 to 90 (a comma works as a separator)"),
        "position_lon_error": (ru: "Долгота: число от -180 до 180", en: "Longitude: a number from -180 to 180"),
        "position_alt_error": (ru: "Высота: целое число метров", en: "Altitude: a whole number of meters"),

        // — Экспорт —
        "export_error_title": (ru: "Ошибка экспорта", en: "Export error"),
        "export_menu_label": (ru: "Экспорт истории…", en: "Export history…"),
        "export_menu_help": (ru: "Сохранить историю в файл (JSON, CSV или HTML)", en: "Save history to a file (JSON, CSV or HTML)"),
        "export_all_history": (ru: "Экспорт всей истории…", en: "Export all history…"),
        "export_all_history_help": (ru: "Сохранить все личные чаты и каналы в один файл (JSON, CSV или HTML)", en: "Save all personal chats and channels to one file (JSON, CSV or HTML)"),
        "export_all_chats": (ru: "Все чаты", en: "All chats"),
        "export_panel_title": (ru: "Экспорт истории", en: "Export history"),
        "export_positions": (ru: "Экспорт позиций", en: "Export positions"),
        "export_positions_help": (ru: "Экспорт позиций нод с координатами (GPX/KML)", en: "Export positions of nodes with coordinates (GPX/KML)"),
        "export_save_failed": (ru: "Не удалось сохранить файл: %@", en: "Couldn't save the file: %@"),
        "export_chat_fallback": (ru: "чат", en: "chat"),

        // — Поиск —
        "search_prompt": (ru: "Поиск нод, каналов и сообщений", en: "Search nodes, channels and messages"),
        "search_message_placeholder": (ru: "Поиск по сообщениям…", en: "Search messages…"),
        "search_matches_count": (ru: "%ld %@", en: "%ld %@"),
        "search_match_one": (ru: "совпадение", en: "match"),
        "search_match_few": (ru: "совпадения", en: "matches"),
        "search_match_many": (ru: "совпадений", en: "matches"),
        "search_close_help": (ru: "Закрыть поиск", en: "Close search"),

        // — Карта —
        "map_heard_toggle": (ru: "В эфире", en: "On air"),
        "map_heard_help": (ru: "Показывать на карте только ноды, слышанные за последний час; зелёные трассы — от своей ноды к каждой слышимой", en: "Show only nodes heard in the last hour; green traces run from your node to each heard one"),
        "map_show_all": (ru: "Показать все", en: "Show all"),
        "map_show_all_help": (ru: "Вписать все узлы с позициями в вид", en: "Fit all nodes with positions into view"),
        "map_export_gpx": (ru: "GPX (маршрутные точки)", en: "GPX (waypoints)"),
        "map_subtitle_heard": (ru: "Нод в эфире (за час): %ld", en: "Nodes on air (last hour): %ld"),
        "map_subtitle_no_nodes": (ru: "Нет узлов с позицией", en: "No nodes with a position"),
        "map_subtitle_nodes": (ru: "Узлов с позицией: %ld", en: "Nodes with a position: %ld"),
        "map_empty_heard": (ru: "Нет нод, слышанных за последний час", en: "No nodes heard in the last hour"),
        "map_empty_connected": (ru: "Узлы появятся здесь, как только рация услышит ноды с GPS-позицией", en: "Nodes appear here as soon as the radio hears nodes with GPS positions"),
        "map_empty_disconnected": (ru: "Подключитесь к рации — карта заполнится позициями узлов", en: "Connect to the radio — the map fills with node positions"),
        "map_cluster_label": (ru: "Кластер: %ld нод", en: "Cluster: %ld nodes"),
        "map_focus_label": (ru: "Геопозиция", en: "Location"),
        "map_open_chat": (ru: "Открыть чат", en: "Open chat"),

        // — Настройки устройства (рации) —
        "device_settings_nav_title": (ru: "Настройки устройства", en: "Device settings"),
        "device_settings_entry_help": (ru: "Имя узла, Bluetooth, LoRa", en: "Node name, Bluetooth, LoRa"),
        "device_settings_node_name": (ru: "Имя узла", en: "Node name"),
        "device_settings_long_name": (ru: "Длинное имя (до 40 символов)", en: "Long name (up to 40 characters)"),
        "device_settings_short_name": (ru: "Короткое имя (до 4 символов)", en: "Short name (up to 4 characters)"),
        "device_settings_name_too_long": (ru: "Слишком длинное имя — прошивка отклонит (лимиты: 40/4 символа)", en: "Name too long — firmware rejects it (limits: 40/4 characters)"),
        "device_settings_save_name": (ru: "Сохранить имя", en: "Save name"),
        "device_settings_refresh_radio": (ru: "Обновить с рации", en: "Refresh from radio"),
        "device_settings_save_radio": (ru: "Сохранить на рации", en: "Save to radio"),
        "device_settings_refreshing": (ru: "Обновление с рации…", en: "Refreshing from radio…"),
        "device_settings_telemetry_not_loaded": (ru: "Конфигурация телеметрии ещё не загружена — нажмите «Обновить с рации»", en: "Telemetry config not loaded yet — tap \"Refresh from radio\""),
        "device_settings_tel_device_interval": (ru: "Интервал метрик устройства, c (0 — не рассылать)", en: "Device metrics interval, s (0 — don't broadcast)"),
        "device_settings_tel_env_interval": (ru: "Интервал метрик среды, c (0 — не рассылать)", en: "Environment metrics interval, s (0 — don't broadcast)"),
        "device_settings_tel_air_interval": (ru: "Интервал качества воздуха, c (0 — не рассылать)", en: "Air quality interval, s (0 — don't broadcast)"),
        "device_settings_tel_power_interval": (ru: "Интервал метрик питания, c (0 — не рассылать)", en: "Power metrics interval, s (0 — don't broadcast)"),
        "device_settings_tel_health_interval": (ru: "Интервал метрик здоровья, c (0 — не рассылать)", en: "Health metrics interval, s (0 — don't broadcast)"),
        "device_settings_tel_env_measure": (ru: "Сбор метрик среды", en: "Environment metrics collection"),
        "device_settings_tel_device_broadcast": (ru: "Вещание метрик устройства в mesh", en: "Broadcast device metrics to the mesh"),
        "device_settings_tel_air_collect": (ru: "Сбор метрик качества воздуха", en: "Air quality metrics collection"),
        "device_settings_tel_caption": (ru: "Интервалы — периодичность рассылки метрик в mesh-сеть; 0 — не рассылать (метрики всё равно доступны подключённому клиенту). После сохранения рация перезагрузится.", en: "Intervals — how often metrics are broadcast to the mesh; 0 — don't broadcast (metrics are still available to a connected client). The radio reboots after saving."),
        "device_settings_tel_error": (ru: "Интервалы телеметрии: целое число секунд", en: "Telemetry intervals: a whole number of seconds"),
        "device_settings_neighbor_title": (ru: "Соседи (Neighbor Info)", en: "Neighbors (Neighbor Info)"),
        "device_settings_neighbor_not_loaded": (ru: "Конфигурация Neighbor Info ещё не загружена — нажмите «Обновить с рации»", en: "Neighbor Info config not loaded yet — tap \"Refresh from radio\""),
        "device_settings_neighbor_broadcast": (ru: "Вещать информацию о соседях", en: "Broadcast neighbor info"),
        "device_settings_neighbor_over_lora": (ru: "Передать также по LoRa", en: "Also transmit over LoRa"),
        "device_settings_neighbor_interval": (ru: "Интервал обновления, c (минимум 14400 = 4 часа)", en: "Update interval, s (minimum 14400 = 4 hours)"),
        "device_settings_neighbor_interval_warning": (ru: "Меньше минимума (4 часа) — рация заменит значение на значение по умолчанию (6 часов)", en: "Below the minimum (4 hours) — the radio replaces the value with the default (6 hours)"),
        "device_settings_neighbor_caption": (ru: "Модуль периодически рассылает информацию о напрямую слышимых соседях (топология mesh). «По LoRa» — также в эфир (недоступно на каналах с ключом и именем по умолчанию).", en: "The module periodically broadcasts info about directly heard neighbors (mesh topology). \"Over LoRa\" — also over the air (unavailable on channels with the default key and name)."),
        "device_settings_neighbor_error": (ru: "Интервал обновления: целое число секунд", en: "Update interval: a whole number of seconds"),
        "device_settings_sf_title": (ru: "Хранение и пересылка", en: "Store & Forward"),
        "device_settings_sf_not_loaded": (ru: "Конфигурация Store & Forward ещё не загружена — нажмите «Обновить с рации»", en: "Store & Forward config not loaded yet — tap \"Refresh from radio\""),
        "device_settings_sf_enable": (ru: "Включить модуль", en: "Enable module"),
        "device_settings_sf_heartbeat": (ru: "Отправлять heartbeat (сервер доступен)", en: "Send heartbeat (server reachable)"),
        "device_settings_sf_server_mode": (ru: "Режим сервера (хранить и пересылать по запросу)", en: "Server mode (store and forward on request)"),
        "device_settings_sf_records": (ru: "Число записей (0 — 3/4 свободной памяти)", en: "Record count (0 — 3/4 of free memory)"),
        "device_settings_sf_history_max": (ru: "Записей на выдачу (0 — 25)", en: "Records per return (0 — 25)"),
        "device_settings_sf_history_window": (ru: "Окно выдачи, минут (0 — 240)", en: "Return window, minutes (0 — 240)"),
        "device_settings_sf_caption": (ru: "Рация-сервер хранит входящие сообщения и пересылает их по запросу. Режим сервера требует устройства с PSRAM.", en: "A server radio stores incoming messages and forwards them on request. Server mode requires a device with PSRAM."),
        "device_settings_sf_error": (ru: "Store & Forward: целое число", en: "Store & Forward: a whole number"),
        "device_settings_extnotif_title": (ru: "Внешнее уведомление", en: "External notification"),
        "device_settings_extnotif_not_loaded": (ru: "Конфигурация внешнего уведомления ещё не загружена — нажмите «Обновить с рации»", en: "External notification config not loaded yet — tap \"Refresh from radio\""),
        "device_settings_extnotif_enable": (ru: "Включить внешнее уведомление", en: "Enable external notification"),
        "device_settings_extnotif_pwm": (ru: "Использовать PWM-зуммер", en: "Use PWM buzzer"),
        "device_settings_extnotif_alert_message": (ru: "Оповещать о входящих сообщениях", en: "Alert on incoming messages"),
        "device_settings_extnotif_alert_bell": (ru: "Оповещать о символе bell", en: "Alert on bell character"),
        "device_settings_extnotif_output_ms": (ru: "Длительность импульса, мс (по умолчанию 1000)", en: "Pulse duration, ms (default 1000)"),
        "device_settings_extnotif_nag_timeout": (ru: "Длительность оповещения, c (0 — без повтора)", en: "Alert duration, s (0 — no repeat)"),
        "device_settings_extnotif_caption": (ru: "Управление выводами buzzer/вибро/звонка на плате рации (GPIO или PWM-зуммер). «Символ bell» — ASCII-символ в начале сообщения (например, от кнопок быстрых сообщений).", en: "Controls buzzer/vibration/ringer outputs on the radio board (GPIO or PWM buzzer). \"Bell character\" — an ASCII character at the start of a message (e.g. from quick-message buttons)."),
        "device_settings_extnotif_error": (ru: "Внешнее уведомление: целое число", en: "External notification: a whole number"),
        "device_settings_position_not_loaded": (ru: "Позиционные настройки ещё не загружены — нажмите «Обновить с рации»", en: "Position settings not loaded yet — tap \"Refresh from radio\""),
        "device_settings_position_error": (ru: "Позиционные биены: целое число секунд", en: "Position beacons: a whole number of seconds"),
        "device_settings_bt_mode": (ru: "Режим спаривания", en: "Pairing mode"),
        "device_settings_bt_mode_random": (ru: "Random PIN — код показывается на экране рации", en: "Random PIN — code shown on the radio screen"),
        "device_settings_bt_mode_fixed": (ru: "Fixed PIN — постоянный код", en: "Fixed PIN — constant code"),
        "device_settings_bt_mode_open": (ru: "No PIN — открытый API (небезопасно)", en: "No PIN — open API (insecure)"),
        "device_settings_bt_pin_placeholder": (ru: "PIN (например, 123456)", en: "PIN (e.g. 123456)"),
        "device_settings_bt_open_warning": (ru: "Внимание: любое устройство в радиусе Bluetooth сможет читать базу нод и отправлять пакеты через вашу рацию.", en: "Warning: any device in Bluetooth range can read the node database and send packets through your radio."),
        "device_settings_save_bt": (ru: "Сохранить Bluetooth", en: "Save Bluetooth"),
        "device_settings_position_title": (ru: "Координаты", en: "Coordinates"),
        "device_settings_region": (ru: "Регион", en: "Region"),
        "device_settings_lora_caption": (ru: "Смена региона или preset обычно перезагружает рацию — приложение переподключится автоматически. Убедитесь, что preset совпадает с сетью (например, LongFast), иначе сообщения перестанут ходить.", en: "Changing region or preset usually reboots the radio — the app reconnects automatically. Make sure the preset matches your network (e.g. LongFast), or messages will stop going through."),
        "device_settings_save_lora": (ru: "Сохранить LoRa", en: "Save LoRa"),

        // — Регионы LoRa (raw value из proto RegionCode; коды регионов —
        // без изменений, локализуется только название) —
        "device_settings_region_unset": (ru: "Не задан", en: "Not set"),
        "device_settings_region_us": (ru: "США (US 915)", en: "United States (US 915)"),
        "device_settings_region_eu433": (ru: "Европа 433 (EU_433)", en: "Europe 433 (EU_433)"),
        "device_settings_region_eu868": (ru: "Европа 868 (EU_868)", en: "Europe 868 (EU_868)"),
        "device_settings_region_cn": (ru: "Китай (CN 470)", en: "China (CN 470)"),
        "device_settings_region_jp": (ru: "Япония (JP 920)", en: "Japan (JP 920)"),
        "device_settings_region_anz": (ru: "ANZ (AU/NZ/BR)", en: "ANZ (AU/NZ/BR)"),
        "device_settings_region_kr": (ru: "Корея (KR 920)", en: "Korea (KR 920)"),
        "device_settings_region_tw": (ru: "Тайвань (TW 920)", en: "Taiwan (TW 920)"),
        "device_settings_region_ru": (ru: "Россия (RU 868)", en: "Russia (RU 868)"),
        "device_settings_region_in": (ru: "Индия (IN 865)", en: "India (IN 865)"),
        "device_settings_region_nz": (ru: "Новая Зеландия 865", en: "New Zealand 865"),
        "device_settings_region_th": (ru: "Таиланд (TH 920)", en: "Thailand (TH 920)"),
        "device_settings_region_24ghz": (ru: "2.4 ГГц (LORA_24)", en: "2.4 GHz (LORA_24)"),
        "device_settings_region_ua433": (ru: "Украина 433 (UA_433)", en: "Ukraine 433 (UA_433)"),
        "device_settings_region_ua868": (ru: "Украина 868 (UA_868)", en: "Ukraine 868 (UA_868)"),
        "device_settings_region_my433": (ru: "Малайзия 433 (MY_433)", en: "Malaysia 433 (MY_433)"),
        "device_settings_region_my919": (ru: "Малайзия 919 (MY_919)", en: "Malaysia 919 (MY_919)"),
        "device_settings_region_sg": (ru: "Сингапур 923 (SG_923)", en: "Singapore 923 (SG_923)"),
        "device_settings_region_ph433": (ru: "Филиппины 433 (PH_433)", en: "Philippines 433 (PH_433)"),
        "device_settings_region_ph868": (ru: "Филиппины 868 (PH_868)", en: "Philippines 868 (PH_868)"),
        "device_settings_region_ph915": (ru: "Филиппины 915 (PH_915)", en: "Philippines 915 (PH_915)"),
        "device_settings_region_anz433": (ru: "ANZ 433 (ANZ_433)", en: "ANZ 433 (ANZ_433)"),
        "device_settings_region_kz433": (ru: "Казахстан 433 (KZ_433)", en: "Kazakhstan 433 (KZ_433)"),
        "device_settings_region_kz863": (ru: "Казахстан 863 (KZ_863)", en: "Kazakhstan 863 (KZ_863)"),
        "device_settings_region_np": (ru: "Непал 865 (NP_865)", en: "Nepal 865 (NP_865)"),
        "device_settings_region_br": (ru: "Бразилия 902 (BR_902)", en: "Brazil 902 (BR_902)"),
        "device_settings_region_itu1_2m": (ru: "ITU 1 / amateur 2m (ITU1_2M)", en: "ITU 1 / amateur 2m (ITU1_2M)"),
        "device_settings_region_itu2_2m": (ru: "ITU 2 / amateur 2m (ITU2_2M)", en: "ITU 2 / amateur 2m (ITU2_2M)"),
        "device_settings_region_eu866": (ru: "Евросоюз 866 (EU_866)", en: "EU 866 (EU_866)"),
        "device_settings_region_eu874": (ru: "Евросоюз 874 (EU_874)", en: "EU 874 (EU_874)"),
        "device_settings_region_eu917": (ru: "Евросоюз 917 (EU_917)", en: "EU 917 (EU_917)"),
        "device_settings_region_eu868n": (ru: "Евросоюз 868 narrow (EU_N_868)", en: "EU 868 narrow (EU_N_868)"),
        "device_settings_region_itu3_2m": (ru: "ITU 3 / amateur 2m (ITU3_2M)", en: "ITU 3 / amateur 2m (ITU3_2M)"),
        "device_settings_region_itu1_70cm": (ru: "ITU 1 / amateur 70cm (ITU1_70CM)", en: "ITU 1 / amateur 70cm (ITU1_70CM)"),
        "device_settings_region_itu2_70cm": (ru: "ITU 2 / amateur 70cm (ITU2_70CM)", en: "ITU 2 / amateur 70cm (ITU2_70CM)"),

        // — Приложение —
        "app_welcome_hint": (ru: "Найдите и подключитесь к рации Meshtastic по Bluetooth, затем выберите узел в списке чатов.", en: "Find and connect to your Meshtastic radio over Bluetooth, then pick a node from the chat list."),
    ]
}

/// Короткая форма: `L("chat_load_older")`.
public func L(_ key: String) -> String { L10n.t(key) }

/// Формат с аргументами (printf-стиль): `L("alerts_battery_threshold", threshold)`
/// (`%ld` — Int; спеки сверяются с типами аргументов на вызовах).
public func L(_ key: String, _ args: CVarArg...) -> String { L10n.t(key, args) }
