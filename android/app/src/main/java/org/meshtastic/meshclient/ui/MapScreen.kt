package org.meshtastic.meshclient.ui

import android.content.Context
import android.content.res.Resources
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.BitmapDrawable
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import org.meshtastic.meshclient.Diagnostics
import org.meshtastic.meshclient.MapClusterer
import org.meshtastic.meshclient.MeshNode
import org.meshtastic.meshclient.MeshSession
import org.meshtastic.meshclient.MeshtasticService
import org.meshtastic.meshclient.NodePositionsExport
import org.meshtastic.meshclient.R
import org.meshtastic.meshclient.TraceRoutePath
import org.osmdroid.views.overlay.infowindow.MarkerInfoWindow
import android.view.View
import android.widget.TextView
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.TextButton
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.osmdroid.config.Configuration
import org.osmdroid.tileprovider.tilesource.TileSourceFactory
import org.osmdroid.util.BoundingBox
import org.osmdroid.util.GeoPoint
import org.osmdroid.views.MapView
import org.osmdroid.views.overlay.Marker
import org.osmdroid.views.overlay.Polyline
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Карта узлов (osmdroid, OSM-тайлы — без API-ключа).
 * Маркеры — ноды с известной позицией, у каждой имя в капсуле (паритет с
 * macOS MapView: выбранная (фокус) — красная и крупнее, своя — зелёная,
 * остальные — синие); тап по маркеру подсвечивает ноду и открывает личный
 * чат; масштаб камеры: свой узел (открытие карты) и фокус-нода (переход
 * из карточки «На карте») — в центре при zoom=17 (паритет с дефолтом
 * macOS MapView), bounding box ×1.4 для «Показать все».
 * Режим «В эфире»: фильтр по слышимости за час + циановые трассы от своей
 * ноды к каждой слышимой ноде (паритет с macOS MapView).
 *
 * focusPoint — точка геопозиции (тап по пузырю сообщения POSITION_APP
 * в чате): имеет приоритет над фокус-нодой — карта центрируется на ней
 * и рисуется красный маркер «Геопозиция».
 */
