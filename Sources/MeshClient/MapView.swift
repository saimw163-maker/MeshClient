import SwiftUI
import MapKit
import MeshClientCore

/// Карта узлов mesh-сети: позиции из NodeInfo.position.
/// Клик по аннотации открывает личный чат узла.
struct MapView: View {
    @EnvironmentObject var session: MeshSession
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var hasCentered = false
    /// Нода, для которой показан балун с информацией (клик по точке).
    /// Клик по точке больше не открывает чат напрямую — чат открывается
    /// кнопкой в балуне (запрос пользователя)
    @State private var balloonNodeNum: UInt32?
    /// Режим «В эфире»: показывать только ноды, слышанные за последний час
    /// (тот же критерий, что у фильтра «Слышимые» в списке нод)
    @State private var heardOnly = false
    /// Размер карты в пунктах — для расчёта span региона под zoom 17
    /// (при простом открытии; захватывается GeometryReader из background)
    @State private var mapViewSize: CGSize = .zero
    /// Ошибка экспорта позиций (alert; порт Toast Android MapScreen)
    @State private var exportError: String?

    private struct PositionedNode: Identifiable {
        /// id включает координаты — аннотация пересоздаётся при смене позиции
        /// (иначе SwiftUI Map может показать устаревшее положение)
        let id: String
        let nodeNum: UInt32
        let name: String
        let coordinate: CLLocationCoordinate2D
        let isMine: Bool
        let isSelected: Bool
        /// Номер бейджа hop-а маршрута трассировки («1», «2», …);
        /// nil — нода не является hop-ом с позицией на текущем маршруте
        let hopBadge: Int?
    }

    private var positionedNodes: [PositionedNode] {
        let badges = hopBadges
        return session.nodes.values.compactMap { node in
            guard let lat = node.latitude, let lon = node.longitude else { return nil }
            if lat == 0 && lon == 0 { return nil } // нулевая позиция = не задана
            if heardOnly, !node.isRecentlyHeard() { return nil } // режим «В эфире»
            let badge = badges[node.num]
            return PositionedNode(id: "\(node.num)-\(Int((lat * 1e5).rounded()))-\(Int((lon * 1e5).rounded()))-\(node.num == session.highlightedNodeNum ? 1 : 0)-\(badge ?? 0)",
                                  nodeNum: node.num,
                                  name: node.displayName,
                                  coordinate: CLLocationCoordinate2D(latitude: lat,
                                                                     longitude: lon),
                                  isMine: node.num == session.myNodeNum,
                                  isSelected: node.num == session.highlightedNodeNum,
                                  hopBadge: badge)
        }
    }

    /// Все ноды с позицией (без фильтра «В эфире») — для экспорта позиций
    /// (0.13.0 §3): «(0,0) = не задана» — та же семантика, что у positionedNodes
    private var allPositionedNodes: [MeshNode] {
        session.nodes.values.filter { $0.hasValidPosition }.sorted { $0.num < $1.num }
    }

    /// Экспорт позиций (0.13.0 §3): точки из нод с позицией →
    /// NodePositionsSave (NSSavePanel). Паритет с Android MapScreen.
    private func exportPositions(_ format: NodePositionsExport.Format) {
        let points: [NodePositionsExport.Point] = allPositionedNodes.map { node in
            NodePositionsExport.Point(num: node.num, name: node.displayName,
                                      latitude: node.latitude!, longitude: node.longitude!,
                                      altitude: node.altitude)
        }
        NodePositionsSave.save(points: points, format: format) { msg in
            exportError = msg
        }
    }

    /// Позиции всех нод с координатами («(0,0) = не задана» — для
    /// TraceRoutePath; паритет с Android MapScreen).
    private var nodePositions: [UInt32: (lat: Double, lon: Double)] {
        var result: [UInt32: (Double, Double)] = [:]
        for (num, node) in session.nodes where node.hasValidPosition {
            result[num] = (node.latitude!, node.longitude!)
        }
        return result
    }

    /// Зелёные трассы «своя нода → слышимые ноды» (режим «В эфире»): от
    /// позиции своей ноды к каждой слышимой ноде с позицией (своя нода
    /// не подключается к себе). Пусто — режим выключен или нет позиции
    /// своей ноды (линии рисовать не от чего).
    private var heardTraces: [(nodeNum: UInt32, from: CLLocationCoordinate2D, to: CLLocationCoordinate2D)] {
        guard heardOnly,
              let own = session.nodes[session.myNodeNum],
              own.hasValidPosition else { return [] }
        let ownCoord = CLLocationCoordinate2D(latitude: own.latitude!, longitude: own.longitude!)
        return positionedNodes
            .filter { $0.nodeNum != session.myNodeNum }
            .map { (nodeNum: $0.nodeNum, from: ownCoord, to: $0.coordinate) }
    }

