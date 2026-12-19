package org.meshtastic.meshclient

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Bundle
import androidx.core.content.ContextCompat

/**
 * GPS телефона через системный LocationManager (без Google Play Services —
 * работает и на device без GApps). Запускается [MeshtasticService], когда
 * пользователь включает «GPS телефона для своей ноды» (Настройки → Координаты).
 *
 * Источники фиксов: GPS_PROVIDER (спутники) и NETWORK_PROVIDER (Wi-Fi/сотовые
 * — принимаются только при разумной точности, иначе позиция «улиты» по базовой
 * станции). Последний фикс отдаётся сразу при старте (getLastKnownLocation),
 * затем — обновлениями (requestLocationUpdates, ~2 с).
 *
 * Разрешение ACCESS_FINE_LOCATION проверяется на вызывающей стороне (UI);
 * здесь — защитная проверка (SecurityException иначе).
 */
class PhoneGpsLocator(private val context: Context) {

    private val lm = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
    private var listener: LocationListener? = null
    private var onFix: ((Double, Double, Float) -> Unit)? = null

    /** Геолокация включена системным переключателем? */
    val isLocationEnabled: Boolean
        get() {
            val mgr = lm ?: return false
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                mgr.isLocationEnabled
            } else {
                mgr.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                    mgr.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
            }
        }

    /** Запуск приёма фиксов. onFix — (широта, долгота, точность, м);
        onError — причина, по которой старт невозможен (нет разрешения /
        геолокация выключена). */
    fun start(onFix: (Double, Double, Float) -> Unit, onError: (String) -> Unit) {
        stop()
        this.onFix = onFix
        val mgr = lm
        if (mgr == null) {
            onError("Служба геолокации недоступна")
            return
        }
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            onError("Нет разрешения на геолокацию")
            return
        }
        if (!isLocationEnabled) {
            onError("Геолокация выключена (Настройки → Геолокация/Местоположение)")
            return
        }
        val providers = listOf(
            LocationManager.GPS_PROVIDER,
            LocationManager.NETWORK_PROVIDER,
        ).filter { p -> runCatching { mgr.isProviderEnabled(p) }.getOrDefault(false) }
        if (providers.isEmpty()) {
            onError("Геолокация выключена (Настройки → Геолокация/Местоположение)")
            return
        }

        // Последний фикс сразу — не ждём первого обновления
        for (p in providers) {
            runCatching { mgr.getLastKnownLocation(p) }.getOrNull()?.let { emit(it) }
        }

        val loc = object : LocationListener {
            override fun onLocationChanged(location: Location) = emit(location)
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
            @Deprecated("Deprecated in Java")
            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
        }
        listener = loc
        for (p in providers) {
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    mgr.requestLocationUpdates(p, 2_000L, 0f,
                        ContextCompat.getMainExecutor(context), loc)
                } else {
                    @Suppress("DEPRECATION")
                    mgr.requestLocationUpdates(p, 2_000L, 0f, loc)
                }
            }.onFailure { onError("Не удалось запустить GPS: ${it.message}") }
        }
        Diagnostics.log("PhoneGps: started, providers=$providers")
    }

    fun stop() {
        listener?.let { l -> runCatching { lm?.removeUpdates(l) } }
        listener = null
        onFix = null
        Diagnostics.log("PhoneGps: stopped")
    }

    private fun emit(location: Location) {
        val acc = if (location.hasAccuracy()) location.accuracy else Float.MAX_VALUE
        // Спутниковый фикс — всегда; сетевой (Wi-Fi/сотовый) — только при
        // разумной точности (иначе позиция «улиты» по вышке)
        val isGps = location.provider == LocationManager.GPS_PROVIDER
        if (!isGps && acc > 150f) return
        onFix?.invoke(location.latitude, location.longitude, location.accuracy)
    }
}