@Composable
fun MapScreen(
    version: Int,
    focusNodeNum: UInt?,
    focusPoint: Pair<Double, Double>? = null,
    onOpenChat: (UInt) -> Unit,
) {
    MeshtasticService.uiTick.value // подписка на тик в своём scope (см. NodesScreen)
    val service = MeshtasticService.instance ?: run {
        NotReadyPlaceholder()
        return
    }
    val session = service.session
    val context = LocalContext.current
    val ownNode = session.node(session.myNodeNum)
    // Своя нода тоже на карте (зелёный маркер — порт macOS); nodesSnapshot
    // её исключает, поэтому добавляем явно. (0,0) = GPS без фикса / позиция
    // не задана — не маркер (паритет с MapView macOS: «нулевая позиция =
    // не задана»)
    // Режим «В эфире»: показывать только ноды, слышанные за последний час
    // (тот же критерий, что у фильтра «Слышимые» в списке нод —
    // isRecentlyHeard) + циановые трассы от своей ноды к каждой слышимой
    var heardOnly by remember { mutableStateOf(false) }

    val nodesWithGeo = (session.nodesSnapshot() + listOfNotNull(ownNode))
        .filter { it.hasValidPosition }
        .filter { !heardOnly || it.isRecentlyHeard() } // режим «В эфире»
        .distinctBy { it.num }

    // Экспорт позиций (0.13.0 §3; паритет с macOS MapView «Экспорт позиций…»):
    // диалог формата → SAF-ланчер → запись байтов (порт паттерна экспорта
    // ChatScreen; построители — чистый NodePositionsExport)
    val exportScope = rememberCoroutineScope()
    var positionExportPoints by remember {
        mutableStateOf<List<NodePositionsExport.Point>>(emptyList())
    }
    var showPositionExportFormat by remember { mutableStateOf(false) }
    val exportGpxLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("application/gpx+xml")
    ) { uri ->
        val pts = positionExportPoints
        exportScope.launch {
            writePositionBytes(
                context, uri,
                NodePositionsExport.bytes(pts, NodePositionsExport.Format.GPX),
                NodePositionsExport.suggestedFilename(NodePositionsExport.Format.GPX),
            )
        }
    }
    val exportKmlLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("application/vnd.google-earth.kml+xml")
    ) { uri ->
        val pts = positionExportPoints
        exportScope.launch {
            writePositionBytes(
                context, uri,
                NodePositionsExport.bytes(pts, NodePositionsExport.Format.KML),
                NodePositionsExport.suggestedFilename(NodePositionsExport.Format.KML),
            )
        }
    }

    val mapView = remember {
        MapView(context).apply {
            setTileSource(TileSourceFactory.MAPNIK)
            setMultiTouchControls(true)
            controller.setZoom(5.0)
        }
    }

    // Конфигурация osmdroid (UserAgent обязателен по политике OSM)
    DisposableEffect(Unit) {
        val config = Configuration.getInstance()
        config.load(context, context.getSharedPreferences("osmdroid", Context.MODE_PRIVATE))
        config.userAgentValue = context.packageName
        onDispose { }
    }

    // Жизненный цикл MapView (тайлы грузятся только в active-состоянии)
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> mapView.onResume()
                Lifecycle.Event.ON_PAUSE -> mapView.onPause()
                else -> {}
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        // Новый MapView создаётся уже после ON_RESUME activity — observer
        // не перепроигрывает пропущенные события: инициализируем сразу
        if (lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
            mapView.onResume()
        }
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            mapView.onPause()
        }
    }

    // Кластеризация (ROADMAP 1.0.0 п.7; паритет с macOS MapView clusterItems):
    // своя нода и фокусная не кластеризуются (всегда одиночные). Размер ячейки
    // из видимого span долготы; коммит только после оседания камеры (при
    // зум-анимации без пересчётов; пан span не меняет → без пересчёта —
    // сетка абсолютная). Опрос projection.getVisibleCoords 250 мс + окно
    // стабильности 300 мс.
    var clusterCellLon by remember { mutableStateOf<Double?>(null) }
    LaunchedEffect(Unit) {
        var pending: Double? = null
        var pendingSince = 0L
        while (true) {
            val cell = try {
                val bbox = mapView.boundingBox
                val span = bbox.lonEast - bbox.lonWest
                if (span > 0.0 && span < 360.0) {
                    span / MapClusterer.CELLS_ACROSS
                } else {
                    null
                }
            } catch (e: Exception) {
                null
            }
            val now = System.currentTimeMillis()
            if (cell != null && cell != pending) {
                pending = cell
                pendingSince = now
            }
            if (cell != null && cell == pending && now - pendingSince >= 300) {
                clusterCellLon = cell
                pending = null
            }
            delay(250)
        }
    }

    // Флаг «показали всю сеть» (ручной пан/зум не сбрасываем)
    var hasFitAll by remember { mutableStateOf(false) }
    // Позиция своей ноды, на которую центрировали карту: существенная
    // смена (＞~1 км — пользователь задал новые координаты в настройках)
    // переносит центр обратно на свою ноду — она всегда в центре
    var lastOwnCenter by remember { mutableStateOf<Pair<Double, Double>?>(null) }

    // Маркеры: обновления данных только обновляют маркеры, ручной пан/зум
    // пользователя не сбрасывается. focusNodeNum в ключе: смена фокуса
    // перекрашивает маркер (красный + bold-имя).
    // Ключ — ЗНАЧЕНИЯ координат: MeshNode — мутабельный data class, и
    // обновления (setFixedPosition, nodeinfo) мутируют экземпляры на месте —
    // список ссылок «равен» сам себе по значению, и LaunchedEffect с
    // ссылками не перезапустился бы при смене позиции ноды
    // Ключ маркеров — КВАНТОВАННАЯ позиция (~1 м, 1e-5 градуса): при живом
    // эфире (250+ нод, обновления nodeinfo/позиций) точные координаты
    // меняются постоянно → эффект маркеров перезапускался на каждый апдейт
    // (clear + re-add всех маркеров + invalidate) → мерцание/«плавание»
    // маркеров и осиротевший балун (ручной тест 25.12). Квант <1 м не
    // пропускает заметных перемещений, но отсекает дрейф/шум.
    val markersKey = nodesWithGeo.map {
        Triple(it.num, (it.latitude!! * 1e5).roundToInt(), (it.longitude!! * 1e5).roundToInt())
    }

    // Маршрут трассировки фокусной ноды (фича 2.4): полилайн по hop-нодам
    // с бейджами (паритет с macOS MapView.traceRoute). nil — нет данных
    // (пустой маршрут / нет позиций у hop-ов / нет позиции своей ноды) —
    // карта рисует прежнюю прямую «своя—целевая».
    val focusRoute = focusNodeNum?.let { session.node(it)?.tracerouteRoute }
    val traceRoute = remember(markersKey, focusRoute, focusNodeNum, session.myNodeNum) {
        val ownNum = session.myNodeNum
        if (focusNodeNum == null || focusNodeNum == ownNum || ownNum == 0u
            || ownNode?.hasValidPosition != true
        ) {
            null
        } else {
            TraceRoutePath.build(
                route = focusRoute,
                ownNodeNum = ownNum,
                positions = nodesWithGeo.associate {
                    it.num to (it.latitude!! to it.longitude!!)
                },
            )?.takeIf { path -> path.points.size >= 2 }
            // Требование бейджа убрано (P3-хвост ревью 06 — легенда «прямая
            // связь» была мертва): прямой маршрут (своя нода — целевая, без
            // промежуточных hop-ов) теперь рисуется трассой, легенда достижима.
            // Геометрия <2 точек не рисуется (гард addRouteLine + легенда);
            // паритет с macOS MapView.traceRoute (points.count >= 2)
        }
    }

    LaunchedEffect(markersKey, session.myNodeNum, focusNodeNum, focusPoint, traceRoute,
                   heardOnly, clusterCellLon) {
        mapView.overlays.clear()
        // Трасса между своей нодой и выбранной (фокусной) — под маркерами
        addRouteLine(mapView, session, context, focusNodeNum, traceRoute)
        // Режим «В эфире»: циановые трассы от своей ноды к каждой слышимой
        // ноде с позицией (паритет с macOS MapView.heardTraces)
        if (heardOnly) {
            addHeardTraces(mapView, session, nodesWithGeo,
                           context.resources.displayMetrics.density)
        }
        // Балун с информацией о ноде — один экземпляр на все маркеры:
        // showInfoWindow передаёт маркер в onOpen, NodeMarker несёт nodeNum
        val balloonWindow = NodeBalloonInfoWindow(session, onOpenChat, mapView)
        // Бейджи hop-ов маршрута трассировки (номер ноды → номер «1», «2», …)
        val hopBadges = traceRoute?.points
            ?.filter { it.badge != null }
            ?.groupBy({ it.nodeNum }, { it.badge!! })
            ?.mapValues { it.value.first() }
            ?: emptyMap()
        // Маркеры нод: кластеризация (ROADMAP 1.0.0 п.7; паритет с macOS
        // MapView clusterItems) — своя нода и фокусная не кластеризуются
        // (всегда одиночные, рисуются поверх кластеров); тап по кластеру →
        // зум на ограничивающий прямоугольник членов. Без данных камеры
        // (clusterCellLon == null) — одиночные маркеры (старое поведение).
        val cellLon = clusterCellLon
        val items: List<MapClusterer.Item> =
            if (cellLon != null && nodesWithGeo.size > 1) {
                MapClusterer.cluster(
                    nodesWithGeo,
                    cellLon = cellLon,
                    excluded = setOfNotNull(
                        session.myNodeNum.takeIf { it != 0u },
                        focusNodeNum,
                    ),
                )
            } else {
                nodesWithGeo.map { MapClusterer.Item.Single(it) }
            }
        items.forEach { item ->
            when (item) {
                is MapClusterer.Item.Single -> {
                    val node = item.node
                    val isOwn = session.myNodeNum != 0u && node.num == session.myNodeNum
                    val isFocus = focusNodeNum != null && node.num == focusNodeNum
                    // Цвет маркера (паритет с macOS MapView.dotColor):
                    // выбранная — красная, своя — зелёная, остальные —
                    // акцентный синий
                    val color = when {
                        isFocus -> COLOR_MARKER_FOCUS
                        isOwn -> COLOR_MARKER_OWN
                        else -> COLOR_MARKER_OTHER
                    }
                    val marker = NodeMarker(mapView, node.num)
                    // У каждой ноды — точка с именем в капсуле (паритет с
                    // macOS Annotation: подпись видна всегда, а не только
                    // у фокуса)
                    val (icon, anchorV) =
                        makeNodeIcon(context.resources, node.displayName, color,
                                     isFocus, hopBadges[node.num])
                    marker.setIcon(icon)
                    marker.setAnchor(0.5f, anchorV)
                    marker.position = GeoPoint(node.latitude!!, node.longitude!!)
                    marker.title = node.displayName
                    marker.snippet = buildString {
                        node.hopsAway?.let {
                            append(
                                context.resources.getQuantityString(
                                    R.plurals.common_hops, it.toInt(), it.toInt(),
                                ),
                            )
                        }
                        node.altitude?.let {
                            if (isNotEmpty()) append(", ")
                            append(context.getString(R.string.common_meters, it))
                        }
                    }
                    marker.setInfoWindow(balloonWindow)
                    // Тап по маркеру → балун с информацией о ноде (чат —
                    // кнопка в балуне; порт macOS MapView: клик по точке
                    // переключает балун)
                    marker.setOnMarkerClickListener { m, _ ->
                        m.showInfoWindow()
                        true
                    }
                    mapView.overlays.add(marker)
                }
                is MapClusterer.Item.Cluster -> {
                    // Кружок с числом членов (паритет с macOS clusterView);
                    // тап → зум на bounding box членов (без балуна)
                    val marker = Marker(mapView)
                    marker.setIcon(makeClusterIcon(context.resources,
                                                   item.group.members.size))
                    marker.setAnchor(0.5f, 0.5f)
                    marker.position = GeoPoint(item.group.centroidLat,
                                               item.group.centroidLon)
                    marker.title = context.resources.getQuantityString(
                        R.plurals.map_cluster_nodes, item.group.members.size,
                        item.group.members.size,
                    )
                    marker.setOnMarkerClickListener { _, _ ->
                        zoomToCluster(mapView, item.group.members)
                        true
                    }
                    mapView.overlays.add(marker)
                }
            }
        }
        // Точка геопозиции (тап по пузырю POSITION_APP в чате): красный
        // маркер-пин с подписью (паритет с macOS MapView: Annotation-пин)
        focusPoint?.let { (lat, lon) ->
            val marker = Marker(mapView)
            val (icon, anchorV) = makeNodeIcon(context.resources,
                                               context.getString(R.string.map_geoposition),
                                               COLOR_MARKER_FOCUS, true)
            marker.setIcon(icon)
            marker.setAnchor(0.5f, anchorV)
            marker.position = GeoPoint(lat, lon)
            marker.title = context.getString(R.string.map_geoposition)
            mapView.overlays.add(marker)
        }
        mapView.invalidate()
    }

    // Ключ позиции своей ноды (ячейка ~550 м): эффект центрирования
    // перезапускается при существенных изменениях позиции; дрейф GPS
    // внутри ячейки эффект не будит
    val ownPosGrid = ownNode?.takeIf { it.hasValidPosition }?.let { n ->
        (n.latitude!! * 200).roundToInt() to (n.longitude!! * 200).roundToInt()
    }

    // Центр карты: 1) фокус-нода — переход из карточки ноды («На карте»,
    // тап по маркеру): нода в центре карты при zoom=17 по её координатам;
    // 2) своя нода — в центре при zoom=17;
    // повторное центрирование при смене её позиции ＞~1 км (задал новые
    // координаты в настройках — карта следует за своей нодой); 3) ни
    // фокуса, ни своей позиции нет — «Показать все» при первом появлении
    // нод (вся mesh-сеть, как centerOnAll macOS)
    LaunchedEffect(focusNodeNum, focusPoint, ownPosGrid, nodesWithGeo.isEmpty()) {
        // Точка геопозиции (из чата) имеет приоритет над фокусом-нодой
        if (focusPoint != null) {
            Diagnostics.log("map: effect point — lat=${focusPoint.first} lon=${focusPoint.second}")
            centerOnZoom(mapView, focusPoint.first, focusPoint.second, NODE_ZOOM, mode = "point")
            return@LaunchedEffect
        }
        val focus = focusNodeNum?.let { session.node(it) }
        if (focus != null && focus.hasValidPosition) {
            // Диагностика: кто такой focus и что читает эффект
            Diagnostics.log("map: effect focus — num=${focusNodeNum} lat=${focus.latitude} lon=${focus.longitude} manual=${session.manualPosition}")
            centerOnZoom(mapView, focus.latitude!!, focus.longitude!!, NODE_ZOOM, mode = "focus")
            return@LaunchedEffect
        }
        val own = session.node(session.myNodeNum)
        if (own != null && own.hasValidPosition) {
            val lat = own.latitude!!
            val lon = own.longitude!!
            val last = lastOwnCenter
            // Диагностика: что читает эффект про свою ноду
            Diagnostics.log("map: effect own — myNode=${session.myNodeNum} num=${own.num} lat=$lat lon=$lon manual=${session.manualPosition} last=$last")
            // Существенная смена позиции своей ноды (＞~1 км): центр
            // обратно на свою ноду. Дрейф GPS ＜1 км пан/зум не сбрасывает
            if (last == null || abs(last.first - lat) > 0.01 || abs(last.second - lon) > 0.01) {
                lastOwnCenter = lat to lon
                centerOnZoom(mapView, lat, lon, NODE_ZOOM, mode = "own")
            }
            return@LaunchedEffect
        }
        if (!hasFitAll && nodesWithGeo.isNotEmpty()) {
            hasFitAll = true
            fitAllNodes(mapView, nodesWithGeo)
        }
    }

    Column(Modifier.fillMaxSize()) {
        // Кнопки — ОДИНАКОВОГО размера: weight(1f) делит ширину строки
        // поровну между тремя кнопками (разная ширина «В эфире» / «Показать
        // все» / «📤 Позиции» по содержимому бросалась в глаза — 25.12).
        // Подписи уменьшены 13→11 sp, горизонтальный padding 24→12 dp
        // (HEADER_BUTTON_PADDING), чтобы «Показать все» уверенно помещалось
        // в равную долю (~121 dp на 411-dp экране, ~104 dp на 360-dp);
        // maxLines=1 + Ellipsis — страховка от переноса строк (двухстрочный
        // заголовок ломал раскладку, коммит b73747e). Сводка своей ноды
        // убрана по запросу (25.12) — карте достаётся больше места.
        Surface(color = MaterialTheme.colorScheme.surfaceVariant) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.End,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                // Режим «В эфире» (паритет с macOS MapView: Toggle(isOn) +
                // Label("В эфире", systemImage: "dot.radiowaves.left.and.right")).
                // Метка и иконка ПОСТОЯННЫЕ (всегда видны, фиксированный размер):
                // «✓ В эфире» меняло ширину кнопки → Row(Arrangement.End) сдвигал
                // все кнопки при переключении («плавание» — ручной тест 25.12).
                // Активность — только цветом контейнера/текста/иконки.
                Button(
                    onClick = { heardOnly = !heardOnly },
                    modifier = Modifier.weight(1f),
                    contentPadding = HEADER_BUTTON_PADDING,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = if (heardOnly) COLOR_HEARD_ONLY_BTN
                        else MaterialTheme.colorScheme.secondaryContainer,
                        contentColor = if (heardOnly) androidx.compose.ui.graphics.Color.White
                        else MaterialTheme.colorScheme.onSecondaryContainer,
                    ),
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        RadioWaveIcon(Modifier.size(12.dp))
                        Spacer(Modifier.width(5.dp))
                        Text(stringResource(R.string.map_on_air), fontSize = 11.sp,
                             maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
                Spacer(Modifier.width(8.dp))
                Button(
                    onClick = { fitAllNodes(mapView, nodesWithGeo) },
                    modifier = Modifier.weight(1f),
                    contentPadding = HEADER_BUTTON_PADDING,
                    enabled = nodesWithGeo.isNotEmpty(),
                ) {
                    Text(stringResource(R.string.map_show_all), fontSize = 11.sp,
                         maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                Spacer(Modifier.width(8.dp))
                // Экспорт позиций (0.13.0 §3; паритет с macOS MapView-меню)
                Button(
                    onClick = {
                        positionExportPoints = nodesWithGeo.mapNotNull { node ->
                            val lat = node.latitude ?: return@mapNotNull null
                            val lon = node.longitude ?: return@mapNotNull null
                            NodePositionsExport.Point(
                                node.num, node.displayName, lat, lon, node.altitude)
                        }
                        showPositionExportFormat = true
                    },
                    modifier = Modifier.weight(1f),
                    contentPadding = HEADER_BUTTON_PADDING,
                    enabled = nodesWithGeo.isNotEmpty(),
                ) {
                    Text(stringResource(R.string.map_positions), fontSize = 11.sp,
                         maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
        Spacer(Modifier.height(4.dp))
        Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
            AndroidView(
                factory = { mapView },
                modifier = Modifier.fillMaxWidth().fillMaxHeight(),
            )
            // Легенда маршрута трассировки (низ-лево; паритет с оверлеем
            // macOS MapView): число hop-ов + сколько пропущено в геометрии.
            // Раньше легенда была только на macOS (TraceRoutePath.legend на
            // Android не вызывалась — P3-хвост ревью 06)
            traceRoute?.let { path ->
                Text(
                    TraceRoutePath.legend(path.hopCount, path.missingCount),
                    fontSize = 12.sp,
                    color = androidx.compose.ui.graphics.Color.White,
                    modifier = Modifier
                        .align(Alignment.BottomStart)
                        .padding(12.dp)
                        .background(
                            androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.55f),
                            RoundedCornerShape(12.dp),
                        )
                        .padding(horizontal = 8.dp, vertical = 4.dp),
                )
            }
        }
    }

    // Экспорт позиций (0.13.0 §3): диалог выбора формата (порт меню macOS
    // MapView «Экспорт позиций…»)
    if (showPositionExportFormat) {
        AlertDialog(
            onDismissRequest = { showPositionExportFormat = false },
            title = { Text(stringResource(R.string.export_positions_title)) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(R.string.export_positions_caption))
                    TextButton(onClick = {
                        showPositionExportFormat = false
                        exportGpxLauncher.launch(
                            NodePositionsExport.suggestedFilename(NodePositionsExport.Format.GPX))
                    }) { Text("GPX") }
                    TextButton(onClick = {
                        showPositionExportFormat = false
                        exportKmlLauncher.launch(
                            NodePositionsExport.suggestedFilename(NodePositionsExport.Format.KML))
                    }) { Text("KML") }
                }
            },
            confirmButton = {
                TextButton(onClick = { showPositionExportFormat = false }) { Text(stringResource(R.string.common_cancel)) }
            },
        )
    }
}