    /// Маршрут трассировки фокусной (выбранной) ноды (фича 2.4): полилайн
    /// по hop-нодам с бейджами. nil — нет данных (маршрут пуст / нет
    /// позиций у hop-ов / нет позиции своей ноды) — карта рисует прежнюю
    /// прямую «своя—целевая» (routeLineCoordinates).
    private var traceRoute: TraceRoutePath.Path? {
        guard let focus = session.mapFocusNodeNum,
              focus != session.myNodeNum,
              let own = session.nodes[session.myNodeNum],
              own.hasValidPosition,
              let route = session.nodes[focus]?.tracerouteRoute,
              !route.isEmpty else { return nil }
        let path = TraceRoutePath.build(
            route: route,
            ownNodeNum: session.myNodeNum == 0 ? nil : session.myNodeNum,
            positions: nodePositions)
        // Геометрия осмысленна, если хотя бы один hop с позицией нашёлся
        // (иначе — прежняя прямая; бейдж есть только у промежуточных hop-ов).
        // Полилиния <2 точек не рисует ничего (ревью P1.6: при одном hop-е
        // с позицией бейджи/легенда появлялись бы без линии — лучше
        // фолбэк на оранжевую прямую; паритет с Android points.size >= 2)
        guard let path, path.points.count >= 2,
              path.points.contains(where: { $0.badge != nil }) else { return nil }
        return path
    }

    /// Бейджи hop-ов маршрута (номер ноды → номер «1», «2», …); при
    /// повторе ноды в цепочке берётся первый бейдж.
    private var hopBadges: [UInt32: Int] {
        guard let path = traceRoute else { return [:] }
        var result: [UInt32: Int] = [:]
        for point in path.points {
            if let badge = point.badge, result[point.nodeNum] == nil {
                result[point.nodeNum] = badge
            }
        }
        return result
    }

    /// Координаты линии-трассы: своя нода → выбранная (фокусная) нода.
    /// nil — линию не рисуем (нет фокуса / фокус == своя / нет позиции).
    private var routeLineCoordinates: [CLLocationCoordinate2D]? {
        guard let focus = session.mapFocusNodeNum,
              focus != session.myNodeNum,
              let own = session.nodes[session.myNodeNum],
              let ownLat = own.latitude, let ownLon = own.longitude,
              !(ownLat == 0 && ownLon == 0),
              let focusNode = session.nodes[focus],
              let fLat = focusNode.latitude, let fLon = focusNode.longitude,
              !(fLat == 0 && fLon == 0) else { return nil }
        return [
            CLLocationCoordinate2D(latitude: ownLat, longitude: ownLon),
            CLLocationCoordinate2D(latitude: fLat, longitude: fLon),
        ]
    }

