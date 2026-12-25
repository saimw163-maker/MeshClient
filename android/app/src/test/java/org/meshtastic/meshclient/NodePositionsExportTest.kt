package org.meshtastic.meshclient

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Экспорт позиций нод (0.13.0 §3) — векторы паритета с MeshCTests
 * testNodePositionsExport (контракт: Tests/Scenarios/README.md
 * «Экспорт позиций нод»): GPX/KML должны совпадать побайтово с macOS
 * NodePositionsExport.
 */
class NodePositionsExportTest {

    private val pts = listOf(
        NodePositionsExport.Point(999u, "Тест-нода (!000003e7)", 53.24431, 50.18583, 150),
        NodePositionsExport.Point(555u, "Ретранслятор (!0000022b)", 53.25, 50.2),
    )

    private val gpxExpected =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
        "<gpx version=\"1.1\" creator=\"MeshClient\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n" +
        "  <wpt lat=\"53.2500000\" lon=\"50.2000000\">\n" +
        "    <name>Ретранслятор (!0000022b)</name>\n" +
        "  </wpt>\n" +
        "  <wpt lat=\"53.2443100\" lon=\"50.1858300\">\n" +
        "    <ele>150</ele>\n" +
        "    <name>Тест-нода (!000003e7)</name>\n" +
        "  </wpt>\n" +
        "</gpx>\n"

    private val kmlExpected =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
        "<kml xmlns=\"http://www.opengis.net/kml/2.2\">\n" +
        "  <Document>\n" +
        "    <name>MeshClient — позиции нод</name>\n" +
        "    <Placemark>\n" +
        "      <name>Ретранслятор (!0000022b)</name>\n" +
        "      <Point><coordinates>50.2000000,53.2500000</coordinates></Point>\n" +
        "    </Placemark>\n" +
        "    <Placemark>\n" +
        "      <name>Тест-нода (!000003e7)</name>\n" +
        "      <Point><coordinates>50.1858300,53.2443100,150</coordinates></Point>\n" +
        "    </Placemark>\n" +
        "  </Document>\n" +
        "</kml>\n"

    @Test
    fun testGpxExact() {
        assertEquals(gpxExpected, String(NodePositionsExport.gpx(pts), Charsets.UTF_8))
        // Порядок входа не важен (сортировка по num)
        assertEquals(gpxExpected,
            String(NodePositionsExport.gpx(listOf(pts[1], pts[0])), Charsets.UTF_8))
    }

    @Test
    fun testKmlExact() {
        assertEquals(kmlExpected, String(NodePositionsExport.kml(pts), Charsets.UTF_8))
    }

    @Test
    fun testXmlEscaping() {
        val esc = String(NodePositionsExport.gpx(listOf(
            NodePositionsExport.Point(1u, "a&b<c>\"d", 0.0, 0.0),
        )), Charsets.UTF_8)
        assertTrue("xml-экранирование name", esc.contains("<name>a&amp;b&lt;c&gt;&quot;d</name>"))
    }

    @Test
    fun testFilenamesAndNodeID() {
        assertEquals("meshclient-positions.gpx",
            NodePositionsExport.suggestedFilename(NodePositionsExport.Format.GPX))
        assertEquals("meshclient-positions.kml",
            NodePositionsExport.suggestedFilename(NodePositionsExport.Format.KML))
        assertEquals("!000003e7", NodePositionsExport.nodeIDString(999u))
    }
}