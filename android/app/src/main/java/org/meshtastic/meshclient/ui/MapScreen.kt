package org.meshtastic.meshclient.ui

import android.content.Context
import android.content.res.Resources
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.drawable.BitmapDrawable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import org.meshtastic.meshclient.MeshNode
import org.meshtastic.meshclient.MeshtasticService
import org.osmdroid.config.Configuration
import org.osmdroid.tileprovider.tilesource.TileSourceFactory
import org.osmdroid.util.BoundingBox
import org.osmdroid.util.GeoPoint
import org.osmdroid.views.MapView
import org.osmdroid.views.overlay.Marker

/**
 * Карта узлов (osmdroid, OSM-тайлы — без API-ключа).
 * Маркеры — ноды с известной позицией; своя нода — зелёная точка;
 * тап по маркеру открывает личный чат ноды; «Показать все» вписывает
 * все позиции в вид (порт MapView.swift: центр на свою ноду один раз,
 * фокус-нода из панели информации, цвет своего маркера).
 */
@Composable
fun MapScreen(version: Int, focusNodeNum: UInt?, onOpenChat: (UInt) -> Unit) {
    MeshtasticService.uiTick.value // подписка на тик в своём scope (см. NodesScreen)
    val service = MeshtasticService.instance ?: run {
        NotReadyPlaceholder()
        return
    }
    val session = service.session
    val context = LocalContext.current
    val ownNode = session.node(session.myNodeNum)
    // Своя нода тоже на карте (зелёный маркер — порт macOS); nodesSnapshot
    // её исключает, поэтому добавляем явно
    val nodesWithGeo = (session.nodesSnapshot() + listOfNotNull(ownNode))
        .filter { it.latitude != null && it.longitude != null }
        .distinctBy { it.num }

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
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            mapView.onPause()
        }
    }

    // Флаг «центрили один раз» (ручной пан/зум не сбрасываем)
    var hasCentered by remember { mutableStateOf(false) }

    // Маркеры + однократное центрирование: обновления данных только
    // обновляют маркеры, ручной пан/зум пользователя не сбрасывается
    // focusNodeNum в ключе: смена фокуса перекрашивает маркер (красный + имя)
    LaunchedEffect(nodesWithGeo, session.myNodeNum, focusNodeNum) {
        mapView.overlays.clear()
        nodesWithGeo.forEach { node ->
            val isOwn = session.myNodeNum != 0u && node.num == session.myNodeNum
            val isFocus = focusNodeNum != null && node.num == focusNodeNum
            val marker = Marker(mapView)
            when {
                // фокусная нода (вышли через «На карте») — красная и крупнее,
                // с именем в капсуле (порт аннотации macOS: selected — red)
                isFocus -> {
                    val (icon, anchorV) = makeFocusIcon(context, node.displayName)
                    marker.setIcon(icon)
                    marker.setAnchor(0.5f, anchorV)
                }
                isOwn -> {
                    // своя нода — зелёная точка (порт цвета аннотации macOS)
                    marker.setIcon(makeDotIcon(context.resources, 0xFF4CAF50.toInt()))
                    marker.setAnchor(0.5f, 0.5f)
                }
            }
            marker.position = GeoPoint(node.latitude!!, node.longitude!!)
            marker.title = node.displayName
            marker.snippet = buildString {
                node.hopsAway?.let { append("$it хоп.") }
                node.altitude?.let {
                    if (isNotEmpty()) append(", ")
                    append("$it м")
                }
            }
            // Тап по маркеру → открыть личный чат ноды (порт macOS MapView)
            marker.setOnMarkerClickListener { _, _ ->
                onOpenChat(node.num)
                true
            }
            mapView.overlays.add(marker)
        }
        if (!hasCentered) {
            val center = if (ownNode?.latitude != null && ownNode.longitude != null) {
                GeoPoint(ownNode.latitude!!, ownNode.longitude!!)
            } else {
                nodesWithGeo.firstOrNull()?.let { GeoPoint(it.latitude!!, it.longitude!!) }
            }
            center?.let {
                mapView.controller.setCenter(it)
                hasCentered = true
            }
        }
        mapView.invalidate()
    }

    // «На карте» из панели информации о ноде: центрирование на фокус-ноде
    LaunchedEffect(focusNodeNum) {
        val num = focusNodeNum ?: return@LaunchedEffect
        val node = session.node(num)
        if (node?.latitude != null && node.longitude != null) {
            mapView.controller.setCenter(GeoPoint(node.latitude!!, node.longitude!!))
            if (mapView.zoomLevel < 12f) mapView.controller.setZoom(14.0)
            mapView.invalidate()
        }
    }

    Column(Modifier.fillMaxSize()) {
        // Сводка своей ноды + «Показать все»
        Surface(color = MaterialTheme.colorScheme.surfaceVariant) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text(
                        "Моя нода: ${ownNode?.displayName ?: "—"}",
                        fontSize = 13.sp,
                    )
                    if (ownNode?.latitude != null && ownNode.longitude != null) {
                        Text(
                            String.format(
                                java.util.Locale.US,
                                "%.5f, %.5f",
                                ownNode.latitude!!,
                                ownNode.longitude!!,
                            ),
                            fontSize = 12.sp,
                            color = MaterialTheme.colorScheme.secondary,
                        )
                    }
                    Text(
                        "Нод с позицией: ${nodesWithGeo.size}",
                        fontSize = 12.sp,
                        color = MaterialTheme.colorScheme.outline,
                    )
                }
                Button(
                    onClick = { fitAllNodes(mapView, nodesWithGeo) },
                    enabled = nodesWithGeo.isNotEmpty(),
                ) {
                    Text("Показать все", fontSize = 13.sp)
                }
            }
        }
        Spacer(Modifier.height(4.dp))
        AndroidView(
            factory = { mapView },
            modifier = Modifier.weight(1f).fillMaxWidth(),
        )
    }
}

