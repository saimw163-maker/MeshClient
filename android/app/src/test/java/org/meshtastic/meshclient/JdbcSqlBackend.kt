package org.meshtastic.meshclient

import java.io.File
import java.sql.DriverManager
import java.sql.PreparedStatement
import java.sql.Types

/**
 * Тест-бэкенд SqlBackend: sqlite-jdbc — настоящий SQLite в JVM-юнит-тестах
 * (Android framework SQLite в JVM-тестах заглушён). Тестовая зависимость
 * (testImplementation org.xerial:sqlite-jdbc) — в APK не попадает.
 *
 * Значения строк нормализуются к формату AndroidSqlBackend: Long (INTEGER),
 * Double (REAL), String (TEXT), ByteArray (BLOB — офлайн-очередь, 0.15.0 §3),
 * null (NULL) — по JDBC-типу колонки (rs.metaData.getColumnType), а не
 * rs.getObject (тип у драйвера не гарантирован).
 */
internal class JdbcSqlBackend(private val conn: java.sql.Connection) : SqlBackend {

    companion object {
        /** Открыть SQLite-соединение для файла (JVM-тесты). */
        fun open(dbFile: File): JdbcSqlBackend {
            val conn = DriverManager.getConnection("jdbc:sqlite:${dbFile.absolutePath}")
            return JdbcSqlBackend(conn)
        }
    }

    override fun exec(sql: String) {
        conn.createStatement().use { it.execute(sql) }
    }

    override fun run(sql: String, args: List<Any?>) {
        conn.prepareStatement(sql).use { stmt ->
            bind(stmt, args)
            stmt.executeUpdate()
        }
    }

    override fun query(sql: String, args: List<Any?>, row: (List<Any?>) -> Unit) {
        conn.prepareStatement(sql).use { stmt ->
            bind(stmt, args)
            stmt.executeQuery().use { rs ->
                val meta = rs.metaData
                val cols = meta.columnCount
                val types = Array(cols) { meta.getColumnType(it + 1) }
                while (rs.next()) {
                    val values = ArrayList<Any?>(cols)
                    for (col in 1..cols) {
                        values.add(
                            when (types[col - 1]) {
                                Types.INTEGER, Types.BIGINT, Types.SMALLINT, Types.TINYINT -> {
                                    val v = rs.getLong(col); if (rs.wasNull()) null else v
                                }
                                Types.REAL, Types.DOUBLE, Types.FLOAT -> {
                                    val v = rs.getDouble(col); if (rs.wasNull()) null else v
                                }
                                // BLOB — офлайн-очередь отправки (0.15.0 §3)
                                Types.BLOB, Types.VARBINARY, Types.LONGVARBINARY -> {
                                    val v = rs.getBytes(col); if (rs.wasNull()) null else v
                                }
                                // TEXT (+ NULL: getString → null)
                                else -> rs.getString(col)
                            })
                    }
                    row(values)
                }
            }
        }
    }

    override fun transaction(block: () -> Unit) {
        val prev = conn.autoCommit
        conn.autoCommit = false
        try {
            block()
            conn.commit()
        } catch (e: Exception) {
            conn.rollback()
            throw e
        } finally {
            conn.autoCommit = prev
        }
    }

    override fun close() {
        conn.close()
    }

    private fun bind(stmt: PreparedStatement, args: List<Any?>) {
        args.forEachIndexed { i, a ->
            when (a) {
                null -> stmt.setNull(i + 1, Types.NULL)
                is Long -> stmt.setLong(i + 1, a)
                is Double -> stmt.setDouble(i + 1, a)
                is String -> stmt.setString(i + 1, a)
                is Boolean -> stmt.setLong(i + 1, if (a) 1L else 0L)
                is ByteArray -> stmt.setBytes(i + 1, a)
                else -> stmt.setString(i + 1, a.toString())
            }
        }
    }
}

/**
 * ChatStore на sqlite-jdbc (настоящий SQLite в JVM) — для юнит-тестов.
 * Путь к БД — зеркало прод-вывода в ChatStore (chats.json → chats.db рядом).
 */
internal fun jdbcChatStore(jsonFile: File): ChatStore {
    // Юнит-тесты: БД без шифрования at rest (долг D2) — поведение как до D2
    // (AndroidKeyStore в JVM-тестах недоступен); D2-тесты передают
    // StoreEncryption.Cipher(TestDbCipher()) явно. Фабрика открывается на
    // подготовленном пути ChatStore (после prepareDbFile)
    return ChatStore(jsonFile, { JdbcSqlBackend.open(it) }, StoreEncryption.None)
}