/** Запись экспорта позиций (0.13.0 §3; порт writeExportBytes — данные уже
    построены, на IO; Toast — на main). */
private suspend fun writePositionBytes(context: Context, uri: android.net.Uri?,
                                       bytes: ByteArray, fileName: String) {
    if (uri == null) return // пользователь отменил выбор файла
    try {
        withContext(Dispatchers.IO) {
            context.contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
        }
        Diagnostics.log("Экспорт позиций: $fileName (${bytes.size} байт)")
        Toast.makeText(
            context,
            context.getString(R.string.export_positions_done, fileName),
            Toast.LENGTH_SHORT,
        ).show()
    } catch (e: Exception) {
        Diagnostics.log("Ошибка экспорта позиций: $fileName — ${e.message}")
        Toast.makeText(
            context,
            context.getString(
                R.string.common_export_error,
                e.message ?: context.getString(R.string.common_unknown_error),
            ),
            Toast.LENGTH_LONG,
        ).show()
    }
}

// Цвета маркеров (паритет с macOS MapView.dotColor: выбранная — красная,
// своя — зелёная, остальные — акцентный цвет)
private val COLOR_MARKER_FOCUS = 0xFFE53935.toInt()
private val COLOR_MARKER_OWN = 0xFF4CAF50.toInt()
private val COLOR_MARKER_OTHER = 0xFF2196F3.toInt()

