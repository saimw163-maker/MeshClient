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

    private struct PositionedNode: Identifiable {
        /// id включает координаты — аннотация пересоздаётся при смене позиции
        /// (иначе SwiftUI Map может показать устаревшее положение)
        let id: String
        let nodeNum: UInt32
        let name: String
        let coordinate: CLLocationCoordinate2D
        let isMine: Bool
        let isSelected: Bool
    }

    private var positionedNodes: [PositionedNode] {
        session.nodes.values.compactMap { node in
            guard let lat = node.latitude, let lon = node.longitude else { return nil }
            if lat == 0 && lon == 0 { return nil } // нулевая позиция = не задана
            return PositionedNode(id: "\(node.num)-\(Int((lat * 1e5).rounded()))-\(Int((lon * 1e5).rounded()))-\(node.num == session.highlightedNodeNum ? 1 : 0)",
                                  nodeNum: node.num,
                                  name: node.displayName,
                                  coordinate: CLLocationCoordinate2D(latitude: lat,
                                                                     longitude: lon),
                                  isMine: node.num == session.myNodeNum,
                                  isSelected: node.num == session.highlightedNodeNum)
        }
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
            // Трасса между своей нодой и выбранной (фокусной) — паритет
            // с Polyline на Android
            if let route = routeLineCoordinates {
                MapPolyline(coordinates: route)
                    .stroke(.orange, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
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
        .navigationSubtitle(positionedNodes.isEmpty
                            ? "Нет узлов с позицией"
                            : "Узлов с позицией: \(positionedNodes.count)")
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
        }
        .overlay(alignment: .topLeading) {
            if positionedNodes.isEmpty {
                Text(session.state == .connected || session.state == .connecting
                     ? "Узлы появятся здесь, как только рация услышит ноды с GPS-позицией"
                     : "Подключитесь к рации — карта заполнится позициями узлов")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(12)
            }
        }
        .onAppear {
            if !hasCentered {
                hasCentered = true
                centerOnFocus()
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
