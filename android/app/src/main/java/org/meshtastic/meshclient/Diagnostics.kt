package org.meshtastic.meshclient

import android.content.Context
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Файловая диагностика (порт Diagnostics.swift):
 * logcat + файл в filesDir/logs/diagnostics.log + слушатели для UI.
 */
object Diagnostics {
    private var logFile: File? = null
    private val listeners = mutableListOf<(String) -> Unit>()
    private val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
        timeZone = java.util.TimeZone.getTimeZone("UTC")
    }

    /** SimpleDateFormat и appendText не thread-safe: log() вызываются из
     *  BLE-потока и main-лоопера; без блокировки строки лога рвутся и
     *  перемешиваются (наблюдено в diagnostics.log) */
    private val lock = Any()

    fun init(context: Context) {
        val dir = File(context.filesDir, "logs")
        dir.mkdirs()
        logFile = File(dir, "diagnostics.log")
    }

    /** Путь к файлу журнала (null — до init) */
    fun logFile(): File? = logFile

    /** Хвост журнала для UI: последние maxLines строк. Читается хвост
     *  ≤512 КБ (файл может расти без ротации), первая (возможно обрезанная)
     *  строка отбрасывается. Порт чтения хвоста DiagnosticsLogView.swift */
    fun tailLines(maxLines: Int = 800): String {
        val f = logFile ?: return "(журнал не инициализирован)"
        return try {
            val raf = java.io.RandomAccessFile(f, "r")
            val len = raf.length()
            val chunk = minOf(len, 512 * 1024L).toInt()
            raf.seek(len - chunk)
            val bytes = ByteArray(chunk)
            raf.readFully(bytes)
            raf.close()
            var text = String(bytes, Charsets.UTF_8)
            if (chunk < len) {
                val nl = text.indexOf('\n')
                if (nl >= 0) text = text.substring(nl + 1)
            }
            text.split('\n').takeLast(maxLines).joinToString("\n")
        } catch (_: Exception) {
            "(журнал недоступен: ${f.absolutePath})"
        }
    }

    fun addListener(listener: (String) -> Unit) {
        synchronized(listeners) { listeners.add(listener) }
    }

    fun removeListener(listener: (String) -> Unit) {
        synchronized(listeners) { listeners.remove(listener) }
    }

    fun log(message: String) {
        val line = synchronized(lock) { "[${fmt.format(Date())}] $message" }
        Log.i("MeshClient", message)
        try {
            synchronized(lock) { logFile?.appendText(line + "\n") }
        } catch (_: Exception) {
            // диагностика не должна ронять приложение
        }
        val snapshot = synchronized(listeners) { listeners.toList() }
        snapshot.forEach { it(line) }
    }
}
