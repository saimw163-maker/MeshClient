import Foundation

/// Гео-вычисления для нод: расстояние и пеленг между координатами
/// (haversine, сферическая аппроксимация Земли — точности достаточно для
/// mesh-сетей). Public — для юнит-тестов (MeshCTests) и UI (расстояние
/// в панели ноды, сортировка списка по расстоянию). Паритет: GeoMath.kt.
public enum GeoMath {
    /// Средний радиус Земли, км
    static let earthRadiusKm = 6371.0088

    /// Расстояние между двумя точками (км, haversine)
    public static func distanceKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let p1 = lat1 * Double.pi / 180
        let p2 = lat2 * Double.pi / 180
        let dp = (lat2 - lat1) * Double.pi / 180
        let dl = (lon2 - lon1) * Double.pi / 180
        let a = sin(dp / 2) * sin(dp / 2)
            + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * earthRadiusKm * atan2(sqrt(a), sqrt(1 - a))
    }

    /// Начальный пеленг от точки 1 к точке 2 (градусы, 0 = север, по часовой)
    public static func bearingDeg(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let p1 = lat1 * Double.pi / 180
        let p2 = lat2 * Double.pi / 180
        let dl = (lon2 - lon1) * Double.pi / 180
        let y = sin(dl) * cos(p2)
        let x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
        let deg = atan2(y, x) * 180 / Double.pi
        return (deg + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Пеленг в 8-пунктовую русскую розу ветров («С», «СВ», «В», «ЮВ», «Ю», «ЮЗ», «З», «СЗ»)
    public static func compassRussian(_ deg: Double) -> String {
        let dirs = ["С", "СВ", "В", "ЮВ", "Ю", "ЮЗ", "З", "СЗ"]
        let idx = Int(((deg + 22.5).truncatingRemainder(dividingBy: 360)) / 45)
        return dirs[idx % 8]
    }

    /// Человекочитаемое расстояние: «850 m» / «12.4 km»
    public static func distanceText(_ km: Double) -> String {
        if km < 1 { return "\(Int((km * 1000).rounded())) m" }
        return String(format: "%.1f km", km)
    }
}