/** Цвет линии-трассы между своей нодой и выбранной (пунктир) */
private val COLOR_ROUTE_LINE = 0xFFFF6D00.toInt()

/** Цвет маршрута трассировки по hop-нодам (пунктир; паритет с
    MapPolyline(.purple) на macOS — фиолетовый, отличается от оранжевой
    прямой «своя—целевая») и номерных бейджей hop-ов */
private val COLOR_TRACE_ROUTE = 0xFF9C27B0.toInt()

/** Трассы «в эфире» «своя нода → слышимые ноды» — ярко-жёлтый #FFEA00
 *  (запросы 28.12: зелёный/циан плохо читались на карте — тонкая пунктирная
 *  линия теряется при любом цвете; решение: сплошная толстая линия + тёмная
 *  оправа COLOR_HEARD_CASING — картографический стиль «casing», читается
 *  на любом фоне; жёлтый — самый светлый, контрастен зелени/воде/серому;
 *  отличим от оранжевой фокус-трассы #FF6D00 и фиолетовой трассы маршрута
 *  #9C27B0; паритет с macOS MapView) */
private val COLOR_HEARD_TRACE = 0xFFFFEA00.toInt()

/** Оправа трасс «в эфире» — чёрная ~90% под жёлтой линией (контраст на
 *  светлых тайлах; на тёмных почти невидима — там работает жёлтый) */
