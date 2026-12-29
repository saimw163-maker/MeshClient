import SwiftUI
import MapKit
import MeshClientCore

/// Карта узлов mesh-сети: позиции из NodeInfo.position.
///
/// MKMapView через NSViewRepresentable — НЕ декларативный SwiftUI Map:
/// на macOS декларативный Map не реагирует на тапы по аннотациям и на
/// жесты по карте (ручной тест 28.12: тап по кластеру не зумил, тап по
/// ноде не открывал балун; .onTapGesture/DragGesture на.view Map не
/// срабатывают — события поглощает MapKit). Надёжный путь MapKit:
/// MKAnnotationView + delegate didSelect.
///
/// Отрисовка: маркеры нод/кластеров/точки геопозиции — image-based
/// MKAnnotationView (клик гарантированно доходит до didSelect); балун —
/// NSHostingView (его кнопки работают — нативное AppKit-представление).
/// Кластеризация — MapClustering (паритет 1:1 с Android MapClusterer).
/// Оверлеи (кнопки «В эфире»/«Показать все»/«Экспорт позиций», легенда,
/// пустое состояние) — SwiftUI поверх карты (работают).
struct MapView: View {
    @EnvironmentObject var session: MeshSession
    /// Ошибка экспорта позиций (alert; порт Toast Android MapScreen)
    @State private var exportError: String?
    /// Запрос «Показать все» (счётчик): координатор применяет fit-all при
    /// изменении. ВЛАДЕЛЕЦ КАМЕРЫ — координатор (класс, живёт всё время
    /// жизни NSView): @State-ссылка на MKMapView, записанная из замыкания,
    /// захваченного до установки view в иерархию (makeNSView), НЕ
    /// приживается — ручной тест 28.12: mapViewRef оставался nil →
    /// зум по кластеру и центрирование не срабатывали.
    @State private var centerRequest = 0
    /// Нода, для которой показан балун с информацией (тап по маркеру).
    /// Чат открывается кнопкой в балуне (запрос пользователя)
    @State private var balloonNodeNum: UInt32?
    /// Режим «В эфире»: показывать только ноды, слышанные за последний час
    /// (тот же критерий, что у фильтра «Слышимые» в списке нод)
    @State private var heardOnly = false
    /// Размер ячейки кластеризации (градусы долготы; cellLon = видимый
    /// span / MapClustering.cellsAcross). nil — камера ещё не «осела»
    /// (кластеризация не применена): одиночные маркеры (старое поведение).
    /// Кластеризация нод (ROADMAP 1.0.0 п.7; паритет с Android MapScreen)
    @State private var clusterCellLon: Double? = nil
    /// Держатель debounce-работы камеры: struct-View не может мутировать
    /// захваченную var из escape-замыкания — ссылка на класс через @State
    /// (экземпляр переживает переинициализации View).
    @State private var cameraDebouncer = CameraDebouncer()

