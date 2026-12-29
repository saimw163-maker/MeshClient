package org.meshtastic.meshclient

import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import java.io.File

/**
 * Шов исполнения SQL (Тир 3 / A3: ChatStore на SQLite).
 *
 * Абстракция над исполнителем SQL, чтобы одна и та же SQL-логика ChatStore
 * работала и в проде на Android (framework [SQLiteDatabase] — открытие по пути,
 * Context не нужен), и в JVM-юнит-тестах (sqlite-jdbc — настоящий SQLite без
 * Android-фреймворка, который в JVM-тестах заглушён). Зависит от тестового
 * артефакта org.xerial:sqlite-jdbc (testImplementation — в APK не попадает).
 *
 * Значения строк: Long (INTEGER), Double (REAL), String (TEXT), ByteArray
 * (BLOB), null (NULL) — единый формат для обоих бэкендов (Android
 * Cursor.getType / JDBC getObject). BLOB — офлайн-очередь отправки
 * (0.15.0 §3): закодированный ToRadio целиком.
 *
 * public — шов торчит в публичном конструкторе ChatStore(file, backendFactory)
 * (тесты передают фабрику JdbcSqlBackend — открывается на подготовленном
 * пути: рабочий файл в режимах шифрования at rest, долг D2); паритет с
 * macOS MeshtasticTransport (public protocol).
 */
interface SqlBackend {
    /** Оператор без параметров (DDL, DELETE без WHERE и т.п.). */
    fun exec(sql: String)

    /** Параметризованный оператор (INSERT/UPDATE/DELETE) — bind, не конкатенация. */
    fun run(sql: String, args: List<Any?>)

    /** SELECT — построчный колбэк [row] (список значений строки).
     *  Ограничение (расхождение с JdbcSqlBackend): rawQuery(selectionArgs) не
     *  принимает NULL — null-аргументы биндятся пустой строкой. Текущие запросы
     *  ChatStore null не передают; при появлении потребности — compileStatement
     *  + bindNull (как в [run]). */
    fun query(sql: String, args: List<Any?>, row: (List<Any?>) -> Unit)

    /**
     * Транзакция: [block] выполняется атомарно (успех → commit, исключение →
     * rollback). Пакетные записи (writeAll/migration) — под транзакцией:
     * crash во время записи не оставляет частичного состояния.
     */
    fun transaction(block: () -> Unit)

    fun close()
}

/**
 * Прод-бэкенд: Android framework SQLite. Открытие по пути файла
 * (SQLiteDatabase.openDatabase — Context не требуется). compileStatement +
 * bind для параметризованных запросов (защита от инъекций в тексте сообщений);
 * rawQuery для SELECT (selectionArgs — текст, column affinity конвертирует
 * INTEGER/REAL; запросы ChatStore — по conv_key/key TEXT или без аргументов).
 */
internal fun openAndroidSqlBackend(dbFile: File): SqlBackend {
    // openOrCreateDatabase — канонический «создать или открыть»: файл
    // создаётся, если его ещё нет (первый запуск после обновления на SQLite).
    // ВАЖНО: openDatabase(..., OPEN_READWRITE) для несуществующего файла
    // бросает SQLiteCantOpenDatabaseException (SQLITE_CANTOPEN_ENOENT) —
    // публичного флага OPEN_CREATE у framework нет (старый WIP-вариант
    // «OPEN_READWRITE or OPEN_CREATE» не компилировался)
    val db = SQLiteDatabase.openOrCreateDatabase(dbFile.absolutePath, null)
    return object : SqlBackend {
        override fun exec(sql: String) {
            db.execSQL(sql)
        }

        override fun run(sql: String, args: List<Any?>) {
            // stmt.use: SQLiteStatement наследуется от SQLiteClosable, который
            // implements Closeable (финализатора в иерархии НЕТ — проверено
            // javap по android-35 android.jar). Незакрытый statement держит
            // нативный sqlite3_stmt до закрытия соединения — persist() идёт на
            // каждое сообщение/ACK/реакцию, нативная память росла бы
            // неограниченно (ревью 0.11.0, finding 1).
            db.compileStatement(sql).use { stmt ->
                args.forEachIndexed { i, a ->
                    when (a) {
                        null -> stmt.bindNull(i + 1)
                        is Long -> stmt.bindLong(i + 1, a)
                        is Double -> stmt.bindDouble(i + 1, a)
                        is String -> stmt.bindString(i + 1, a)
                        is Boolean -> stmt.bindLong(i + 1, if (a) 1L else 0L)
                        is ByteArray -> stmt.bindBlob(i + 1, a)
                        else -> stmt.bindString(i + 1, a.toString())
                    }
                }
                stmt.execute()
            }
        }

        override fun query(sql: String, args: List<Any?>, row: (List<Any?>) -> Unit) {
            val cursor = db.rawQuery(sql, args.map { it?.toString() ?: "" }.toTypedArray())
            cursor.use { c ->
                val cols = c.columnCount
                while (c.moveToNext()) {
                    val values = ArrayList<Any?>(cols)
                    for (col in 0 until cols) {
                        values.add(
                            when (c.getType(col)) {
                                Cursor.FIELD_TYPE_INTEGER -> c.getLong(col)
                                Cursor.FIELD_TYPE_FLOAT -> c.getDouble(col)
                                Cursor.FIELD_TYPE_NULL -> null
                                Cursor.FIELD_TYPE_BLOB -> c.getBlob(col)
                                else -> c.getString(col)
                            })
                    }
                    row(values)
                }
            }
        }

        override fun transaction(block: () -> Unit) {
            db.beginTransaction()
            try {
                block()
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
        }

        override fun close() {
            db.close()
        }
    }
}
