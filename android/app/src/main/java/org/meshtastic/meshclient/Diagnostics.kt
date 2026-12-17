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