private val COLOR_HEARD_CASING = 0xE6000000.toInt()

/** Compose-цвет кнопки «В эфире» во включённом состоянии (#4CAF50 — цвет
    маркера своей ноды; трассы «в эфире» — циан, COLOR_HEARD_TRACE #00E5FF;
    Int-константы COLOR_* выше — для osmdroid-канвы).
    ВАЖНО: float-конструктор RGB — Color(ULong) с «сырым» 0xAARRGGBB в новом
    Compose интерпретируется как упакованный цвет с ID цветового пространства
    (ArrayIndexOutOfBoundsException при отрисовке фона кнопки) */
private val COLOR_HEARD_ONLY_BTN = androidx.compose.ui.graphics.Color(
    red = 0x4C / 255f, green = 0xAF / 255f, blue = 0x50 / 255f)

/**
 * Padding кнопок заголовка карты: горизонтальный уменьшен (дефолт Material3
 * Button — 24 dp) под подписи 11 sp, чтобы три одинаковые кнопки (weight 1f)
 * помещались даже на 360-dp экранах; вертикальный — дефолтный Material3
 * (8 dp, ButtonDefaults.ButtonVerticalPadding), высота кнопок не меняется.
 */
private val HEADER_BUTTON_PADDING = PaddingValues(horizontal = 12.dp, vertical = 8.dp)

/**
 * Иконка «в эфире» — точка + лучи по бокам (паритет с macOS MapView Toggle:
 * systemImage "dot.radiowaves.left.and.right"). Размер ВСЕГДА фиксированный:
 * иконка не появляется/исчезает при переключении (меняется только цвет —
 * LocalContentColor вместе с текстом кнопки), поэтому ширина кнопки не
 * зависит от состояния и Row(Arrangement.End) не сдвигается.
 */
@Composable
private fun RadioWaveIcon(modifier: Modifier = Modifier) {
    val tint = LocalContentColor.current
    Canvas(modifier) {
        val w = size.minDimension
        val cx = size.width / 2f
        val cy = size.height / 2f
        // Точка (центр)
        drawCircle(tint, radius = w * 0.10f, center = Offset(cx, cy))
        // Лучи — по дуге слева и справа от точки (две концентрические пары)
        val waveStroke = Stroke(w * 0.10f)
        listOf(w * 0.28f, w * 0.44f).forEach { r ->
            val topLeft = Offset(cx - r, cy - r)
            val box = Size(r * 2, r * 2)
            drawArc(color = tint, startAngle = 130f, sweepAngle = 100f,
                    useCenter = false, topLeft = topLeft, size = box, style = waveStroke)
            drawArc(color = tint, startAngle = -50f, sweepAngle = 100f,
                    useCenter = false, topLeft = topLeft, size = box, style = waveStroke)
        }
    }
}

/**
 * Зум вида «нода в центре» — своя нода при открытии карты и фокус-нода
 * при переходе из карточки («На карте»): zoom=17 (уличный уровень;
 * паритет с дефолтом macOS MapView — было 16). «Показать все» —
 * bounding box ×1.4.
 */
private const val NODE_ZOOM = 17.0

/**
 * Центрирование на точку с фиксированным зумом (виды «нода в центре»:
 * своя нода при открытии карты и фокус-нода из карточки — zoom=17,
 * паритет с дефолтом macOS MapView). setCenter+setZoom не зависят от размера view
 * (в отличие от zoomToBoundingBox, вычисляющего зум из размеров
 * вьюпорта) — надёжны через post даже до первого layout; setCenter
 * центрирует проекцию ровно на координатах точки — нода точно в центре
 * экрана.
 */
private fun centerOnZoom(mapView: MapView, lat: Double, lon: Double,
                         zoom: Double, mode: String) {
    mapView.post {
        val zoomBefore = mapView.zoomLevelDouble
        mapView.controller.setCenter(GeoPoint(lat, lon))
        mapView.controller.setZoom(zoom)
        mapView.invalidate()
        Diagnostics.log("map: $mode — center=%.5f,%.5f zoom %.1f→%.1f"
            .format(lat, lon, zoomBefore, zoom))
    }
}

/**
 * Центрирование на точку + зум (паритет с macOS centerOnFocus: по
 * умолчанию регион 0.05° × 0.05° — тот же географический масштаб, что и
 * на Mac, независимо от размера экрана).
 */
private fun centerOnPoint(mapView: MapView, lat: Double, lon: Double,
                          spanDeg: Double = 0.05, mode: String = "focus") {
    // ВАЖНО: порядок аргументов osmdroid BoundingBox — (north, east, south,
    // west), не (south, west, north, east)! Перепутанный порядок переворачивал
    // box (юг северее севера) — safeBox «чинил» его в полосу 0.01°, и карта
    // центрировалась в ~5 км севернее цели: своя нода никогда не была в центре
    zoomToFitBox(
        mapView,
        BoundingBox(
            lat + spanDeg / 2, lon + spanDeg / 2, // north, east
            lat - spanDeg / 2, lon - spanDeg / 2, // south, west
        ),
        mode = mode,
    )
}

/**
 * Линия маршрута. Маршрут трассировки (фича 2.4): полилайн по hop-нодам с
 * позициями (hop-ы без позиции пропущены в геометрии — TraceRoutePath);
 * фиолетовый пунктир — отличается от прежней прямой. Нет данных маршрута —
 * прежняя трасса между своей нодой и выбранной (фокусной) нодой (паритет с
 * MapPolyline на macOS). Рисуется под маркерами. Нет линии — без фокуса /
 * фокус == своя / у кого-то нет позиции.
 */
