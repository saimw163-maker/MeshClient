import Foundation

/// Экспорт позиций нод (0.13.0 §3): GPX 1.1 / KML 2.2 для полевых
/// сценариев (Garmin, ручные карты, другие клиенты). Чистый слой
/// (только Foundation, без MeshSession/AppKit) — паритет с Android
/// NodePositionsExport.kt; векторы контракта — Tests/Scenarios/README.md
/// «Экспорт позиций нод».
///
/// Осознанные решения:
/// - ноды сортируются по номеру; ноды без позиции (включая нулевую
///   0/0 — семантика карты «позиция не задана») отсеивает вызывающий;
/// - время НЕ экспортируется (lastHeard — wall-clock; детерминированность
///   и паритет Swift/Java);
/// - координаты — 7 знаков после запятой (%.7f — паритет форматтеров
///   Swift/Java для значений сценариев).
public enum NodePositionsExport {

    /// Имя приложения в шапке экспорта (паритет с Android)
    public static let appName = "MeshClient"

    /// Одна нода в экспорте
    public struct Point {
        public var num: UInt32
        /// Человекочитаемое имя (displayName: имя или !hex)
        public var name: String
        public var latitude: Double   // градусы
        public var longitude: Double
        public var altitude: Int32?   // метры (nil — без высоты)

        public init(num: UInt32, name: String, latitude: Double, longitude: Double,
                    altitude: Int32? = nil) {
            self.num = num
            self.name = name
            self.latitude = latitude
            self.longitude = longitude
            self.altitude = altitude
        }
    }

    public enum Format: String, CaseIterable {
        case gpx
        case kml
    }

    /// Рекомендуемое имя файла (паритет с Android)
    public static func suggestedFilename(_ format: Format) -> String {
        "meshclient-positions.\(format.rawValue)"
    }

    /// ID ноды в формате !hex8 (паритет с ChatExport.nodeIDString)
    public static func nodeIDString(_ num: UInt32) -> String {
        String(format: "!%08x", num)
    }

    /// Координата — 7 знаков (паритет: Kotlin String.format Locale.US "%.7f")
    private static func coord(_ v: Double) -> String {
        String(format: "%.7f", v)
    }

    private static func xmlEscape(_ s: String) -> String {
        var out = s
        out = out.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        return out
    }

    /// GPX 1.1: по wpt на ноду (ele, name). Сортировка по номеру.
    public static func gpx(points: [Point]) -> Data {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += "<gpx version=\"1.1\" creator=\"\(appName)\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n"
        for p in points.sorted(by: { $0.num < $1.num }) {
            out += "  <wpt lat=\"\(coord(p.latitude))\" lon=\"\(coord(p.longitude))\">\n"
            if let alt = p.altitude {
                out += "    <ele>\(alt)</ele>\n"
            }
            out += "    <name>\(xmlEscape(p.name))</name>\n"
            out += "  </wpt>\n"
        }
        out += "</gpx>\n"
        return Data(out.utf8)
    }

    /// KML 2.2: по Placemark/Point на ноду (coordinates lon,lat[,alt]).
    public static func kml(points: [Point]) -> Data {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += "<kml xmlns=\"http://www.opengis.net/kml/2.2\">\n"
        out += "  <Document>\n"
        out += "    <name>\(appName) — позиции нод</name>\n"
        for p in points.sorted(by: { $0.num < $1.num }) {
            out += "    <Placemark>\n"
            out += "      <name>\(xmlEscape(p.name))</name>\n"
            var coords = "\(coord(p.longitude)),\(coord(p.latitude))"
            if let alt = p.altitude { coords += ",\(alt)" }
            out += "      <Point><coordinates>\(coords)</coordinates></Point>\n"
            out += "    </Placemark>\n"
        }
        out += "  </Document>\n"
        out += "</kml>\n"
        return Data(out.utf8)
    }

    public static func data(_ points: [Point], format: Format) -> Data {
        switch format {
        case .gpx: return gpx(points: points)
        case .kml: return kml(points: points)
        }
    }
}