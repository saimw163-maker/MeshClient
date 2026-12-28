package org.meshtastic.meshclient

import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Шифрование файла БД at rest (ROADMAP долг D2 / «Хвосты ревью и долга»):
 * chats.db хранится как контейнер MCHDBE1, ключ — в AndroidKeyStore
 * (паритет с Keychain macOS — DbCipher.swift).
 *
 * Модель (паритет обеих платформ):
 * - персистентный файл chats.db — ЗАШИФРОВАННЫЙ контейнер;
 * - рабочий файл chats.db.work — открытый SQLite на время работы
 *   приложения (трейдoff без SQLCipher; документировано в ROADMAP);
 * - синхронизация (рабочий → контейнер) — после каждой точки записи.
 *
 * Формат контейнера (побайтовый паритет macOS ↔ Android; golden-вектор
 * в тестах обеих платформ):
 *   [0..7)    magic "MCHDBE1" (7 байт)
 *   [7..19)   nonce (12 байт, случайный на каждое шифрование)
 *   [19..n)   AES-256-GCM(файл SQLite): ciphertext + 16-байтный тег в хвосте
 */
interface DbCipher {
    /** Открытые байты → контейнер */
    fun encrypt(plain: ByteArray): ByteArray

    /** Контейнер → открытые байты (ошибка при битом теге/чужом ключе) */
    fun decrypt(container: ByteArray): ByteArray
}

/** Режим шифрования БД at rest (долг D2) — паритет с StoreEncryption.swift */
sealed class StoreEncryption {
    /** Ключ AES-256 в AndroidKeyStore (прод, дефолт) */
    object KeyStore : StoreEncryption()

    /** Инъектируемый шир (юнит-тесты D2: TestDbCipher) */
    data class Cipher(val cipher: DbCipher) : StoreEncryption()

    /** Без шифрования (юнит-тесты схемы/поиска — поведение как до D2) */
    object None : StoreEncryption()
}

class DbCipherException(message: String) : Exception(message)

/**
 * Контейнер MCHDBE1 — общий код продакшен- и тест-шифров. public —
 * проверка формата в юнит-тестах и паритет-векторы (DbContainer.swift).
 */
object DbContainer {
    val MAGIC: ByteArray = "MCHDBE1".toByteArray(Charsets.US_ASCII)

    private val SQLITE_HEADER: ByteArray =
        "SQLite format 3\u0000".toByteArray(Charsets.US_ASCII) // 16 байт

    fun isContainer(data: ByteArray): Boolean =
        data.size >= MAGIC.size && data.take(MAGIC.size) == MAGIC.toList()

    /** Открытый SQLite-файл — legacy для миграции на шифрование (данные до D2) */
    fun isPlaintextSqlite(data: ByteArray): Boolean =
        data.size >= SQLITE_HEADER.size &&
            data.take(SQLITE_HEADER.size) == SQLITE_HEADER.toList()

    fun seal(key: SecretKey, plain: ByteArray, nonce: ByteArray? = null): ByteArray {
        val iv = nonce ?: ByteArray(12).also { SecureRandom().nextBytes(it) }
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
            MAGIC + iv + cipher.doFinal(plain)
        } catch (e: Exception) {
            throw DbCipherException("шифрование не удалось: ${e.message}")
        }
    }

    fun open(key: SecretKey, container: ByteArray): ByteArray {
        if (!isContainer(container)) throw DbCipherException("файл не контейнер MCHDBE1")
        // Раскладка: magic(7) + nonce(12) + ciphertext+tag — смещения от
        // длины магии (не хардкод: «MCHDBE1» — 7 байт)
        val ivStart = MAGIC.size
        val iv = container.copyOfRange(ivStart, ivStart + 12)
        val ct = container.copyOfRange(ivStart + 12, container.size)
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
            cipher.doFinal(ct)
        } catch (e: DbCipherException) {
            throw e
        } catch (e: Exception) {
            throw DbCipherException("аутентификация GCM не прошла (битый тег или чужой ключ)")
        }
    }
}