    fileprivate struct PositionedNode: Identifiable {
        /// id включает координаты — аннотация пересоздаётся при смене позиции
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

    /// Ноды с позицией (тот же фильтр, что у positionedNodes) — вход для
    /// MapClustering. Паритет с Android nodesWithGeo.
    private var positionedMeshNodes: [MeshNode] {
        session.nodes.values.filter { node in
            guard let lat = node.latitude, let lon = node.longitude else { return false }
            if lat == 0 && lon == 0 { return false }
            if heardOnly, !node.isRecentlyHeard() { return false }
            return true
        }
    }

    /// positionedNodes по номеру ноды — резолв аннотаций (свежие данные
    /// для отрисовки маркера и балуна).
    private var positionedByNum: [UInt32: PositionedNode] {
        Dictionary(uniqueKeysWithValues: positionedNodes.map { ($0.nodeNum, $0) })
    }

    /// Элементы отрисовки карты: одиночные ноды + кластеры (ROADMAP 1.0.0
    /// п.7: читаемость при 145–250+ нодах). Своя нода и фокусная НЕ
    /// кластеризуются (всегда одиночные — рисуются поверх кластеров). Без
    /// данных камеры (clusterCellLon == nil) — одиночные (старое поведение).
    private var clusterItems: [MapClustering.Item] {
        let nodes = positionedMeshNodes
        guard let cellLon = clusterCellLon, cellLon > 0, nodes.count > 1 else {
            return nodes.map { MapClustering.Item.single($0) }
        }
        var excluded = Set<UInt32>()
        if session.myNodeNum != 0 { excluded.insert(session.myNodeNum) }
        if let focus = session.mapFocusNodeNum { excluded.insert(focus) }
        return MapClustering.cluster(nodes, cellLon: cellLon, excluded: excluded)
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
    /// позиции своей ноды к каждой переданной ноде с позицией (своя нода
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
        // Геометрия осмысленна если нашлись ≥2 точки (иначе — прежняя прямая;
        // полилиния <2 точек не рисует ничего — ревью P1.6). Требование
        // бейджа убрано (P3-хвост ревью 06 — легенда «прямая связь» была
        // мертва): прямой маршрут (своя нода — целевая, без промежуточных
        // hop-ов) теперь рисуется трассой с легендой «Маршрут: прямая связь»;
        // паритет с Android MapScreen (points.size >= 2)
        guard let path, path.points.count >= 2 else { return nil }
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

    // MARK: - Данные камеры для координатора
    //
    // Центрирование/зум выполняет координатор (владелец MKMapView —
    // см. centerRequest); сюда приходят снимки координат из сессии.

    /// Координата своей ноды (дефолтное центрирование zoom 17).
    private var ownNodeCoord: CLLocationCoordinate2D? {
        guard let own = session.nodes[session.myNodeNum], own.hasValidPosition else { return nil }
        return CLLocationCoordinate2D(latitude: own.latitude!, longitude: own.longitude!)
    }

    /// Первая нода с позицией (фолбэк центрирования, если своей нет).
    private var firstNodeCoord: CLLocationCoordinate2D? {
        positionedNodes.first?.coordinate
    }

    /// Координата точки геопозиции (приоритет центрирования).
    private var focusPointCoord: CLLocationCoordinate2D? {
        session.mapFocusPoint.map {
            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
        }
    }

    /// Координата фокусной ноды.
    private var focusNodeCoord: CLLocationCoordinate2D? {
        guard let focus = session.mapFocusNodeNum,
              let node = session.nodes[focus],
              let lat = node.latitude, let lon = node.longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// Координаты всех нод с позицией (fit-all «Показать все»).
    private var allNodeCoords: [CLLocationCoordinate2D] {
        positionedNodes.map { $0.coordinate }
    }

    var body: some View {
        MeshMapView(
            clusterItems: clusterItems,
            clusterCellLon: clusterCellLon,
            positionedByNum: positionedByNum,
            heardTraces: heardTraces,
            traceRoute: traceRoute,
            routeLineCoordinates: routeLineCoordinates,
            focusPoint: session.mapFocusPoint,
            balloonNode: balloonNodeNum.flatMap { positionedByNum[$0] },
            meshNodeFor: { session.nodes[$0] },
            distanceTextFor: { session.distanceText(to: $0) },
            onBalloonClose: { balloonNodeNum = nil },
            onBalloonOpenChat: { num in
                session.selection = .node(num)
                balloonNodeNum = nil
            },
            onRegionSettled: { region in
                // Кластеризация (ROADMAP 1.0.0 п.7): размер ячейки из
                // видимого span долготы; debounce 350 мс после оседания
                // камеры (пан span не меняет → без пересчёта). Паритет с
                // Android MapScreen (опрос boundingBox + окно 300 мс).
                handleCameraSpan(region.span.longitudeDelta)
            },
            onNodeTapped: { pn in
                // Тап по маркеру ноды (didSelect): фокус + балун
                // (порт macOS MapView.annotationView: клик по точке
                // переключает балун; чат — кнопка в балуне)
                session.mapFocusPoint = nil
                session.mapFocusNodeNum = pn.nodeNum
                balloonNodeNum = (balloonNodeNum == pn.nodeNum) ? nil : pn.nodeNum
            },
            // Данные камеры — координатор центрирует/зумит сам (он владелец
            // MKMapView; @State-ссылка из SwiftUI-замыкания не приживается —
            // см. centerRequest). Тап по кластеру обрабатывает координатор
            // напрямую (didSelect → zoomToCluster).
            ownNodeCoord: ownNodeCoord,
            firstNodeCoord: firstNodeCoord,
            focusPointCoord: focusPointCoord,
            focusNodeCoord: focusNodeCoord,
            focusNodeNum: session.mapFocusNodeNum,
            allNodeCoords: allNodeCoords,
            centerRequest: centerRequest,
        )
        // Без navigationTitle: заголовок окна держит ContentView.windowTitle
        // («MeshClient <версия> · <место>», 0.15.0) — внутренний перекрывал бы его
        .navigationSubtitle(heardOnly
                            ? "Нод в эфире (за час): \(positionedNodes.count)"
                            : (positionedNodes.isEmpty
                               ? "Нет узлов с позицией"
                               : "Узлов с позицией: \(positionedNodes.count)"))
        .overlay(alignment: .topTrailing) {
            // Действия карты — ОВЕРЛЕЙ: кнопки работают (SwiftUI-слой
            // поверх MKMapView; ограничением являлись только аннотации
            // и жесты внутри Map). В один ряд (паритет с Android MapScreen).
            HStack(spacing: 8) {
                // Режим «В эфире»: фильтр карты по слышимости за последний час
                Toggle(isOn: $heardOnly) {
                    Label("В эфире", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption.weight(.medium))
                }
                .toggleStyle(.button)
                .help("Показывать на карте только ноды, слышанные за последний час; зелёные трассы — от своей ноды к каждой слышимой")
                // «Показать все» — вписать все ноды с позициями в вид
                // (координатор применяет fit-all по изменению счётчика)
                Button {
                    centerRequest += 1
                } label: {
                    Label("Показать все", systemImage: "scope")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .help("Вписать все узлы с позициями в вид")
                .disabled(positionedNodes.isEmpty)
                // Экспорт позиций нод (0.13.0 §3): GPX/KML для полевых
                // сценариев (порт Android MapScreen «📤 Позиции»)
                Menu {
                    Button("GPX (маршрутные точки)") { exportPositions(.gpx) }
                    Button("KML (Google Earth)") { exportPositions(.kml) }
                } label: {
                    Label("Экспорт позиций", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.medium))
                }
                .help("Экспорт позиций нод с координатами (GPX/KML)")
                .disabled(allPositionedNodes.isEmpty)
            }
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
        .alert("Ошибка экспорта", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        // Центрирование/зум («Показать все», фокус, тап по кластеру) — в
        // координаторе (applyCamera в sync): он владелец MKMapView.
    }

    // MARK: - Камера

    /// Debounce камеры: коммит размера ячейки через задержку после
    /// оседания камеры (серия событий отменяет предыдущую работу).
    private final class CameraDebouncer {
        var work: DispatchWorkItem?
        func schedule(after delay: Double, _ block: @escaping () -> Void) {
            work?.cancel()
            let item = DispatchWorkItem(block: block)
            work = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    /// Событие камеры: span долготы → размер ячейки кластеризации
    /// (кластеризация, ROADMAP 1.0.0 п.7).
    private func handleCameraSpan(_ spanLon: Double) {
        guard spanLon > 0 else { return }
        let cell = spanLon / MapClustering.cellsAcross
        cameraDebouncer.schedule(after: 0.35) {
            Diagnostics.log(String(format: "map: clusterCellLon = %.6f (spanLon=%.4f)", cell, spanLon))
            clusterCellLon = cell
        }
    }

}

// MARK: - MKMapView (NSViewRepresentable)

/// Нативная карта: MKAnnotationView (image-based — клик доходит до
/// didSelect) + делегаты. SwiftUI-слой (кнопки/легенда/балун-карточка)
/// живёт в MapView поверх; сюда приходят снапшоты состояния + колбэки.
private struct MeshMapView: NSViewRepresentable {
    let clusterItems: [MapClustering.Item]
    /// Текущий размер ячейки кластеризации (для диагностики sync-лога)
    let clusterCellLon: Double?
    let positionedByNum: [UInt32: MapView.PositionedNode]
    let heardTraces: [(nodeNum: UInt32, from: CLLocationCoordinate2D, to: CLLocationCoordinate2D)]
    let traceRoute: TraceRoutePath.Path?
    let routeLineCoordinates: [CLLocationCoordinate2D]?
    let focusPoint: MapPoint?
    let balloonNode: MapView.PositionedNode?
    let meshNodeFor: (UInt32) -> MeshNode?
    let distanceTextFor: (UInt32) -> String?
    let onBalloonClose: () -> Void
    let onBalloonOpenChat: (UInt32) -> Void
    let onRegionSettled: (MKCoordinateRegion) -> Void
    let onNodeTapped: (MapView.PositionedNode) -> Void
    // Данные камеры — центрирование/зум выполняет координатор (он владелец
    // MKMapView; @State-ссылка из SwiftUI-замыкания не приживается —
    // ручной тест 28.12: ref=nil → зум/центрирование не срабатывали).
    let ownNodeCoord: CLLocationCoordinate2D?
    let firstNodeCoord: CLLocationCoordinate2D?
    let focusPointCoord: CLLocationCoordinate2D?
    let focusNodeCoord: CLLocationCoordinate2D?
    /// Номер фокусной ноды (для ключа смены фокуса — БЕЗ координат:
    /// обновление позиции фокусной ноды (GPS/дамп) не должно переза
    /// центрировать карту — ревью 28.12, паритет со старым
    /// onChange(of: mapFocusNodeNum))
    let focusNodeNum: UInt32?
    let allNodeCoords: [CLLocationCoordinate2D]
    let centerRequest: Int

    func makeNSView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.mapType = .standard
        mapView.showsZoomControls = true
        mapView.delegate = context.coordinator
        // Координатор владеет картой — центрирование/зум делает он (applyCamera
        // в sync); колбэк «mapView готов» не нужен
        context.coordinator.mapView = mapView
        return mapView
    }

    func updateNSView(_ mapView: MKMapView, context: Context) {
        // ВАЖНО: Coordinator создан один раз (makeCoordinator) и держит
        // ПЕРВЫЙ экземпляр MeshMapView — устаревший (кластеры/cellLon из
        // первого рендера). Обновляем parent на каждый update — иначе
        // sync() всегда строит старый набор аннотаций (кластеры не
        // появляются; ручной тест 28.12 — log «sync: кластеров: 0» при
        // cellLon уже заданном)
        context.coordinator.parent = self
        context.coordinator.sync(mapView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate {
        /// Текущий экземпляр MeshMapView — обновляется в updateNSView
        /// (см. там; makeCoordinator даёт только первый — устаревший)
        var parent: MeshMapView
        weak var mapView: MKMapView?
        /// Текущая аннотация балуна — НЕ пересоздавать на каждый поллинг
        /// сессии (~4 с): NSHostingView с кнопками не должен пересоздаваться
        /// (иначе кнопки «мигают»/сбрасываются при живом эфире).
        private var balloonAnnotation: BalloonAnnotation?

        // MARK: Камера (владелец — координатор: класс живёт всё время жизни
        // NSView; @State-ссылка из SwiftUI-замыкания, захваченного до
        // установки view, не приживается — ручной тест 28.12: ref=nil →
        // зум по кластеру и центрирование не срабатывали)
        private var hasCentered = false
        private var lastCenterRequest = 0
        private var lastFocusKey: String?

        init(_ parent: MeshMapView) {
            self.parent = parent
        }

        /// Синхронизация аннотаций/оверлеев: ноды/кластеры/точка геопозиции
        /// — полная замена (41 нода — дёшево, атомарная подмена); балун —
        /// diff по номеру ноды (см. balloonAnnotation).
        func sync(_ mapView: MKMapView) {
            let replaceable = mapView.annotations.filter { !($0 is BalloonAnnotation) }
            mapView.removeAnnotations(replaceable)
            var newAnnotations: [MKAnnotation] = []
            var clusterCount = 0
            for item in parent.clusterItems {
                switch item {
                case .single(let meshNode):
                    if let lat = meshNode.latitude, let lon = meshNode.longitude {
                        newAnnotations.append(NodeAnnotation(
                            nodeNum: meshNode.num,
                            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)))
                    }
                case .cluster(let group):
                    clusterCount += 1
                    newAnnotations.append(ClusterAnnotation(group: group))
                }
            }
            if let fp = parent.focusPoint {
                newAnnotations.append(FocusPointAnnotation(
                    coordinate: CLLocationCoordinate2D(latitude: fp.latitude,
                                                       longitude: fp.longitude)))
            }
            mapView.addAnnotations(newAnnotations)
            syncBalloon(mapView)
            mapView.removeOverlays(mapView.overlays)
            addPolylines(mapView)
            applyCamera()
        }

        // MARK: Камера (центрирование/зум)

        /// Span региона под zoom 17 при текущем размере карты (Web Mercator:
        /// 1.40625° на пиксель на zoom 0; широта — с cos-поправкой).
        private func zoom17Span(around center: CLLocationCoordinate2D) -> MKCoordinateSpan {
            let degPerPx = 1.40625 / pow(2.0, 17)
            guard let mapView else {
                return MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
            }
            let size = mapView.bounds.size
            guard size.width > 1, size.height > 1 else {
                return MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
            }
            let lonDelta = size.width * degPerPx
            let latDelta = size.height * degPerPx * cos(center.latitude * .pi / 180)
            return MKCoordinateSpan(latitudeDelta: max(latDelta, 0.001),
                                    longitudeDelta: max(lonDelta, 0.001))
        }

        private func setRegion(_ region: MKCoordinateRegion) {
            mapView?.setRegion(region, animated: true)
        }

        /// Дефолтное центрирование: точка геопозиции > фокус-нода > своя
        /// нода (zoom 17) > первая нода (zoom 17) > fit-all.
        private func applyInitialCenter() {
            if let pt = parent.focusPointCoord {
                Diagnostics.log(String(format: "map: centerOnFocus point=(%.4f, %.4f)", pt.latitude, pt.longitude))
                setRegion(MKCoordinateRegion(center: pt,
                                             span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
                return
            }
            if let fn = parent.focusNodeCoord {
                Diagnostics.log(String(format: "map: centerOnFocus node=(%.4f, %.4f)", fn.latitude, fn.longitude))
                setRegion(MKCoordinateRegion(center: fn,
                                             span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
                return
            }
            if let own = parent.ownNodeCoord {
                let span = zoom17Span(around: own)
                Diagnostics.log(String(format: "map: centerOnDefault — center=(%.4f, %.4f) span=(%.4f, %.4f)",
                                       own.latitude, own.longitude, span.latitudeDelta, span.longitudeDelta))
                setRegion(MKCoordinateRegion(center: own, span: span))
                return
            }
            if let first = parent.firstNodeCoord {
                let span = zoom17Span(around: first)
                setRegion(MKCoordinateRegion(center: first, span: span))
                return
            }
            fitAllNodes()
        }

        /// «Показать все»: bbox всех нод ×1.4 (паритет с centerOnAll macOS).
        private func fitAllNodes() {
            let nodes = parent.allNodeCoords
            guard !nodes.isEmpty else {
                setRegion(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: 0, longitude: 0),
                    span: MKCoordinateSpan(latitudeDelta: 60, longitudeDelta: 60)))
                return
            }
            if nodes.count == 1 {
                setRegion(MKCoordinateRegion(
                    center: nodes[0],
                    span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)))
                return
            }
            let lats = nodes.map { $0.latitude }
            let lons = nodes.map { $0.longitude }
            let minLat = lats.min() ?? 0
            let maxLat = lats.max() ?? 0
            let minLon = lons.min() ?? 0
            let maxLon = lons.max() ?? 0
            let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2,
                                                longitude: (minLon + maxLon) / 2)
            let span = MKCoordinateSpan(
                latitudeDelta: max((maxLat - minLat) * 1.4, 0.02),
                longitudeDelta: max((maxLon - minLon) * 1.4, 0.02))
            Diagnostics.log(String(format: "map: centerOnAll — n=%d bbox=(%.4f..%.4f, %.4f..%.4f) span=(%.4f, %.4f)",
                                   nodes.count, minLat, maxLat, minLon, maxLon,
                                   span.latitudeDelta, span.longitudeDelta))
            setRegion(MKCoordinateRegion(center: center, span: span))
        }

        /// Тап по кластеру: зум на ограничивающий прямоугольник членов
        /// с запасом 20% (кластер умещается в одну ячейку — зум всегда
        /// осмысленный); минимальный span ≈ уличный уровень. Паритет с
        /// Android zoomToCluster.
        func zoomToCluster(_ group: MapClustering.Group) {
            guard let mapView, !group.members.isEmpty else { return }
            let lats = group.members.compactMap { $0.latitude }
            let lons = group.members.compactMap { $0.longitude }
            guard let minLat = lats.min(), let maxLat = lats.max(),
                  let minLon = lons.min(), let maxLon = lons.max() else { return }
            let latSpan = max((maxLat - minLat) * 1.2, 0.004)
            let lonSpan = max((maxLon - minLon) * 1.2, 0.004)
            let region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2,
                                               longitude: (minLon + maxLon) / 2),
                span: MKCoordinateSpan(latitudeDelta: latSpan, longitudeDelta: lonSpan))
            mapView.setRegion(region, animated: true)
            Diagnostics.log(String(format: "map: cluster zoom (%d нод) → center=(%.4f,%.4f) span=(%.4f,%.4f)",
                                   group.members.count,
                                   region.center.latitude, region.center.longitude,
                                   latSpan, lonSpan))
        }

        /// Камера в sync: запрос «Показать все» (centerRequest изменился) →
        /// fit-all; смена фокуса → центрирование на фокус (сброшен →
        /// fit-all, старое поведение centerOnFocus); первый sync с данными →
        /// дефолтное центрирование (ждём дамп рации).
        private func applyCamera() {
            if parent.centerRequest != lastCenterRequest {
                lastCenterRequest = parent.centerRequest
                hasCentered = true
                fitAllNodes()
                return
            }
            // Ключ смены фокуса — номер фокусной ноды + координата точки
            // геопозиции (она статична). Координаты фокусной НОДы не входят:
            // обновление её позиции (GPS/дамп) не перезацентрирует карту
            // (паритет со старым onChange(of: mapFocusNodeNum); ревью 28.12)
            let focusKey = "\(parent.focusNodeNum ?? 0)|" +
                (parent.focusPointCoord.map {
                    String(format: "%.5f,%.5f", $0.latitude, $0.longitude)
                } ?? "none")
            if focusKey != lastFocusKey {
                lastFocusKey = focusKey
                if parent.focusPointCoord != nil || parent.focusNodeCoord != nil {
                    applyInitialCenter()
                } else if hasCentered {
                    fitAllNodes()
                }
            }
            if !hasCentered, !parent.allNodeCoords.isEmpty {
                hasCentered = true
                applyInitialCenter()
            }
        }

        private func syncBalloon(_ mapView: MKMapView) {
            if let balloon = parent.balloonNode {
                if let current = balloonAnnotation, current.nodeNum == balloon.nodeNum {
                    return // балун тот же — не пересоздаём NSHostingView
                }
                if let current = balloonAnnotation {
                    mapView.removeAnnotation(current)
                }
                let annotation = BalloonAnnotation(nodeNum: balloon.nodeNum,
                                                   coordinate: balloon.coordinate)
                balloonAnnotation = annotation
                mapView.addAnnotation(annotation)
                Diagnostics.log("map: балун открыт — нода \(balloon.nodeNum)")
            } else if let current = balloonAnnotation {
                mapView.removeAnnotation(current)
                balloonAnnotation = nil
                Diagnostics.log("map: балун закрыт")
            }
        }

        /// Созданные полилинии — renderer определяется сравнением ссылок
        /// (без подкласса MKPolyline: оптимизатор Swift 6.4.4 падает на его
        /// init — CopyPropagation ICE, ручной тест 28.12).
        private var traceLine: MKPolyline?
        private var routeLine: MKPolyline?
        private var heardLines: [MKPolyline] = []
        private var heardCasingLines: [MKPolyline] = []

        private func addPolylines(_ mapView: MKMapView) {
            var overlays: [MKOverlay] = []
            traceLine = nil
            routeLine = nil
            heardLines = []
            heardCasingLines = []
            if let path = parent.traceRoute, path.points.count >= 2 {
                let coords = path.points.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                }
                let line = MKPolyline(coordinates: coords, count: coords.count)
                traceLine = line
                overlays.append(line)
            } else if let route = parent.routeLineCoordinates, route.count >= 2 {
                let line = MKPolyline(coordinates: route, count: route.count)
                routeLine = line
                overlays.append(line)
            }
            for trace in parent.heardTraces {
                let coords = [trace.from, trace.to]
                // Стиль «casing» (запросы 28.12 — тонкие пунктирные линии
                // плохо видимы): тёмная оправа + сверху сплошное яркое ядро
                let casing = MKPolyline(coordinates: coords, count: 2)
                heardCasingLines.append(casing)
                overlays.append(casing)
                let line = MKPolyline(coordinates: coords, count: 2)
                heardLines.append(line)
                overlays.append(line)
            }
            mapView.addOverlays(overlays)
        }

        // MARK: MKMapViewDelegate

        func mapView(_ mapView: MKMapView,
                     viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is BalloonAnnotation {
                return balloonView(mapView, annotation: annotation)
            }
            if let cluster = annotation as? ClusterAnnotation {
                let id = "cluster"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id)
                                as? ClusterMarkerView)
                    ?? ClusterMarkerView(annotation: annotation, reuseIdentifier: id)
                view.annotation = cluster
                view.image = MapMarkerRenderer.clusterImage(count: cluster.group.members.count)
                // Метка доступности (иначе аннотации — безымянные AXImage)
                view.setAccessibilityLabel("Кластер: \(cluster.group.members.count) нод")
                return view
            }
            if annotation is FocusPointAnnotation {
                let id = "focus"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id)
                                as? FocusMarkerView)
                    ?? FocusMarkerView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.image = MapMarkerRenderer.focusImage()
                view.setAccessibilityLabel("Геопозиция")
                return view
            }
            if let node = annotation as? NodeAnnotation {
                let id = "node"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id)
                                as? NodeMarkerView)
                    ?? NodeMarkerView(annotation: annotation, reuseIdentifier: id)
                view.annotation = node
                if let pn = parent.positionedByNum[node.nodeNum] {
                    view.image = MapMarkerRenderer.nodeImage(
                        name: pn.name, isMine: pn.isMine, isSelected: pn.isSelected,
                        hopBadge: pn.hopBadge)
                    view.setAccessibilityLabel(pn.name)
                }
                return view
            }
            return nil
        }

        /// Балун — NSHostingView с карточкой (кнопки работают — нативное
        /// AppKit-представление; в отличие от аннотаций SwiftUI Map).
        private func balloonView(_ mapView: MKMapView,
                                 annotation: MKAnnotation) -> MKAnnotationView {
            let id = "balloon"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id)
                            as? BalloonMarkerView)
                ?? BalloonMarkerView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.subviews.forEach { $0.removeFromSuperview() }
            guard let node = parent.balloonNode else { return view }
            let card = NodeBalloonCard(
                node: node,
                meshNode: parent.meshNodeFor(node.nodeNum),
                distanceText: parent.distanceTextFor(node.nodeNum),
                onClose: parent.onBalloonClose,
                onOpenChat: { self.parent.onBalloonOpenChat(node.nodeNum) })
            let hosting = NSHostingView(rootView: card)
            // РАЗМЕР ПО КОНТЕНТУ (fittingSize): фиксированный 250×300 давал
            // невидимую зону hit-теста, перекрывавшую кластеры под балуном
            // (клик по кружку не доходил до didSelect — ручной тест 28.12)
            let fitting = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: fitting)
            view.frame = NSRect(origin: .zero, size: fitting)
            // Карточка над маркером ноды с зазором 14 pt
            view.centerOffset = CGPoint(x: 0, y: -(fitting.height / 2 + 14))
            view.addSubview(hosting)
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            // Диагностика пути клика (ручной тест через diagnostics.log):
            // SwiftUI-аннотации на macOS не реагировали на тапы — этот
            // нативный путь проверяется логом
            if let cluster = view.annotation as? ClusterAnnotation {
                Diagnostics.log("map: didSelect → кластер \(cluster.group.members.count) нод")
                // Зум — сразу у координатора (он владелец MKMapView)
                zoomToCluster(cluster.group)
            } else if let node = view.annotation as? NodeAnnotation {
                Diagnostics.log("map: didSelect → нода \(node.nodeNum)")
                if let pn = parent.positionedByNum[node.nodeNum] {
                    parent.onNodeTapped(pn)
                }
            }
            // Сбросить выделение (кастомные view — без кольца; состояние
            // сбрасывается для повторных кликов)
            mapView.deselectAnnotation(view.annotation, animated: false)
        }

        func mapView(_ mapView: MKMapView,
                     regionDidChangeAnimated animated: Bool) {
            parent.onRegionSettled(mapView.region)
        }

        func mapView(_ mapView: MKMapView,
                     rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: line)
            // Тип линии — сравнение ссылок с созданными полилиниями
            // (см. addPolylines; без подкласса MKPolyline — ICE компилятора)
            if overlay === traceLine {
                renderer.strokeColor = .systemPurple
                renderer.lineWidth = 2.5
                renderer.lineDashPattern = [6, 4]
            } else if overlay === routeLine {
                renderer.strokeColor = .systemOrange
                renderer.lineWidth = 2
                renderer.lineDashPattern = [6, 4]
            } else if heardCasingLines.contains(where: { $0 === overlay }) {
                // Оправа трасс «в эфире» — тёмная, толще ядра (контраст на
                // светлых тайлах; на тёмных почти невидима — работает ядро)
                renderer.strokeColor = NSColor(red: 0, green: 0, blue: 0, alpha: 0.9)
                renderer.lineWidth = 5.5
            } else if heardLines.contains(where: { $0 === overlay }) {
                // Трассы «в эфире» — ярко-жёлтый #FFEA00 (паритет с Android
                // COLOR_HEARD_TRACE; запросы 28.12: тонкие пунктирные линии
                // плохо видимы — сплошная толстая линия + оправа); толщина 3
                renderer.strokeColor = NSColor(red: 1, green: 0.918, blue: 0, alpha: 1)
                renderer.lineWidth = 3
            }
            return renderer
        }
    }
}

