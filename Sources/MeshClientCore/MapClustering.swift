import Foundation

/// Сеточная кластеризация нод mesh-сети (ROADMAP 1.0.0 п.7: читаемость при
/// 145–250+ нодах). Вектор паритета: Android `MapClusterer.kt` +
/// `MapClustererTest.kt` — алгоритм и параметры 1:1 (тесты обеих сторон
/// сверяют одинаковые сценарии).
///
/// Фиксированная географическая сетка: ячейка = cellLon градусов (долгота;
/// ордината Меркатора — тот же размер ячейки, ячейки примерно квадратные на
/// экране). Сетка АБСОЛЮТНАЯ (floor(lon / cell)) — панель (pan) не меняет
/// корзины (кластеры стабильны при панорамировании); зум меняет cellLon →
/// пересчёт (камера «осела»). Ноды из excluded (своя/фокусная) не
/// кластеризуются — всегда одиночные и рисуются поверх кластеров (в конце
/// списка). Ячейка с ≥2 кластеризуемыми членами → кластер (центроид —
/// среднее арифметическое координат); одиночная ячейка — одиночная нода.
public enum MapClustering {

    /// Ячеек по видимой долготе (ячейка ~60–70 px на типовом экране).
    /// Паритет с Android `MapClusterer.CELLS_ACROSS`.
    public static let cellsAcross: Double = 7

    /// Размер кружка кластера (pt) по тиру числа членов — паритет с
    /// Android `clusterSizeDp` (dp == pt при 1:1 масштабе маркеров).
    public static func clusterSize(count: Int) -> Double {
        if count >= 50 { return 42 }
        if count >= 10 { return 36 }
        return 30
    }

    /// Кластер: центроид (среднее координат членов) + члены.
    public struct Group: Identifiable {
        public let id: String
        public let centroidLat: Double
        public let centroidLon: Double
        public let members: [MeshNode]
    }

    /// Элемент отрисовки: одиночная нода или кластер.
    public enum Item: Identifiable {
        case single(MeshNode)
        case cluster(Group)

        public var id: String {
            switch self {
            case .single(let node):
                // id включает квантованные координаты (~1 м) — аннотация
                // SwiftUI Map пересоздаётся при смене позиции ноды (старая
                // семантика MapView.PositionedNode.id: иначе possible stale
                // position на карте)
                let latQ = Int(((node.latitude ?? 0) * 1e5).rounded())
                let lonQ = Int(((node.longitude ?? 0) * 1e5).rounded())
                return "node-\(node.num)-\(latQ)-\(lonQ)"
            case .cluster(let group): return group.id
            }
        }
    }

    /// Ордината Меркатора в градусах (Web Mercator; широта зажимается в
    /// ±85° — особенности проекции, как safeBox на Android).
    public static func mercYDeg(lat: Double) -> Double {
        let clamped = min(max(lat, -85.0), 85.0)
        let rad = clamped * .pi / 180
        return log(tan(.pi / 4 + rad / 2)) * 180 / .pi
    }

    /// Корзина (bx, by) → uniq-ключ Int64 (bx/by влезает в Int32: при
    /// максимальном зуме lon/cellLon < 2^31 — паритет с Android bucketKey).
    public static func bucketKey(bx: Int, by: Int) -> Int64 {
        (Int64(bx) << 32) | (Int64(by) & 0xFFFFFFFF)
    }

    /// Кластеризация: детерминированный порядок (корзины по возрастанию
    /// ключа; excluded и ноды без позиции — одиночные в конце списка,
    /// рисуются поверх кластеров).
    ///
    /// - Parameters:
    ///   - nodes: ноды с позициями (вызывающий фильтрует «(0,0) = не задана»);
    ///   - cellLon: размер ячейки в градусах долготы (видимый span /
    ///     `cellsAcross`); ≤ 0 — без кластеризации (все одиночные);
    ///   - excluded: номера нод, которые всегда остаются одиночными
    ///     (своя нода / фокусная — паритет с Android).
    public static func cluster(_ nodes: [MeshNode], cellLon: Double,
                               excluded: Set<UInt32> = []) -> [Item] {
        guard cellLon > 0 else { return nodes.map { .single($0) } }
        var buckets: [Int64: [MeshNode]] = [:]
        var singles: [Item] = []
        for node in nodes {
            if excluded.contains(node.num) {
                singles.append(.single(node))
                continue
            }
            guard let lat = node.latitude, let lon = node.longitude else {
                singles.append(.single(node))
                continue
            }
            let bx = Int((lon / cellLon).rounded(.down))
            let by = Int((mercYDeg(lat: lat) / cellLon).rounded(.down))
            buckets[bucketKey(bx: bx, by: by), default: []].append(node)
        }
        var result: [Item] = []
        result.reserveCapacity(buckets.count + singles.count)
        for key in buckets.keys.sorted() {
            let members = buckets[key]!
            if members.count >= 2 {
                let count = Double(members.count)
                result.append(.cluster(Group(
                    id: "cluster-\(key)",
                    centroidLat: members.reduce(0.0) { $0 + $1.latitude! } / count,
                    centroidLon: members.reduce(0.0) { $0 + $1.longitude! } / count,
                    members: members)))
            } else {
                result.append(.single(members[0]))
            }
        }
        result.append(contentsOf: singles)
        return result
    }
}