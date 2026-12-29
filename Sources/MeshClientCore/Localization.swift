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
        // Остальные ключи — вынос UI-строк (см. 12-localization-design-0.16.0.md).
    ]
}

/// Короткая форма: `L("chat_load_older")`.
public func L(_ key: String) -> String { L10n.t(key) }

/// Формат с аргументами (printf-стиль): `L("chat_oversized", byteCount)`.
public func L(_ key: String, _ args: CVarArg...) -> String { L10n.t(key, args) }