package org.meshtastic.meshclient

/**
 * Геометрия маршрута трассировки на карте (фича 2.4 плана 0.10.0).
 * Чистая функция — тестируется без JNI/сессии (TraceRoutePathTest);
 * паритет с macOS TraceRoutePath.swift.
 *
 * Семантика tracerouteRoute (MeshSession.applyTracerouteResponse): полный
 * хвост ответа TRACEROUTE_APP — [pkt_to → RouteDiscovery.route → pkt_from],
 * т.е. своя нода → промежуточные хопы → целевая нода; маршрут хранится на
 * целевой ноде. Первый элемент цепочки — своя нода, только если pkt_to != 0
 * (иначе цепочка начинается сразу с первого hop-а); целевая нода —
 * всегда последний элемент.
 */
object TraceRoutePath {

    /** Точка цепочки маршрута с известной позицией. */
    data class Point(
        val nodeNum: UInt,
        /** Позиция в цепочке (1-based) — для отладки/легенды. */
        val index: Int,
        val latitude: Double,
        val longitude: Double,
        /**
         * Номер бейджа «1», «2», … у промежуточного hop-а (null у концов
         * цепочки — своя нода и целевая). Нумерация сохраняет порядок
         * цепочки: если hop без позиции пропущен, номера продолжатся без
         * смещения (пропуск виден в легенде «M без позиции»).
         */
        val badge: Int?,
    )

    /** Построенная геометрия маршрута. */
    data class Path(
        /**
         * Узлы цепочки с позициями в порядке цепочки (hop-ы без позиции
         * пропущены в геометрии — координаты не выдумываются).
         */
        val points: List<Point>,
        /** Число промежуточных hop-ов (узлы цепочки без концов). */
        val hopCount: Int,
        /** Число узлов цепочки без позиции (пропущены в геометрии,
            отражены в легенде). */
        val missingCount: Int,
    )

    /**
     * Строит геометрию маршрута по цепочке номер нод и известным позициям.
     * null — цепочка пуста (нет данных — карта рисует прежнюю прямую
     * «своя—целевая»). positions: номер ноды → координаты; (0,0) считается
     * «позиция не задана» (паритет с MeshNode.hasValidPosition).
     */
    fun build(
        route: List<UInt>?,
        ownNodeNum: UInt?,
        positions: Map<UInt, Pair<Double, Double>>,
    ): Path? {
        val r = route ?: return null
        if (r.isEmpty()) return null
        val lastIndex = r.size - 1
        val points = mutableListOf<Point>()
        var missing = 0
        var hopCount = 0
        var hopOrdinal = 0
        for ((i, num) in r.withIndex()) {
            // Концы цепочки: целевая (последний элемент) и своя нода
            // (первый элемент — если он совпадает с нашей нодой).
            val isEndpoint = i == lastIndex
                || (i == 0 && ownNodeNum != null && num == ownNodeNum)
            // Промежуточные хопы считаем независимо от наличия позиции
            // (легенда «N хопов»); нумерация бейджей не смещается, если
            // hop без позиции пропущен в геометрии (см. Point.badge)
            if (!isEndpoint) {
                hopCount += 1
                hopOrdinal += 1
            }
            val pos = positions[num]
            if (pos == null || (pos.first == 0.0 && pos.second == 0.0)) {
                missing += 1
                continue
            }
            val badge = if (isEndpoint) null else hopOrdinal
            points.add(
                Point(
                    nodeNum = num,
                    index = i + 1,
                    latitude = pos.first,
                    longitude = pos.second,
                    badge = badge,
                ),
            )
        }
        return Path(points = points, hopCount = hopCount, missingCount = missing)
    }

    /** «1 хоп», «2 хопа», «5 хопов» (русское склонение; паритет с
        MeshSession.hopsText — она private, для карты нужен свой доступ). */
    fun hopsWord(n: Int): String {
        val mod10 = n % 10
        val mod100 = n % 100
        if (mod10 == 1 && mod100 != 11) return "$n хоп"
        if (mod10 in 2..4 && (mod100 < 12 || mod100 > 14)) return "$n хопа"
        return "$n хопов"
    }

    /**
     * Строка-легенда на карте: «Маршрут: N хоп(ов)» + «, M без позиции»,
     * если часть hop-ов пропущена в геометрии. Без промежуточных hop-ов —
     * «Маршрут: прямая связь» (паритет с macOS TraceRoutePath.legend).
     */
    fun legend(hopCount: Int, missingCount: Int): String {
        val text = if (hopCount > 0) "Маршрут: ${hopsWord(hopCount)}"
        else "Маршрут: прямая связь"
        return if (missingCount > 0) "$text, $missingCount без позиции" else text
    }
}