private fun addRouteLine(
    mapView: MapView,
    session: MeshSession,
    context: Context,
    focusNodeNum: UInt?,
    traceRoute: TraceRoutePath.Path?,
) {
    val d = context.resources.displayMetrics.density
    if (traceRoute != null && traceRoute.points.size >= 2) {
        val route = Polyline(mapView)
        route.setPoints(traceRoute.points.map { GeoPoint(it.latitude, it.longitude) })
        route.outlinePaint.color = COLOR_TRACE_ROUTE
        route.outlinePaint.strokeWidth = 2.5f * d
        route.outlinePaint.pathEffect = DashPathEffect(floatArrayOf(8f * d, 5f * d), 0f)
        mapView.overlays.add(route)
        return
    }
    val ownNum = session.myNodeNum
    if (focusNodeNum == null || focusNodeNum == ownNum || ownNum == 0u) return
    val own = session.node(ownNum) ?: return
    val focus = session.node(focusNodeNum) ?: return
    if (!own.hasValidPosition || !focus.hasValidPosition) return
    val line = Polyline(mapView)
    line.setPoints(
        listOf(
            GeoPoint(own.latitude!!, own.longitude!!),
            GeoPoint(focus.latitude!!, focus.longitude!!),
        )
    )
    line.outlinePaint.color = COLOR_ROUTE_LINE
    line.outlinePaint.strokeWidth = 2.5f * d
    line.outlinePaint.pathEffect = DashPathEffect(floatArrayOf(8f * d, 5f * d), 0f)
    mapView.overlays.add(line)
}

/**
 * Трассы «в эфире» «своя нода → слышимые ноды» (режим «В эфире»; паритет с
 * macOS MapView.heardTraces): от позиции своей ноды к каждой переданной
 * ноде с позицией (своя нода не подключается к себе). Рисуется под
 * маркерами. Нет позиции своей ноды — трассы не рисуются (не от чего).
 *
 * Стиль «casing» (запросы 28.12 — тонкие пунктирные линии плохо видимы):
 * два прохода — сначала тёмная оправа (6dp), сверху сплошная яркая линия
 * (3.5dp); все оправы добавляются раньше всех ядер, чтобы ядра были поверх.
 */
private fun addHeardTraces(mapView: MapView, session: MeshSession,
                           nodes: List<MeshNode>, density: Float) {
    val ownNum = session.myNodeNum
    if (ownNum == 0u) return
    val own = session.node(ownNum) ?: return
    if (!own.hasValidPosition) return
    val ownPoint = GeoPoint(own.latitude!!, own.longitude!!)
    val heard = nodes.filter { it.num != ownNum }
    // Проход 1: тёмные оправы (контраст на светлых тайлах)
    heard.forEach { node ->
        val casing = Polyline(mapView)
        casing.setPoints(listOf(ownPoint, GeoPoint(node.latitude!!, node.longitude!!)))
        casing.outlinePaint.color = COLOR_HEARD_CASING
        casing.outlinePaint.strokeWidth = 6f * density
        casing.outlinePaint.strokeCap = Paint.Cap.ROUND
        casing.outlinePaint.strokeJoin = Paint.Join.ROUND
        mapView.overlays.add(casing)
    }
    // Проход 2: яркие сплошные ядра (поверх всех оправ)
    heard.forEach { node ->
        val line = Polyline(mapView)
        line.setPoints(listOf(ownPoint, GeoPoint(node.latitude!!, node.longitude!!)))
        line.outlinePaint.color = COLOR_HEARD_TRACE
        line.outlinePaint.strokeWidth = 3.5f * density
        line.outlinePaint.strokeCap = Paint.Cap.ROUND
        line.outlinePaint.strokeJoin = Paint.Join.ROUND
        mapView.overlays.add(line)
    }
}

/**
 * «Показать все» — вписать все ноды с позициями в вид (паритет с macOS
 * MapView.centerOnAll): нет нод — ничего не меняем; одна нода — регион
 * 0.05° × 0.05°; несколько — центр bounding box, запас 1.4× (минимум
 * 0.02°) — ~20% полей с каждой стороны.
 */
private fun fitAllNodes(mapView: MapView, nodes: List<MeshNode>) {
    if (nodes.isEmpty()) return
    if (nodes.size == 1) {
        centerOnPoint(mapView, nodes[0].latitude!!, nodes[0].longitude!!)
        return
    }
    var minLat = Double.MAX_VALUE
    var maxLat = -Double.MAX_VALUE
    var minLon = Double.MAX_VALUE
    var maxLon = -Double.MAX_VALUE
    nodes.forEach { node ->
        val lat = node.latitude!!
        val lon = node.longitude!!
        minLat = minOf(minLat, lat)
        maxLat = maxOf(maxLat, lat)
        minLon = minOf(minLon, lon)
        maxLon = maxOf(maxLon, lon)
    }
    val centerLat = (minLat + maxLat) / 2
    val centerLon = (minLon + maxLon) / 2
    val spanLat = maxOf((maxLat - minLat) * 1.4, 0.02)
    val spanLon = maxOf((maxLon - minLon) * 1.4, 0.02)
    // ВАЖНО: порядок аргументов osmdroid BoundingBox — (north, east, south,
    // west), не (south, west, north, east) (см. комментарий в centerOnPoint)
    zoomToFitBox(
        mapView,
        BoundingBox(
            centerLat + spanLat / 2, centerLon + spanLon / 2, // north, east
            centerLat - spanLat / 2, centerLon - spanLon / 2, // south, west
        ),
        mode = "fitAll(${nodes.size})",
    )
}

/**
 * Вписывание bounding box в вид — с ожиданием реального размера MapView.
 *
 * Гонка: LaunchedEffect может вызвать центрирование до первого layout —
 * MapView.width/height = 0, и osmdroid zoomToBoundingBox при нулевом
 * размере считает невалидный зум: карта оставалась на дефолтном центре
 * osmdroid (0,0 — открытый океан), своя нода и маркеры не показывались.
 * Поэтому: post + повтор (каждые 50 мс, до ~2 с), пока view не получит
 * размер; результат — в журнал диагностики (проверка по logcat).
 */
private fun zoomToFitBox(mapView: MapView, box: BoundingBox, mode: String, attempt: Int = 0) {
    mapView.post {
        val w = mapView.width
        val h = mapView.height
        if (w <= 0 || h <= 0) {
            if (attempt < 40) {
                mapView.postDelayed({ zoomToFitBox(mapView, box, mode, attempt + 1) }, 50)
            } else {
                Diagnostics.log("map: $mode — MapView без размера, центрирование пропущено")
            }
            return@post
        }
        val zoomBefore = mapView.zoomLevelDouble
        val safe = safeBox(box)
        mapView.zoomToBoundingBox(safe, true)
        mapView.invalidate()
        // zoomLevelDouble (double), а не zoomLevel (Int): %f с Integer
        // ронял приложение (IllegalFormatConversionException)
        Diagnostics.log("map: $mode — center=%.5f,%.5f size=%dx%d zoom %.1f→%.1f"
            .format((safe.latSouth + safe.latNorth) / 2,
                    (safe.lonWest + safe.lonEast) / 2,
                    w, h, zoomBefore, mapView.zoomLevelDouble))
        // Финальное состояние после анимации osmdroid (первый лог пишется
        // до её старта): фактический зум и центр карты
        mapView.postDelayed({
            val c = mapView.mapCenter
            Diagnostics.log("map: $mode — final zoom=%.1f center=%.4f,%.4f"
                .format(mapView.zoomLevelDouble, c.latitude, c.longitude))
        }, 1500)
    }
}

