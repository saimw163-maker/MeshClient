import Foundation

/// Геометрия маршрута трассировки на карте (фича 2.4 плана 0.10.0).
/// Чистая функция — тестируется без сессии (MeshCTests); паритет с
/// Android TraceRoutePath.kt.
///
/// Семантика tracerouteRoute (MeshSession.applyTracerouteResponse): полный
/// хвост ответа TRACEROUTE_APP — [pkt_to → RouteDiscovery.route → pkt_from],
/// т.е. своя нода → промежуточные хопы → целевая нода; маршрут хранится на
/// целевой ноде. Первый элемент цепочки — своя нода, только если pkt_to != 0
/// (иначе цепочка начинается сразу с первого hop-а); целевая нода —
/// всегда последний элемент.
public enum TraceRoutePath {

    /// Точка цепочки маршрута с известной позицией.
    public struct Point {
        public let nodeNum: UInt32
        /// Позиция в цепочке (1-based) — для отладки/легенды.
        public let index: Int
        public let latitude: Double
        public let longitude: Double
        /// Номер бейджа «1», «2», … у промежуточного hop-а (nil у концов
        /// цепочки — своя нода и целевая — и у пропущенных hop-ов).
        /// Нумерация сохраняет порядок цепочки: если hop без позиции
        /// пропущен, номера продолжатся без смещения (пропуск виден в
        /// легенде «M без позиции»).
        public let badge: Int?
    }

    /// Построенная геометрия маршрута.
    public struct Path {
        /// Узлы цепочки с позициями в порядке цепочки (hop-ы без позиции
        /// пропущены в геометрии — координаты не выдумываются).
        public let points: [Point]
        /// Число промежуточных hop-ов (узлы цепочки без концов).
        public let hopCount: Int
        /// Число узлов цепочки без позиции (пропущены в геометрии,
        /// отражены в легенде).
        public let missingCount: Int
    }

    /// Строит геометрию маршрута по цепочке номер нод и известным позициям.
    /// nil — цепочка пуста (нет данных — карта рисует прежнюю прямую
    /// «своя—целевая»). positions: номер ноды → координаты; (0,0) считается
    /// «позиция не задана» (паритет с MeshNode.hasValidPosition).
    public static func build(route: [UInt32]?,
                             ownNodeNum: UInt32?,
                             positions: [UInt32: (lat: Double, lon: Double)]) -> Path? {
        guard let route, !route.isEmpty else { return nil }
        let lastIndex = route.count - 1
        var points: [Point] = []
        var missing = 0
        var hopCount = 0
        var hopOrdinal = 0
        for (i, num) in route.enumerated() {
            // Концы цепочки: целевая (последний элемент) и своя нода
            // (первый элемент — если он совпадает с нашей нодой).
            let isEndpoint = i == lastIndex
                || (i == 0 && ownNodeNum != nil && num == ownNodeNum)
            // Промежуточные хопы считаем независимо от наличия позиции
            // (легенда «N хопов»); номерация бейджей не смещается, если
            // hop без позиции пропущен в геометрии (см. Point.badge)
            if !isEndpoint {
                hopCount += 1
                hopOrdinal += 1
            }
            guard let pos = positions[num], !(pos.lat == 0 && pos.lon == 0) else {
                missing += 1
                continue
            }
            let badge = isEndpoint ? nil : hopOrdinal
            points.append(Point(nodeNum: num, index: i + 1,
                                latitude: pos.lat, longitude: pos.lon,
                                badge: badge))
        }
        return Path(points: points, hopCount: hopCount, missingCount: missing)
    }

    /// «1 хоп», «2 хопа», «5 хопов» (русское склонение; паритет с
    /// MeshSession.hopsText — она internal, для карты нужен свой доступ).
    public static func hopsWord(_ n: Int) -> String {
        let mod10 = n % 10, mod100 = n % 100
        if mod10 == 1 && mod100 != 11 { return "\(n) хоп" }
        if mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14) { return "\(n) хопа" }
        return "\(n) хопов"
    }

    /// Строка-легенда на карте: «Маршрут: N хоп(ов)» + «, M без позиции»,
    /// если часть hop-ов пропущена в геометрии. Без промежуточных hop-ов —
    /// «Маршрут: прямая связь» (паритет с Android TraceRoutePath.legend).
    public static func legend(hopCount: Int, missingCount: Int) -> String {
        var text = hopCount > 0 ? "Маршрут: \(hopsWord(hopCount))"
                                : "Маршрут: прямая связь"
        if missingCount > 0 { text += ", \(missingCount) без позиции" }
        return text
    }
}