/**
 * Продакшен-шифр Android: ключ AES-256 в AndroidKeyStore (алиас
 * «MeshClientChatsDbKey»; неэкспортируемый — живёт в TEE/secure element;
 * паритет с Keychain macOS). Ключ создаётся при первом шифровании.
 *
 * ВАЖНО (device-находки M32, 28.12):
 * 1. AndroidKeyStore НЕ разрешает caller-provided IV при шифровании GCM
 *    («Caller-provided IV not permitted») — IV генерирует сам keystore
 *    (защита от nonce reuse вызывающим кодом): init(ENCRYPT_MODE, key)
 *    БЕЗ GCMParameterSpec, IV читается через [Cipher.getIV] после doFinal
 *    и кладётся в контейнер. Дешифровка — с сохранённым IV через
 *    GCMParameterSpec (это разрешено).
 * 2. Провайдер "AndroidKeyStore" НЕ предоставляет сервис Cipher
 *    («Provider AndroidKeyStore does not provide AES/GCM/NoPadding») —
 *    Cipher берётся провайдером по умолчанию (Conscrypt/AndroidSSL),
 *    который делегирует криптографию keystore-ключу.
 * Раскладка контейнера не меняется: MAGIC + iv(12) + ciphertext+tag —
 * golden-вектор формата общий с macOS/TestDbCipher.
 * ВАЖНО 3: AndroidKeyStore недоступен в JVM-юнит-тестах — тесты
 * используют [TestDbCipher] (javax.crypto, тот же формат контейнера).
 */
class AndroidKeyStoreDbCipher(
    private val alias: String = "MeshClientChatsDbKey",
) : DbCipher {

    @Synchronized
    private fun loadOrCreateKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore")
        ks.load(null)
        (ks.getKey(alias, null) as? SecretKey)?.let { return it }
        // Генерация: AES-256-GCM, PURPOSE_ENCRYPT|DECRYPT (android.jar;
        // в JVM-тестах класс не загружается — тесты идут через TestDbCipher)
        val spec = android.security.keystore.KeyGenParameterSpec.Builder(
            alias,
            android.security.keystore.KeyProperties.PURPOSE_ENCRYPT or
                android.security.keystore.KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(android.security.keystore.KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(android.security.keystore.KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        val kg = javax.crypto.KeyGenerator.getInstance("AES", "AndroidKeyStore")
        kg.init(spec)
        return kg.generateKey()
    }

    override fun encrypt(plain: ByteArray): ByteArray {
        // Провайдер по умолчанию (AndroidKeyStore не даёт Cipher — см. KDoc);
        // IV НЕ передаётся (keystore запрещает caller-provided IV в
        // ENCRYPT_MODE) — генерирует keystore, читаем через cipher.iv
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, loadOrCreateKey())
            DbContainer.MAGIC + cipher.iv + cipher.doFinal(plain)
        } catch (e: Exception) {
            throw DbCipherException("шифрование не удалось: ${e.message}")
        }
    }

    override fun decrypt(container: ByteArray): ByteArray {
        if (!DbContainer.isContainer(container)) {
            throw DbCipherException("файл не контейнер MCHDBE1")
        }
        val ivStart = DbContainer.MAGIC.size
        val iv = container.copyOfRange(ivStart, ivStart + 12)
        val ct = container.copyOfRange(ivStart + 12, container.size)
        // Дешифровка с сохранённым IV (GCMParameterSpec) — разрешено
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, loadOrCreateKey(), GCMParameterSpec(128, iv))
            cipher.doFinal(ct)
        } catch (e: Exception) {
            throw DbCipherException("аутентификация GCM не прошла (битый тег или чужой ключ)")
        }
    }
}

/**
 * Тестовый шир (JVM-юнит-тесты D2): javax.crypto AES-256-GCM, ключ/nonce
 * инъектируемы — AndroidKeyStore в JVM-тестах недоступен. Формат контейнера
 * — тот же DbContainer (golden-вектор общий с macOS TestDbCipher).
 */
class TestDbCipher(
    key: SecretKey? = null,
    private val fixedNonce: ByteArray? = null,
) : DbCipher {

    private val key: SecretKey = key ?: run {
        val kg = KeyGenerator.getInstance("AES")
        kg.init(256)
        kg.generateKey()
    }

    override fun encrypt(plain: ByteArray): ByteArray = DbContainer.seal(key, plain, fixedNonce)

    override fun decrypt(container: ByteArray): ByteArray = DbContainer.open(key, container)
}

/** Атомарная запись файла (temp + rename в той же директории) */
internal fun File.writeAtomicBytes(data: ByteArray) {
    val tmp = File(absoluteFile.parentFile, name + ".tmp")
    tmp.writeBytes(data)
    if (!tmp.renameTo(this)) {
        // Запасной путь: copy + delete (rename может отказать на редких ФС)
        tmp.copyTo(this, overwrite = true)
        tmp.delete()
    }
}