// MARK: - Аннотации

private final class NodeAnnotation: NSObject, MKAnnotation {
    let nodeNum: UInt32
    var coordinate: CLLocationCoordinate2D
    init(nodeNum: UInt32, coordinate: CLLocationCoordinate2D) {
        self.nodeNum = nodeNum
        self.coordinate = coordinate
    }
}

private final class ClusterAnnotation: NSObject, MKAnnotation {
    let group: MapClustering.Group
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: group.centroidLat, longitude: group.centroidLon)
    }
    var title: String? { "Кластер: \(group.members.count) нод" }
    init(group: MapClustering.Group) {
        self.group = group
    }
}

private final class FocusPointAnnotation: NSObject, MKAnnotation {
    var coordinate: CLLocationCoordinate2D
    var title: String? { "Геопозиция" }
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
    }
}

private final class BalloonAnnotation: NSObject, MKAnnotation {
    let nodeNum: UInt32
    var coordinate: CLLocationCoordinate2D
    init(nodeNum: UInt32, coordinate: CLLocationCoordinate2D) {
        self.nodeNum = nodeNum
        self.coordinate = coordinate
    }
}

// MARK: - Представления аннотаций

/// Маркер ноды — image-based (клик гарантированно доходит до didSelect).
private final class NodeMarkerView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        canShowCallout = false
    }
}

