package org.meshtastic.meshclient

import java.util.Locale
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.log10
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

    /**
     * Грубая оценка дальности ноды по RSSI её пакета (логарифмическая
     * модель затухания, log-distance path loss; порт GeoMath.swift).
     *
     * Модель: PL(d) = PL(d₀) + 10·n·log10(d/d₀), где d₀ = 1 км, а
     * PL(1 км) — потери в свободном пространстве FSPL(1 км) =
     * 32.44 + 20·log10(f_MHz) дБ. Отсюда:
     *   d(км) = 10^((Ptx − RSSI − 32.44 − 20·log10(f)) / (10·n)).
     *
     * Допущения (известных точно нет — оценка намеренно грубая):
     * - txPowerDbm — мощность передатчика ноды. Типичное значение по
     *   умолчанию Meshtastic (+17 дБм); у реальной ноды может отличаться
     *   (настройка tx_power LoRa) — ошибка мощности прямо сдвигает оценку;
     * - pathLossExponent n — показатель затухания среды: 2 = свободное
     *   пространство, 2.7–3.5 = реальная местность для LoRa (город/лес);
     * - frequencyMhz — частота канала (EU_868 ≈ 869.5 по умолчанию).
     *
     * Точность порядка ±50–100% — для оценки дальности «на глаз»
     * (используется в панели ноды вместе с точным GPS-расстоянием haversine).
     */
    fun estimatedDistanceKmFromRssi(
        rssiDbm: Double,
        txPowerDbm: Double = 17.0,
        pathLossExponent: Double = 3.0,
        frequencyMhz: Double = 869.5,
    ): Double {
        val exponent = (txPowerDbm - rssiDbm - 32.44 - 20 * log10(frequencyMhz)) /
            (10 * pathLossExponent)
        return 10.0.pow(exponent)
    }
}
