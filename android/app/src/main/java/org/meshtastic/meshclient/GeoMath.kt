package org.meshtastic.meshclient

import java.util.Locale
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Гео-вычисления для нод (порт GeoMath.swift): расстояние и пеленг между
 * координатами (haversine, сферическая аппроксимация Земли — точности
 * достаточно для mesh-сетей).
 */
object GeoMath {
    /** Средний радиус Земли, км */
    const val EARTH_RADIUS_KM = 6371.0088

    /** Расстояние между двумя точками (км, haversine) */
    fun distanceKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double {
        val p1 = Math.toRadians(lat1)
        val p2 = Math.toRadians(lat2)
        val dp = Math.toRadians(lat2 - lat1)
        val dl = Math.toRadians(lon2 - lon1)
        val a = sin(dp / 2).pow(2) + cos(p1) * cos(p2) * sin(dl / 2).pow(2)
        return 2 * EARTH_RADIUS_KM * atan2(sqrt(a), sqrt(1 - a))
    }

    /** Начальный пеленг от точки 1 к точке 2 (градусы, 0 = север, по часовой) */
    fun bearingDeg(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double {
        val p1 = Math.toRadians(lat1)
        val p2 = Math.toRadians(lat2)
        val dl = Math.toRadians(lon2 - lon1)
        val y = sin(dl) * cos(p2)
        val x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
        val deg = Math.toDegrees(atan2(y, x))
        return (deg + 360) % 360
    }

    /** Пеленг в 8-пунктовую русскую розу ветров («С», «СВ», «В», «ЮВ», «Ю», «ЮЗ», «З», «СЗ») */
    fun compassRussian(deg: Double): String {
        val dirs = arrayOf("С", "СВ", "В", "ЮВ", "Ю", "ЮЗ", "З", "СЗ")
        val idx = (((deg + 22.5) % 360) / 45).toInt()
        return dirs[idx % 8]
    }

    /** Человекочитаемое расстояние: «850 m» / «12.4 km» */
    fun distanceText(km: Double): String {
        if (km < 1) return "${Math.round(km * 1000)} m"
        return String.format(Locale.US, "%.1f km", km)
    }
}