/// Кружок кластера — image-based; тап → зум (didSelect).
private final class ClusterMarkerView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        canShowCallout = false
    }
}

/// Точка геопозиции — image-based.
private final class FocusMarkerView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        canShowCallout = false
    }
}

/// Балун — MKAnnotationView с NSHostingView (кнопки «Открыть чат»/«Закрыть»
/// работают как нативные AppKit-контролы).
private final class BalloonMarkerView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        canShowCallout = false
        frame = NSRect(x: 0, y: 0, width: 250, height: 300)
        // Карточка над маркером нода (отрицательный offset — вверх)
        centerOffset = CGPoint(x: 0, y: -170)
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        canShowCallout = false
        frame = NSRect(x: 0, y: 0, width: 250, height: 300)
        centerOffset = CGPoint(x: 0, y: -170)
    }
}

// MARK: - Отрисовка маркеров (AppKit; паритет с Android makeNodeIcon/
// makeClusterIcon и SwiftUI-версиями macOS)

private enum MapMarkerRenderer {
    /// Маркер ноды: цветная точка с белой обводкой + имя в капсуле +
    /// бейдж hop-а. Выбранная — красная и крупнее (16 против 12), своя —
    /// зелёная, остальные — акцентный (паритет с dotColor macOS).
    static func nodeImage(name: String, isMine: Bool, isSelected: Bool,
                          hopBadge: Int?) -> NSImage {
        let dotSize: CGFloat = isSelected ? 16 : 12
        let strokeW: CGFloat = isSelected ? 2 : 1.5
        let textSize: CGFloat = 11
        let capPadH: CGFloat = 5
        let capPadV: CGFloat = 2
        let gap: CGFloat = 2
        let shadowPad: CGFloat = 3
        let badgeR: CGFloat = 7
        let badgePad: CGFloat = hopBadge != nil ? badgeR + 1 : 0

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: textSize,
                                     weight: isSelected ? .bold : .medium),
            .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: name, attributes: attrs)
        let textSizeMeasured = text.size()
        let capWidth = textSizeMeasured.width + capPadH * 2
        let capHeight = textSizeMeasured.height + capPadV * 2
        let width = max(dotSize, capWidth) + shadowPad * 2 + badgePad * 2
        let height = dotSize + gap + capHeight + shadowPad * 2 + badgePad
        // flipped: true — координаты сверху-влево (как Canvas Android)
        return NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
            let cx = width / 2
            let dotTop = shadowPad + badgePad
            let r = dotSize / 2
            let color: NSColor = isSelected ? .systemRed
                : (isMine ? .systemGreen : .controlAccentColor)
            // Точка: тень + закрашенный круг + белая обводка
            NSGraphicsContext.current?.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.33)
            shadow.set()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: cx - r + strokeW / 2,
                                        y: dotTop + strokeW / 2,
                                        width: dotSize - strokeW,
                                        height: dotSize - strokeW)).fill()
            NSGraphicsContext.current?.restoreGraphicsState()
            color.setStroke()
            NSBezierPath(ovalIn: NSRect(x: cx - r + strokeW / 2,
                                        y: dotTop + strokeW / 2,
                                        width: dotSize - strokeW,
                                        height: dotSize - strokeW)).stroke()
            // Капсула с именем
            let capLeft = cx - capWidth / 2
            let capTop = dotTop + dotSize + gap
            let capRect = NSRect(x: capLeft, y: capTop, width: capWidth, height: capHeight)
            NSColor(calibratedWhite: 0.16, alpha: 0.82).setFill()
            NSBezierPath(roundedRect: capRect, xRadius: capHeight / 2,
                         yRadius: capHeight / 2).fill()
            text.draw(at: NSPoint(x: cx - textSizeMeasured.width / 2,
                                  y: capTop + (capHeight - textSizeMeasured.height) / 2))
            // Бейдж hop-а (сверху справа точки)
            if let badge = hopBadge {
                let bcx = cx + r * 0.75
                let bcy = dotTop + r * 0.35
                let badgeRect = NSRect(x: bcx - badgeR, y: bcy - badgeR,
                                       width: badgeR * 2, height: badgeR * 2)
                NSColor.systemPurple.setFill()
                NSBezierPath(ovalIn: badgeRect).fill()
                NSColor.white.setStroke()
                let ring = NSBezierPath(ovalIn: badgeRect.insetBy(dx: 0.5, dy: 0.5))
                ring.lineWidth = 1
                ring.stroke()
                let badgeAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                    .foregroundColor: NSColor.white,
                ]
                let badgeText = NSAttributedString(string: "\(badge)",
                                                  attributes: badgeAttrs)
                let bs = badgeText.size()
                badgeText.draw(at: NSPoint(x: bcx - bs.width / 2, y: bcy - bs.height / 2))
            }
            return true
        }
    }

    /// Кружок кластера: диаметр по тиру числа членов (MapClustering.
    /// clusterSize) + белая обводка + число (паритет с Android
    /// makeClusterIcon / macOS clusterView).
    static func clusterImage(count: Int) -> NSImage {
        let size = CGFloat(MapClustering.clusterSize(count: count))
        let ring: CGFloat = 2
        return NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            let c = NSPoint(x: size / 2, y: size / 2)
            let r = size / 2 - ring / 2
            let circle = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r,
                                                     width: r * 2, height: r * 2))
            NSColor.controlAccentColor.setFill()
            circle.fill()
            NSColor.white.setStroke()
            circle.lineWidth = ring
            circle.stroke()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size * 0.42, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let text = NSAttributedString(string: "\(count)", attributes: attrs)
            let ts = text.size()
            text.draw(at: NSPoint(x: c.x - ts.width / 2, y: c.y - ts.height / 2))
            return true
        }
    }

    /// Точка геопозиции: красный пин (SF Symbol) + подпись «Геопозиция»
    /// в капсуле (паритет с SwiftUI-версией: mappin.circle.fill + Capsule).
    static func focusImage() -> NSImage {
        let label = "Геопозиция"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: label, attributes: attrs)
        let ts = text.size()
        let capWidth = ts.width + 10
        let capHeight = ts.height + 4
        let pinSize: CGFloat = 20
        let width = max(pinSize, capWidth) + 6
        let height = pinSize + 2 + capHeight + 6
        return NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
            let cx = width / 2
            if let symbol = NSImage(systemSymbolName: "mappin.circle.fill",
                                    accessibilityDescription: "Геопозиция")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pinSize,
                                                                      weight: .regular)),
               symbol.isTemplate {
                NSColor.systemRed.set()
                let rect = NSRect(x: cx - pinSize / 2, y: 3, width: pinSize, height: pinSize)
                symbol.draw(in: rect)
            }
            let capTop = pinSize + 2 + 3
            let capRect = NSRect(x: cx - capWidth / 2, y: capTop,
                                 width: capWidth, height: capHeight)
            NSColor(calibratedWhite: 0.16, alpha: 0.82).setFill()
            NSBezierPath(roundedRect: capRect, xRadius: capHeight / 2,
                         yRadius: capHeight / 2).fill()
            text.draw(at: NSPoint(x: cx - ts.width / 2,
                                  y: capTop + (capHeight - ts.height) / 2))
            return true
        }
    }
}

// MARK: - Балун (порт balloonCard macOS / NodeBalloonInfoWindow Android)

/// Балун с информацией о ноде (тап по маркеру на карте): имя, ID,
/// расстояние/пеленг, хопы, позиция + кнопка «Открыть чат» и закрытие.
/// Используется внутри NSHostingView в BalloonMarkerView — его кнопки
/// работают (нативное AppKit-представление).
fileprivate struct NodeBalloonCard: View {
    let node: MapView.PositionedNode
    let meshNode: MeshNode?
    let distanceText: String?
    let onClose: () -> Void
    let onOpenChat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(node.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: onClose) {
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
                if let distanceText {
                    Label(distanceText, systemImage: "ruler")
                        .font(.caption)
                }
                // Хопы до ноды (NodeInfo.hops_away; 0 — слышим напрямую)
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
            Button(action: onOpenChat) {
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
}