/**
 * Ограничение bounding box для osmdroid.
 *
 * Широта дальше ±85° (особенность проекции Меркатора — вблизи полюсов
 * координаты уходят в бесконечность) и долготный span больше 360° ломают
 * zoomToBoundingBox: центр карты уезжал на антиподмеридиан (наблюдался
 * final center=-175 при запрошенном +5). MapKit на macOS ограничивает
 * регион автоматически, здесь — явно.
 */
private fun safeBox(box: BoundingBox): BoundingBox {
    var south = box.latSouth.coerceIn(-85.0, 85.0)
    var north = box.latNorth.coerceIn(-85.0, 85.0)
    if (north <= south) north = minOf(south + 0.01, 85.0)
    val west0 = box.lonWest
    var west = west0
    var east = box.lonEast
    if (east - west >= 360.0) {
        west = -180.0
        east = 180.0
    } else {
        // Завернуть западную границу в [-180, 180), сохранив span
        west = ((west + 180.0) % 360.0 + 360.0) % 360.0 - 180.0
        east = west + (box.lonEast - west0)
    }
    // ВАЖНО: порядок аргументов osmdroid BoundingBox — (north, east, south,
    // west); безопасная копия пересоздаётся в том же порядке (иначе box
    // снова переворачивался и zoomToBoundingBox центрировал ерунду)
    return BoundingBox(north, east, south, west)
}

/**
 * Кружок кластера (ROADMAP 1.0.0 п.7; паритет с macOS clusterView):
 * диаметр по тиру числа членов ([MapClusterer.clusterSizeDp]) + белая
 * обводка + число. Тап по кластеру — зум (без балуна).
 */
private fun makeClusterIcon(resources: Resources, count: Int): BitmapDrawable {
    val density = resources.displayMetrics.density
    val size = MapClusterer.clusterSizeDp(count) * density
    val ring = 2f * density
    val bmp = Bitmap.createBitmap(size.toInt(), size.toInt(), Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bmp)
    val r = size / 2f
    val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_MARKER_OTHER }
    canvas.drawCircle(r, r, r - ring / 2f, fill)
    val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.STROKE
        strokeWidth = ring
    }
    canvas.drawCircle(r, r, r - ring / 2f, stroke)
    val text = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textAlign = Paint.Align.CENTER
        typeface = Typeface.DEFAULT_BOLD
        textSize = size * 0.42f
    }
    val fm = text.fontMetrics
    canvas.drawText(count.toString(), r, r - (fm.descent + fm.ascent) / 2f, text)
    return BitmapDrawable(resources, bmp)
}

/**
 * Тап по кластеру: зум на ограничивающий прямоугольник членов с запасом
 * 20% (кластер умещается в одну ячейку — зум всегда осмысленный);
 * минимальный span ≈ уличный уровень. Паритет с macOS zoomToCluster.
 */
private fun zoomToCluster(mapView: MapView, members: List<MeshNode>) {
    if (members.isEmpty()) return
    var minLat = Double.MAX_VALUE
    var maxLat = -Double.MAX_VALUE
    var minLon = Double.MAX_VALUE
    var maxLon = -Double.MAX_VALUE
    members.forEach { n ->
        val lat = n.latitude ?: return@forEach
        val lon = n.longitude ?: return@forEach
        if (lat < minLat) minLat = lat
        if (lat > maxLat) maxLat = lat
        if (lon < minLon) minLon = lon
        if (lon > maxLon) maxLon = lon
    }
    if (minLat > maxLat) return
    val centerLat = (minLat + maxLat) / 2
    val centerLon = (minLon + maxLon) / 2
    val spanLat = maxOf((maxLat - minLat) * 1.2, 0.004)
    val spanLon = maxOf((maxLon - minLon) * 1.2, 0.004)
    // ВАЖНО: порядок аргументов osmdroid BoundingBox — (north, east, south,
    // west) (см. комментарий в centerOnPoint)
    val box = BoundingBox(
        centerLat + spanLat / 2, centerLon + spanLon / 2, // north, east
        centerLat - spanLat / 2, centerLon - spanLon / 2, // south, west
    )
    zoomToFitBox(mapView, safeBox(box), mode = "cluster(${members.size})")
}

/**
 * Маркер ноды (паритет с macOS MapView.annotationView): цветная точка с
 * белой обводкой и лёгкой тенью + имя ноды в капсуле под ней. Выбранная
 * (фокус) — красная и крупнее (16 против 12 dp), своя — зелёная, остальные
 * — синие. Размеры в dp × density: osmdroid рисует маркеры 1:1 в пикселях.
 * Возвращает иконку и вертикальный якорь (центр точки должен совпасть с
 * гео-позицией).
 *
 * badge — номер hop-а маршрута трассировки («1», «2», …): маленький
 * номерной кружок фиолетового цвета сверху справа точки (фича 2.4;
 * совмещён с существующим маркером ноды, паритет с macOS MapView).
 */
