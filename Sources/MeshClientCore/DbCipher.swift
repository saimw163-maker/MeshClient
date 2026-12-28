import Foundation
import CryptoKit
import Security

/// Шифрование файла БД at rest (ROADMAP долг D2 / «Хвосты ревью и долга»,
/// 0.14.x): chats.db хранится как зашифрованный контейнер MCHDBE1, ключ —
/// в Keychain (macOS) / AndroidKeyStore (Android — DbCipher.kt, паритет).
///
/// Модель (паритет обеих платформ):
/// - персистентный файл chats.db — ЗАШИФРОВАННЫЙ контейнер;
/// - рабочий файл chats.db.work — открытый SQLite на время работы
///   приложения (трейдoff без SQLCipher: открытая БД существует только
///   в сессии приложения; документировано в ROADMAP);
/// - синхронизация (рабочий → контейнер) — после каждой точки записи
///   (полная замена истории, телеметрия, heard-events) и при закрытии.
///
/// Формат контейнера (побайтовый паритет macOS ↔ Android; верифицируется
/// golden-вектором в тестах обеих платформ):
///   [0..7)    magic "MCHDBE1" (7 байт)
///   [7..19)   nonce (12 байт, случайный на каждое шифрование)
///   [19..n)   AES-256-GCM(файл SQLite): ciphertext + 16-байтный тег в хвосте
public protocol DbCipher {
    /// Открытые байты → контейнер
    func encrypt(_ plain: Data) throws -> Data
    /// Контейнер → открытые байты (ошибка при битом теге/чужом ключе)
    func decrypt(_ container: Data) throws -> Data
}

/// Режим шифрования БД at rest (долг D2)
public enum StoreEncryption {
    /// Ключ 32 байта в Keychain (прод, дефолт)
    case keychain
    /// Инъектируемый шир (юнит-тесты D2: TestDbCipher)
    case cipher(DbCipher)
    /// Без шифрования (юнит-тесты схемы/поиска — поведение как до D2)
    case none
}

/// Ошибки контейнера/ключа (диагностика; пользовательские тексты не показываем)
public enum DbCipherError: Error, CustomStringConvertible {
    case notContainer
    case authenticationFailed
    case keychain(OSStatus)
    case randomFailure

    public var description: String {
        switch self {
        case .notContainer: return "файл не контейнер MCHDBE1"
        case .authenticationFailed: return "аутентификация GCM не прошла (битый тег или чужой ключ)"
        case .keychain(let status): return "Keychain: статус \(status)"
        case .randomFailure: return "SecRandomCopyBytes не удался"
        }
    }
}

/// Контейнер MCHDBE1 — общий код продакшен- и тест-шифров. Формат:
/// magic(8) + AES.GCM.SealedBox.combined (nonce 12 + ciphertext + tag 16).
/// На Android тот же расклад (magic + nonce + ciphertext + tag) —
/// DbContainer.kt; golden-вектор формата общий. public — проверка формата
/// в юнит-тестах (MeshCTests) и паритет-векторы.
public enum DbContainer {
    public static let magicData = Data(Array("MCHDBE1".utf8))

    public static func isContainer(_ data: Data) -> Bool {
        data.count >= magicData.count && data.prefix(magicData.count) == magicData
    }

    /// Открытый SQLite-файл (заголовок «SQLite format 3\0») — legacy для
    /// миграции на шифрование (открытые данные до D2)
    public static func isPlaintextSqlite(_ data: Data) -> Bool {
        let header = Data(Array("SQLite format 3\u{00}".utf8)) // 16 байт
        return data.count >= header.count && data.prefix(header.count) == header
    }

    public static func seal(key: SymmetricKey, plain: Data,
                            nonce: AES.GCM.Nonce? = nil) throws -> Data {
        let box: AES.GCM.SealedBox
        do {
            if let nonce {
                box = try AES.GCM.seal(plain, using: key, nonce: nonce)
            } else {
                box = try AES.GCM.seal(plain, using: key)
            }
        } catch {
            throw DbCipherError.authenticationFailed
        }
        guard let combined = box.combined else { throw DbCipherError.authenticationFailed }
        return magicData + combined
    }

    public static func open(key: SymmetricKey, container: Data) throws -> Data {
        guard isContainer(container) else { throw DbCipherError.notContainer }
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(combined: container.dropFirst(magicData.count))
        } catch {
            throw DbCipherError.notContainer
        }
        do {
            return try AES.GCM.open(box, using: key)
        } catch {
            throw DbCipherError.authenticationFailed
        }
    }
}

/// Продакшен-шифр macOS: ключ 32 байта в Keychain (generic password,
/// service «MeshClient», account «chats-db-key», AfterFirstUnlock).
/// Ключ создаётся при первом шифровании; далее — тот же (данные читаются
/// между запусками). Ключ не экспортируется наружу (Keychain — хранилище
/// платформы; паритет: AndroidKeyStore-ключ Android тоже неэкспортируемый).
public final class KeychainDbCipher: DbCipher {
    private let service = "MeshClient"
    private let account = "chats-db-key"
    private var cachedKey: SymmetricKey?

    public init() {}

    private func loadOrCreateKey() throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        guard status == errSecItemNotFound else {
            throw DbCipherError.keychain(status)
        }
        // Ключа нет — создаём (32 случайных байта)
        var keyBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes) == errSecSuccess else {
            throw DbCipherError.randomFailure
        }
        let keyData = Data(keyBytes)
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw DbCipherError.keychain(addStatus)
        }
        let key = SymmetricKey(data: keyData)
        cachedKey = key
        return key
    }

    public func encrypt(_ plain: Data) throws -> Data {
        try DbContainer.seal(key: try loadOrCreateKey(), plain: plain)
    }

    public func decrypt(_ container: Data) throws -> Data {
        try DbContainer.open(key: try loadOrCreateKey(), container: container)
    }
}

/// Тестовый шир (юнит-тесты): ключ/nonce инъектируемы — Keychain в
/// тест-процессе недоступен/недетерминирован. Формат контейнера — тот же
/// DbContainer (golden-вектор формата общий с Android TestDbCipher).
public final class TestDbCipher: DbCipher {
    private let key: SymmetricKey
    private let fixedNonce: AES.GCM.Nonce?

    public init(key: SymmetricKey? = nil, nonce: AES.GCM.Nonce? = nil) {
        self.key = key ?? SymmetricKey(size: .bits256)
        self.fixedNonce = nonce
    }

    public func encrypt(_ plain: Data) throws -> Data {
        try DbContainer.seal(key: key, plain: plain, nonce: fixedNonce)
    }

    public func decrypt(_ container: Data) throws -> Data {
        try DbContainer.open(key: key, container: container)
    }
}