package org.meshtastic.meshclient

import java.util.Locale

/**
 * Экспорт позиций нод (0.13.0 §3) — паритет с macOS
 * NodePositionsExport.swift (MeshClientCore). GPX 1.1 / KML 2.2 для
 * полевых сценариев (Garmin, ручные карты). Векторы контракта —
 * Tests/Scenarios/README.md «Экспорт позиций нод»; тесты с одинаковыми
 * векторами: MeshCTests testNodePositionsExport ↔ NodePositionsExportTest.
 *
 * Осознанные решения (паритет с macOS):
 * - ноды сортируются по номеру; ноды без позиции отсеивает вызывающий;
 * - время НЕ экспортируется (детерминированность и паритет);
 * - координаты — 7 знаков (%.7f, Locale.US).
 */
object NodePositionsExport {

    /** Имя приложения в шапке экспорта (паритет с macOS). */
    const val appName = "MeshClient"

    /** Одна нода в экспорте. */
    data class Point(
        val num: UInt,
        /** Человекочитаемое имя (displayName: имя или !hex). */
        val name: String,
        val latitude: Double,
        val longitude: Double,
        val altitude: Int? = null,
    )

    enum class Format { GPX, KML }

    /** Рекомендуемое имя файла (паритет с macOS). */
    fun suggestedFilename(format: Format): String =
        "meshclient-positions." + format.name.lowercase(Locale.US)

    /** ID ноды в формате !hex8 (паритет с ChatExport.nodeIDString). */
    fun nodeIDString(num: UInt): String = String.format(Locale.US, "!%08x", num.toLong())

    /** Координата — 7 знаков (паритет: Swift String(format: "%.7f")). */
    private fun coord(v: Double): String = String.format(Locale.US, "%.7f", v)

    private fun xmlEscape(s: String): String = s
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace("\"", "&quot;")

    /** GPX 1.1: по wpt на ноду (ele, name). Сортировка по номеру. */
    fun gpx(points: List<Point>): ByteArray {
        val sb = StringBuilder()
        sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
        sb.append("<gpx version=\"1.1\" creator=\"").append(appName)
            .append("\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n")
        for (p in points.sortedBy { it.num }) {
            sb.append("  <wpt lat=\"").append(coord(p.latitude))
                .append("\" lon=\"").append(coord(p.longitude)).append("\">\n")
            if (p.altitude != null) sb.append("    <ele>").append(p.altitude).append("</ele>\n")
            sb.append("    <name>").append(xmlEscape(p.name)).append("</name>\n")
            sb.append("  </wpt>\n")
        }
        sb.append("</gpx>\n")
        return sb.toString().toByteArray(Charsets.UTF_8)
    }

    /** KML 2.2: по Placemark/Point на ноду (coordinates lon,lat[,alt]). */
    fun kml(points: List<Point>): ByteArray {
        val sb = StringBuilder()
        sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
        sb.append("<kml xmlns=\"http://www.opengis.net/kml/2.2\">\n")
        sb.append("  <Document>\n")
        sb.append("    <name>").append(appName).append(" — позиции нод</name>\n")
        for (p in points.sortedBy { it.num }) {
            sb.append("    <Placemark>\n")
            sb.append("      <name>").append(xmlEscape(p.name)).append("</name>\n")
            val coords = StringBuilder().append(coord(p.longitude)).append(",").append(coord(p.latitude))
            if (p.altitude != null) coords.append(",").append(p.altitude)
            sb.append("      <Point><coordinates>").append(coords).append("</coordinates></Point>\n")
            sb.append("    </Placemark>\n")
        }
        sb.append("  </Document>\n")
        sb.append("</kml>\n")
        return sb.toString().toByteArray(Charsets.UTF_8)
    }

    fun bytes(points: List<Point>, format: Format): ByteArray = when (format) {
        Format.GPX -> gpx(points)
        Format.KML -> kml(points)
    }
}