    var body: some View {
        Map(position: $cameraPosition) {
            // Маршрут трассировки фокусной ноды: полилайн по hop-нодам с
            // позициями (hop-ы без позиции пропущены — TraceRoutePath).
            // Фиолетовый пунктир — отличается от прежней прямой
            // «своя—целевая» (оранжевый); паритет с Android COLOR_TRACE_ROUTE
            if let path = traceRoute {
                MapPolyline(coordinates: path.points.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                })
                    .stroke(.purple, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
            } else if let route = routeLineCoordinates {
                // Трасса между своей нодой и выбранной (фокусной) — паритет
                // с Polyline на Android
                MapPolyline(coordinates: route)
                    .stroke(.orange, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }
            // Режим «В эфире»: зелёные трассы от своей ноды к каждой
            // слышимой ноде с позицией
            ForEach(heardTraces, id: \.nodeNum) { trace in
                MapPolyline(coordinates: [trace.from, trace.to])
                    .stroke(.green, style: StrokeStyle(lineWidth: 1.8, dash: [4, 3]))
            }
            ForEach(positionedNodes) { node in
                Annotation(node.name, coordinate: node.coordinate) {
                    annotationView(node)
                }
            }
            // Точка геопозиции (тап по пузырю сообщения POSITION_APP в чате):
            // красный маркер-пин + подпись; камера центрируется на ней
            // (centerOnFocus — приоритет над фокусом-нодой)
            if let pt = session.mapFocusPoint {
                Annotation("Геопозиция",
                           coordinate: CLLocationCoordinate2D(latitude: pt.latitude,
                                                              longitude: pt.longitude)) {
                    VStack(spacing: 2) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.red)
                            .shadow(radius: 1)
                        Text("Геопозиция")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.thinMaterial))
                    }
                }
            }
        }
        .mapStyle(.standard(elevation: .flat))
        .navigationTitle("Карта")
        .navigationSubtitle(heardOnly
                            ? "Нод в эфире (за час): \(positionedNodes.count)"
                            : (positionedNodes.isEmpty
                               ? "Нет узлов с позицией"
                               : "Узлов с позицией: \(positionedNodes.count)"))
        .toolbar {
            ToolbarItem {
                Button {
                    centerOnAll()
                } label: {
                    Label("Показать все", systemImage: "scope")
                }
                .help("Вписать все узлы с позициями в вид")
                .disabled(positionedNodes.isEmpty)
            }
            // Экспорт позиций нод (0.13.0 §3): GPX/KML для полевых сценариев
            // (порт Android MapScreen «📤 Позиции»)
            ToolbarItem {
                Menu {
                    Button("GPX (маршрутные точки)") { exportPositions(.gpx) }
                    Button("KML (Google Earth)") { exportPositions(.kml) }
                } label: {
                    Label("Экспорт позиций", systemImage: "square.and.arrow.up")
                }
                .help("Экспорт позиций нод с координатами (GPX/KML)")
                .disabled(allPositionedNodes.isEmpty)
            }
        }
        .alert("Ошибка экспорта", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .overlay(alignment: .topTrailing) {
            // Режим «В эфире»: фильтр карты по слышимости за последний час
            Toggle(isOn: $heardOnly) {
                Label("В эфире", systemImage: "dot.radiowaves.left.and.right")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.button)
            .help("Показывать на карте только ноды, слышанные за последний час; зелёные трассы — от своей ноды к каждой слышимой")
            .padding(10)
        }
        .overlay(alignment: .topLeading) {
            if positionedNodes.isEmpty {
                Text(heardOnly
                     ? "Нет нод, слышанных за последний час"
                     : (session.state == .connected || session.state == .connecting
                        ? "Узлы появятся здесь, как только рация услышит ноды с GPS-позицией"
                        : "Подключитесь к рации — карта заполнится позициями узлов"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(12)
            }
        }
        .overlay(alignment: .bottomLeading) {
            // Легенда маршрута трассировки: число hop-ов и сколько из них
            // пропущено в геометрии (нет позиции); паритет с Android
            if let path = traceRoute {
                Text(TraceRoutePath.legend(hopCount: path.hopCount,
                                           missingCount: path.missingCount))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.thinMaterial))
                    .padding(12)
            }
        }
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { mapViewSize = geo.size }
                .onChange(of: geo.size) { newValue in mapViewSize = newValue }
        })
        .onAppear {
            if !hasCentered {
                hasCentered = true
                // Простой переход на карту (без фокуса-ноды/точки) — дефолтный
                // вид zoom 17 (уличный уровень) по своей ноде; при заданном
                // фокусе — прежнее поведение centerOnFocus
                if session.mapFocusPoint == nil, session.mapFocusNodeNum == nil {
                    centerOnDefault()
                } else {
                    centerOnFocus()
                }
            }
        }
        .onChange(of: session.mapFocusNodeNum) {
            centerOnFocus()
        }
        .onChange(of: session.mapFocusPoint) {
            centerOnFocus()
        }
    }

    // MARK: - Аннотации

    @ViewBuilder
    private func annotationView(_ node: PositionedNode) -> some View {
        VStack(spacing: 2) {
            // Балун с информацией о ноде — над точкой (клик по точке
            // переключает балун вместо открытия чата)
            if balloonNodeNum == node.nodeNum {
                balloonCard(node)
            }
            Circle()
                .fill(dotColor(node))
                .frame(width: node.isSelected ? 16 : 12,
                       height: node.isSelected ? 16 : 12)
                .overlay(Circle().strokeBorder(Color.white, lineWidth: node.isSelected ? 2 : 1.5))
                .shadow(radius: 1)
                // Бейдж hop-а маршрута трассировки («1», «2», …) — маленький
                // номерной кружок сверху справа точки (фича 2.4; совмещён с
                // существующим маркером ноды, тап по точке не ломает)
                .overlay(alignment: .topTrailing) {
                    if let badge = node.hopBadge {
                        Text("\(badge)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(.purple))
                            .overlay(Circle().strokeBorder(Color.white, lineWidth: 1))
                            .offset(x: 7, y: -5)
                            .allowsHitTesting(false)
                    }
                }
                .onTapGesture {
                    // Фокус на ноде снимает фокус точки геопозиции;
                    // клик по точке переключает балун (чат — кнопка в балуне)
                    session.mapFocusPoint = nil
                    session.mapFocusNodeNum = node.nodeNum
                    balloonNodeNum = (balloonNodeNum == node.nodeNum) ? nil : node.nodeNum
                }
            Text(node.name)
                .font(.caption2.weight(node.isSelected ? .bold : .medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(.thinMaterial))
        }
    }

    /// Балун с информацией о ноде (клик по точке на карте): имя, ID,
    /// расстояние/пеленг, хопы, позиция + кнопка «Открыть чат» и закрытие.
    @ViewBuilder
    private func balloonCard(_ node: PositionedNode) -> some View {
        let meshNode = session.nodes[node.nodeNum]
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(node.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    balloonNodeNum = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Закрыть")
            }
            if let meshNode {
                Text(meshNode.nodeIDString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if let dist = session.distanceText(to: node.nodeNum) {
                    Label(dist, systemImage: "ruler")
                        .font(.caption)
                }
                // Хопы до ноды (NodeInfo.hops_away; 0 — слышим напрямую).
                // Текст и иконка — как у хопов в пузырях сообщений
                // (ChatView) и в списке нод (ContentView)
                if let hops = meshNode.hopsAway {
                    Label("\(hops) хоп.",
                          systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.caption)
                }
                if meshNode.hasValidPosition, let lat = meshNode.latitude,
                   let lon = meshNode.longitude {
                    Text(String(format: "%.5f, %.5f", lat, lon))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Button {
                session.selection = .node(node.nodeNum)
                balloonNodeNum = nil
            } label: {
                Label("Открыть чат", systemImage: "bubble.left")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: 230, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 4)
    }

    /// Выбранная нода — красная (отличается от соседних), своя — зелёная
    private func dotColor(_ node: PositionedNode) -> Color {
        if node.isSelected { return .red }
        if node.isMine { return .green }
        return .accentColor
    }

    // MARK: - Камера

    /// Дефолтный вид при простом открытии карты: zoom 17 (уличный уровень),
    /// центр — своя нода; если у своей нет позиции — первая нода с позицией.
    /// Нет ни одной ноды с позицией — прежний дефолт (centerOnAll).
    private func centerOnDefault() {
        let center: CLLocationCoordinate2D?
        if let own = session.nodes[session.myNodeNum], own.hasValidPosition {
            center = CLLocationCoordinate2D(latitude: own.latitude!, longitude: own.longitude!)
        } else {
            center = positionedNodes.first?.coordinate
        }
        guard let c = center else {
            centerOnAll()
            return
        }
        cameraPosition = .region(MKCoordinateRegion(center: c, span: zoom17Span(around: c)))
    }

    /// Span региона, соответствующий zoom 17 при текущем размере карты
    /// (Web Mercator: 1.40625° на пиксель на zoom 0; широта — с cos-поправкой).
    /// Размер ещё неизвестен — фолбэк-спаны ≈ zoom 17 для типичной панели.
    private func zoom17Span(around center: CLLocationCoordinate2D) -> MKCoordinateSpan {
        let degPerPx = 1.40625 / pow(2.0, 17)
        guard mapViewSize.width > 1, mapViewSize.height > 1 else {
            return MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
        }
        let lonDelta = mapViewSize.width * degPerPx
        let latDelta = mapViewSize.height * degPerPx * cos(center.latitude * .pi / 180)
        return MKCoordinateSpan(latitudeDelta: max(latDelta, 0.001),
                                longitudeDelta: max(lonDelta, 0.001))
    }

    private func centerOnFocus() {
        // Точка геопозиции (из чата) имеет приоритет над фокусом-нодой
        if let pt = session.mapFocusPoint {
            cameraPosition = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: pt.latitude, longitude: pt.longitude),
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
            return
        }
        guard let focus = session.mapFocusNodeNum,
              let node = session.nodes[focus],
              let lat = node.latitude, let lon = node.longitude else {
            centerOnAll()
            return
        }
        cameraPosition = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
    }

    private func centerOnAll() {
        let nodes = positionedNodes
        guard !nodes.isEmpty else {
            cameraPosition = .automatic
            return
        }
        if nodes.count == 1 {
            cameraPosition = .region(MKCoordinateRegion(
                center: nodes[0].coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
            return
        }
        let lats = nodes.map { $0.coordinate.latitude }
        let lons = nodes.map { $0.coordinate.longitude }
        let minLat = lats.min() ?? 0
        let maxLat = lats.max() ?? 0
        let minLon = lons.min() ?? 0
        let maxLon = lons.max() ?? 0
        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2,
            longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(
            latitudeDelta: max((maxLat - minLat) * 1.4, 0.02),
            longitudeDelta: max((maxLon - minLon) * 1.4, 0.02))
        cameraPosition = .region(MKCoordinateRegion(center: center, span: span))
    }
}
