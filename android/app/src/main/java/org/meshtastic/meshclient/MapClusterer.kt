package org.meshtastic.meshclient

import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.tan

/**
 * Сеточная кластеризация нод карты (ROADMAP 1.0.0 п.7: читаемость при
 * 145–250+ нодах). Вектор паритета: macOS `MapClustering.swift` +
 * тест MeshCTests — алгоритм и параметры 1:1 (тесты обеих сторон сверяют
 * одинаковые сценарии: MapClustererTest.kt ↔ testMapClustering).
 *
 * Фиксированная географическая сетка: ячейка = cellLon градусов (долгота;
 * ордината Меркатора — тот же размер ячейки, ячейки примерно квадратные на
 * экране). Сетка АБСОЛЮТНАЯ (floor(lon / cell)) — панорамирование не меняет
 * корзины (кластеры стабильны при пане); зум меняет cellLon → пересчёт
 * (камера «осела»). Ноды из excluded (своя/фокусная) не кластеризуются —
 * всегда одиночные и рисуются поверх кластеров (в конце списка). Ячейка с
 * ≥2 кластеризуемыми членами → кластер (центроид — среднее арифметическое
 * координат); одиночная ячейка — одиночная нода.
 */
object MapClusterer {

    /** Ячеек по видимой долготе (ячейка ~60–70 px на типовом экране).
        Паритет с macOS `MapClustering.cellsAcross`. */
    const val CELLS_ACROSS = 7

    /** Диаметр кружка кластера (dp) по тиру числа членов — паритет с
        macOS `clusterSize` (pt; dp == pt при 1:1 масштабе маркеров). */
    fun clusterSizeDp(count: Int): Int = when {
        count >= 50 -> 42
        count >= 10 -> 36
        else -> 30
    }

    /** Кластер: центроид (среднее координат членов) + члены. */
    data class Group(
        val centroidLat: Double,
        val centroidLon: Double,
        val members: List<MeshNode>,
    )

    /** Элемент отрисовки: одиночная нода или кластер. */
    sealed interface Item {
        data class Single(val node: MeshNode) : Item
        data class Cluster(val group: Group) : Item
    }

    /** Ордината Меркатора в градусах (Web Mercator; широта зажимается в
        ±85° — особенности проекции, как safeBox macOS). */
    fun mercYDeg(lat: Double): Double {
        val rad = Math.toRadians(lat.coerceIn(-85.0, 85.0))
        return Math.toDegrees(ln(tan(Math.PI / 4 + rad / 2)))
    }

    /** Корзина (bx, by) → uniq-ключ Long (bx/by влезает в Int32: при
        максимальном зуме lon/cellLon < 2^31 — паритет с macOS bucketKey). */
    fun bucketKey(bx: Int, by: Int): Long =
        (bx.toLong() shl 32) or (by.toLong() and 0xFFFFFFFFL)

    /**
     * Кластеризация: детерминированный порядок (корзины по возрастанию
     * ключа; excluded и ноды без позиции — одиночные в конце списка,
     * рисуются поверх кластеров).
     *
     * @param nodes ноды с позициями (вызывающий фильтрует «(0,0) = не задана»)
     * @param cellLon размер ячейки в градусах долготы (видимый span /
     *   [CELLS_ACROSS]); ≤ 0 — без кластеризации (все одиночные)
     * @param excluded номера нод, которые всегда остаются одиночными
     *   (своя нода / фокусная — паритет с macOS)
     */
    fun cluster(
        nodes: List<MeshNode>,
        cellLon: Double,
        excluded: Set<UInt> = emptySet(),
    ): List<Item> {
        if (cellLon <= 0.0) return nodes.map { Item.Single(it) }
        val buckets = HashMap<Long, MutableList<MeshNode>>()
        val singles = ArrayList<Item>()
        for (node in nodes) {
            if (node.num in excluded) {
                singles += Item.Single(node)
                continue
            }
            val lat = node.latitude
            val lon = node.longitude
            if (lat == null || lon == null) {
                singles += Item.Single(node)
                continue
            }
            val bx = floor(lon / cellLon).toInt()
            val by = floor(mercYDeg(lat) / cellLon).toInt()
            buckets.getOrPut(bucketKey(bx, by)) { mutableListOf() } += node
        }
        val result = ArrayList<Item>(buckets.size + singles.size)
        for (key in buckets.keys.sorted()) {
            val members = buckets.getValue(key)
            if (members.size >= 2) {
                val count = members.size.toDouble()
                result += Item.Cluster(
                    Group(
                        centroidLat = members.sumOf { it.latitude!! } / count,
                        centroidLon = members.sumOf { it.longitude!! } / count,
                        members = members,
                    ))
            } else {
                result += Item.Single(members[0])
            }
        }
        result += singles
        return result
    }
}