private fun makeNodeIcon(
    resources: Resources,
    name: String,
    color: Int,
    isSelected: Boolean,
    badge: Int? = null,
): Pair<BitmapDrawable, Float> {
    val density = resources.displayMetrics.density
    // macOS: точка 12pt (выбранная — 16pt), белая обводка 1.5/2pt
    val dotSize = (if (isSelected) 16f else 12f) * density
    val strokeW = (if (isSelected) 2f else 1.5f) * density
    // Имя: caption2 ≈ 11pt (medium; выбранная — bold); капсула: поля 5×2,
    // отступ от точки 2 (macOS VStack(spacing: 2))
    val textSize = 11f * density
    val capPadH = 5f * density
    val capPadV = 2f * density
    val gap = 2f * density
    // Запас под тень точки (macOS .shadow(radius: 1))
    val shadowPad = (3f * density).toInt()
    // Запас под номерной кружок бейджа hop-а (сверху справа точки)
    val badgeR = 7f * density
    val badgePad = if (badge != null) (badgeR + 1f * density).toInt() else 0

    val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = if (isSelected) Typeface.DEFAULT_BOLD
        else Typeface.create("sans-serif-medium", Typeface.NORMAL)
        this.textSize = textSize
    }
    val fm = textPaint.fontMetrics
    val textWidth = textPaint.measureText(name)
    val textHeight = fm.bottom - fm.top
    val capWidth = textWidth + capPadH * 2
    val capHeight = textHeight + capPadV * 2

    val bmpWidth = maxOf(dotSize, capWidth).toInt() + shadowPad * 2 + badgePad * 2
    val bmpHeight = (dotSize + gap + capHeight).toInt() + shadowPad * 2 + badgePad
    val bmp = Bitmap.createBitmap(bmpWidth, bmpHeight, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bmp)
    val cx = bmpWidth / 2f
    val dotTop = (shadowPad + badgePad).toFloat()
    val r = dotSize / 2f
    // Точка: закрашенный круг с тенью + белая обводка
    // (macOS overlay Circle().strokeBorder(.white))
    val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.color = color
        setShadowLayer(2f * density, 0f, 1f * density, 0x55000000)
    }
    canvas.drawCircle(cx, dotTop + r, r - strokeW, dotPaint)
    dotPaint.setShadowLayer(0f, 0f, 0f, 0)
    dotPaint.style = Paint.Style.STROKE
    dotPaint.strokeWidth = strokeW
    dotPaint.color = Color.WHITE
    canvas.drawCircle(cx, dotTop + r, r - strokeW / 2f, dotPaint)
    // Капсула с именем (macOS: имя в capsule под точкой)
    val capLeft = cx - capWidth / 2f
    val capTop = dotTop + dotSize + gap
    // this.color — свойство Paint (параметр функции `color` его затеняет)
    val capPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = 0xCC263238.toInt() }
    canvas.drawRoundRect(
        capLeft, capTop, capLeft + capWidth, capTop + capHeight,
        capHeight / 2f, capHeight / 2f, capPaint,
    )
    textPaint.color = Color.WHITE
    val baseline = capTop + capHeight / 2f - (fm.descent + fm.ascent) / 2f
    canvas.drawText(name, cx - textWidth / 2f, baseline, textPaint)
    // Бейдж hop-а маршрута трассировки: номерной кружок (цвет линии
    // маршрута) сверху справа точки; тап по маркеру не ломается — бейдж
    // нарисован внутри той же иконки
    if (badge != null) {
        val bcx = cx + r * 0.75f
        val bcy = dotTop + r * 0.35f
        // this.color — свойство Paint (параметр функции `color` его затеняет,
        // как в capPaint выше)
        val badgePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = COLOR_TRACE_ROUTE }
        canvas.drawCircle(bcx, bcy, badgeR, badgePaint)
        badgePaint.color = Color.WHITE
        badgePaint.style = Paint.Style.STROKE
        badgePaint.strokeWidth = 1f * density
        canvas.drawCircle(bcx, bcy, badgeR, badgePaint)
        badgePaint.style = Paint.Style.FILL
        badgePaint.typeface = Typeface.DEFAULT_BOLD
        badgePaint.textSize = 10f * density
        badgePaint.textAlign = Paint.Align.CENTER
        val bfm = badgePaint.fontMetrics
        canvas.drawText(badge.toString(), bcx,
                        bcy - (bfm.descent + bfm.ascent) / 2f, badgePaint)
    }
    // Якорь: центр точки на гео-позиции
    val anchorV = (dotTop + r) / bmpHeight
    return BitmapDrawable(resources, bmp) to anchorV
}

// ---- Балун с информацией о ноде (клик по маркеру карты) ----

/** Маркер с номером ноды — [NodeBalloonInfoWindow] достаёт ноду по нему. */
private class NodeMarker(mapView: MapView, val nodeNum: UInt) : Marker(mapView)

/**
 * Кастомное info-window osmdroid: балун с информацией о ноде (имя, ID,
 * расстояние/пеленг, хопы, позиция) + кнопка «Открыть чат» и крестик закрытия.
 * Один экземпляр на все маркеры: [Marker.showInfoWindow] передаёт маркер в
 * [onOpen], из [NodeMarker] берём nodeNum и заполняем балун под кликнутую
 * ноду; osmdroid позиционирует балун над маркером и закрывает по тапу по
 * карте. Порт балуна macOS MapView.balloonCard (крестик — паритет с
 * xmark.circle.fill macOS).
 */
private class NodeBalloonInfoWindow(
    private val session: MeshSession,
    private val onOpenChat: (UInt) -> Unit,
    mapView: MapView,
) : MarkerInfoWindow(R.layout.map_node_balloon, mapView) {
    override fun onOpen(relatedObject: Any) {
        val marker = relatedObject as? Marker ?: return
        val nodeNum = (marker as? NodeMarker)?.nodeNum ?: return
        val node = session.node(nodeNum) ?: return
        val view = getView() ?: return
        view.findViewById<TextView>(R.id.balloonName).text = node.displayName
        view.findViewById<TextView>(R.id.balloonId).text =
            "!%08x".format(nodeNum.toLong())
        val distView = view.findViewById<TextView>(R.id.balloonDistance)
        val dist = session.distanceText(nodeNum)
        distView.text = dist ?: ""
        distView.visibility = if (dist != null) View.VISIBLE else View.GONE
        // Хопы до ноды (NodeInfo.hops_away; 0 — слышим напрямую; паритет
        // с macOS MapView.balloonCard и с хоп-подписью в чате)
        val hopsView = view.findViewById<TextView>(R.id.balloonHops)
        val hops = node.hopsAway
        hopsView.text = hops?.let {
            mapView.context.resources.getQuantityString(
                R.plurals.common_hops, it.toInt(), it.toInt(),
            )
        } ?: ""
        hopsView.visibility = if (hops != null) View.VISIBLE else View.GONE
        val posView = view.findViewById<TextView>(R.id.balloonPosition)
        val lat = node.latitude
        val lon = node.longitude
        if (node.hasValidPosition && lat != null && lon != null) {
            posView.text = String.format(Locale.US, "%.5f, %.5f", lat, lon)
            posView.visibility = View.VISIBLE
        } else {
            posView.visibility = View.GONE
        }
        view.findViewById<View>(R.id.balloonOpenChat).setOnClickListener {
            onOpenChat(nodeNum)
            close()
        }
        // Крестик в шапке балуна — закрыть балун (паритет macOS: кнопка
        // xmark.circle.fill «Закрыть»; фокус ноды остаётся, как на macOS)
        view.findViewById<View>(R.id.balloonClose).setOnClickListener {
            close()
        }
    }

    override fun onClose() {}
}