/** «Показать все» — вписать все ноды с позициями в вид
    (порт macOS MapView.centerOnAll: bounding box с запасом) */
private fun fitAllNodes(mapView: MapView, nodes: List<MeshNode>) {
    if (nodes.isEmpty()) return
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
    // запас ~15%, минимум 0.01° (одиночная нода не «прилипает» к краю)
    val padLat = maxOf((maxLat - minLat) * 0.15, 0.01)
    val padLon = maxOf((maxLon - minLon) * 0.15, 0.01)
    mapView.zoomToBoundingBox(
        BoundingBox(
            minLat - padLat, minLon - padLon, // south, west
            maxLat + padLat, maxLon + padLon, // north, east
        ),
        true,
    )
}

/** Цветная точка для маркера своей ноды (macOS: своя нода — зелёная) */
private fun makeDotIcon(resources: Resources, color: Int): BitmapDrawable {
    val size = 34
    val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bmp)
    val r = size / 2f
    val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }
    canvas.drawCircle(r, r, r - 2f, paint)
    paint.style = Paint.Style.STROKE
    paint.strokeWidth = 3f
    paint.color = Color.WHITE
    canvas.drawCircle(r, r, r - 3.5f, paint)
    return BitmapDrawable(resources, bmp)
}

/**
 * Маркер фокусной ноды: красная точка крупнее обычных + имя ноды в тёмной
 * капсуле под ней (порт macOS MapView: выбранная аннотация — красная,
 * крупнее 16px, подпись имени bold в capsule). Возвращает иконку и
 * вертикальный якорь (центр точки должен совпасть с гео-позицией).
 */
private fun makeFocusIcon(context: Context, name: String): Pair<BitmapDrawable, Float> {
    val dotSize = 44f            // крупнее обычной точки (34px)
    val gap = 6f
    val textSizePx = 30f
    val textPadH = 14f
    val textPadV = 8f
    val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = Typeface.DEFAULT_BOLD
        textSize = textSizePx
    }
    val textWidth = textPaint.measureText(name)
    val textHeight = textSizePx * 1.3f
    val bmpWidth = maxOf(dotSize, textWidth + textPadH * 2).toInt()
    val bmpHeight = (dotSize + gap + textHeight + textPadV * 2).toInt()
    val bmp = Bitmap.createBitmap(bmpWidth, bmpHeight, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bmp)
    val cx = bmpWidth / 2f
    // Красная точка с белой обводкой
    val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFFE53935.toInt() }
    canvas.drawCircle(cx, dotSize / 2f, dotSize / 2f - 2f, dotPaint)
    dotPaint.style = Paint.Style.STROKE
    dotPaint.strokeWidth = 3f
    dotPaint.color = Color.WHITE
    canvas.drawCircle(cx, dotSize / 2f, dotSize / 2f - 3.5f, dotPaint)
    // Капсула с именем (macOS: capsule, bold)
    val capWidth = textWidth + textPadH * 2
    val capHeight = textHeight + textPadV * 2
    val capLeft = cx - capWidth / 2f
    val capTop = dotSize + gap
    val capPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xCC263238.toInt() }
    canvas.drawRoundRect(
        capLeft, capTop, capLeft + capWidth, capTop + capHeight,
        capHeight / 2f, capHeight / 2f, capPaint,
    )
    textPaint.color = Color.WHITE
    val baseline = capTop + capHeight / 2f - (textPaint.descent() + textPaint.ascent()) / 2f
    canvas.drawText(name, cx - textWidth / 2f, baseline, textPaint)
    // Якорь: центр точки (dotSize/2) на гео-позиции
    val anchorV = (dotSize / 2f) / bmpHeight
    return BitmapDrawable(context.resources, bmp) to anchorV
}
