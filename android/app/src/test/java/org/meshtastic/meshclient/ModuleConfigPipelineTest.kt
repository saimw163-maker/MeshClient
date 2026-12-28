package org.meshtastic.meshclient

import org.meshtastic.meshc.MeshCBridge
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * Тесты конвейера «Редактирование ModuleConfig» (план 0.10.0, п. 2.1):
 * реальные байты протокола → JNI (host dylib) → C-кодек MeshC → JSON →
 * MeshEventParser → MeshSession. Стиль — SessionPipelineTest.
 *
 * Покрытие: get-запросы модулей и position (golden AdminMessage-байты),
 * ответы get_module_config_response / get_config_response → кэши сессии,
 * установка полных секций (copy-modify-send) → golden-байты set_module_config
 * / set_config, ACK/NAK по request_id, очистка pending при обрыве,
 * PositionConfig из config-дампа, незнакомая секция модуля.
 */
class ModuleConfigPipelineTest {

    private lateinit var sent: MutableList<ByteArray>
    private lateinit var session: MeshSession

    /** Ручной планировщик (зеркало SessionPipelineTest.ManualScheduler):
        таймауты set-операций фаерятся явно из теста (watermark mark +
        fireNewerThan — не задевая задачи, запланированные setup'ом) */
    private val sched = ManualScheduler()
    private class ManualScheduler : DelayScheduler {
        private class Task(val index: Int, val block: () -> Unit) { var cancelled = false }
        private val pending = mutableListOf<Task>()
        private var nextIndex = 0
        /** Водяной знак запланированных задач */
        fun mark(): Int = nextIndex
        override fun schedule(delayMs: Long, block: () -> Unit): () -> Unit {
            val t = Task(nextIndex++, block)
            pending.add(t)
            return { t.cancelled = true; pending.remove(t) }
        }
        /** Фаерит незаcancelled-задачи, запланированные не раньше watermark */
        fun fireNewerThan(markIndex: Int) {
            val toRun = pending.filter { !it.cancelled && it.index >= markIndex }.toList()
            pending.removeAll(toRun)
            toRun.forEach { it.block() }
        }
    }

    @Before
    fun setUp() {
        // dylib должен быть собран gradle-задачей; если пути нет — пропускаем
        val libPath = System.getProperty("meshc.jni.lib")
        Assume.assumeTrue(
            "JNI-библиотека не найдена (meshc.jni.lib)",
            libPath != null && File(libPath).exists(),
        )
        Class.forName("org.meshtastic.meshc.MeshCBridge")

        sent = mutableListOf()
        session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
        )
    }

    // ---- Запросы get: golden-байты AdminMessage ----

    @Test
    fun testGetModuleConfigRequestsViaJni() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        // TELEMETRY: AdminMessage{get_module_config_request = 7: 5} = [0x38, 0x05]
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        var pkt = decodeSentPacket()
        assertEquals(6u, pkt.portnum) // ADMIN_APP
        assertTrue(pkt.isAdminResponse)
        assertArrayEquals("get telemetry: AdminMessage{7: 5}",
            byteArrayOf(0x38, 0x05), pkt.payload)
        assertTrue("get telemetry: pending + busy", session.moduleConfigBusy)
        // Ответ снимает pending (иначе следующий get заблокирован busy-гардом)
        session.handleFromRadioBytes(moduleConfigResponsePacket(6, telemetrySection(3600u, 7200u), 1u))
        assertFalse(session.moduleConfigBusy)

        // NEIGHBORINFO: тип 9
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.NEIGHBOR_INFO)
        pkt = decodeSentPacket()
        assertArrayEquals("get neighbor_info: AdminMessage{7: 9}",
            byteArrayOf(0x38, 0x09), pkt.payload)
        session.handleFromRadioBytes(moduleConfigResponsePacket(10, neighborInfoSection(true, 14400u), 2u))

        // STOREFORWARD: тип 3
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.STORE_FORWARD)
        pkt = decodeSentPacket()
        assertArrayEquals("get store_forward: AdminMessage{7: 3}",
            byteArrayOf(0x38, 0x03), pkt.payload)
        session.handleFromRadioBytes(moduleConfigResponsePacket(4, storeForwardSection(true, 250u), 3u))

        // EXTNOTIF: тип 2
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.EXTERNAL_NOTIFICATION)
        pkt = decodeSentPacket()
        assertArrayEquals("get extnotif: AdminMessage{7: 2}",
            byteArrayOf(0x38, 0x02), pkt.payload)
        session.handleFromRadioBytes(moduleConfigResponsePacket(3, extNotifSection(true, 500u), 4u))

        // POSITION: AdminMessage{get_config_request = 5: POSITION_CONFIG = 1}
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.POSITION)
        pkt = decodeSentPacket()
        assertArrayEquals("get position: AdminMessage{5: 1}",
            byteArrayOf(0x28, 0x01), pkt.payload)
        session.handleFromRadioBytes(positionConfigResponsePacket(7200u, false, 5u))
    }

    // ---- Ответы get_module_config_response → кэши сессии ----

    @Test
    fun testModuleConfigResponsesUpdateState() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Телеметрия: device=3600, env=7200, environment_measurement=true
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        session.handleFromRadioBytes(moduleConfigResponsePacket(6, telemetrySection(3600u, 7200u), 10u))
        val tel = session.telemetryConfig
        assertNotNull("телеметрия загружена", tel)
        assertEquals(3600u, tel!!.deviceUpdateInterval)
        assertEquals(7200u, tel.environmentUpdateInterval)
        assertTrue(tel.environmentMeasurementEnabled)
        assertFalse(tel.deviceTelemetryEnabled) // отсутствующее поле = proto3 default
        assertFalse(session.moduleConfigBusy)

        // Соседи: enabled=true, interval=14400, transmit_over_lora=true
        session.refreshModuleConfig(ModuleConfigKind.NEIGHBOR_INFO)
        session.handleFromRadioBytes(moduleConfigResponsePacket(10, neighborInfoSection(true, 14400u), 11u))
        val ni = session.neighborInfoConfig
        assertNotNull(ni)
        assertTrue(ni!!.enabled)
        assertEquals(14400u, ni.updateInterval)
        assertTrue(ni.transmitOverLora)

        // Store & Forward: enabled=true, records=250, is_server=true
        session.refreshModuleConfig(ModuleConfigKind.STORE_FORWARD)
        session.handleFromRadioBytes(moduleConfigResponsePacket(4, storeForwardSection(true, 250u), 12u))
        val sf = session.storeForwardConfig
        assertNotNull(sf)
        assertTrue(sf!!.enabled)
        assertEquals(250u, sf.records)
        assertTrue(sf.isServer)

        // Внешнее уведомление: enabled=true, output_ms=500, nag=60
        session.refreshModuleConfig(ModuleConfigKind.EXTERNAL_NOTIFICATION)
        session.handleFromRadioBytes(moduleConfigResponsePacket(3, extNotifSection(true, 500u), 13u))
        val en = session.externalNotificationConfig
        assertNotNull(en)
        assertTrue(en!!.enabled)
        assertEquals(500u, en.outputMs)
        assertEquals(60u, en.nagTimeout)

        // Незнакомая секция (mqtt) — не роняет сессию, кэши не трогаются
        val before = session.telemetryConfig
        val garbage = WireWriter().apply { u32(1, 1) }.toByteArray() // MQTTConfig{enabled}
        session.handleFromRadioBytes(moduleConfigResponsePacket(1, garbage, 14u))
        assertEquals(before, session.telemetryConfig)
    }

    // ---- Установка: golden-байты set_module_config + ACK/NAK ----

    @Test
    fun testSetModuleConfigViaJniAndAck() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Кэш телеметрии: device=3600, env=7200, environment_measurement=true
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        session.handleFromRadioBytes(moduleConfigResponsePacket(6, telemetrySection(3600u, 7200u), 20u))

        // Правка одного поля (copy-modify-send из кэша): device 3600 → 900
        sent.clear()
        session.setTelemetryConfig(
            session.telemetryConfig!!.copy(deviceUpdateInterval = 900u)
        )
        val pkt = decodeSentPacket()
        assertEquals(6u, pkt.portnum)
        // AdminMessage{set_module_config=35}: tag [0x9A,0x02] + len 0x0A +
        // ModuleConfig{telemetry=6}: [0x32,0x08] + TelemetryConfig{1: 900,
        // 2: 7200, 3: true} (env/measurement сохранены из кэша, тело 8 байт):
        // varint(900) = [0x84,0x07], varint(7200) = [0xA0,0x38]
        assertArrayEquals(
            "set telemetry: полная секция с изменённым полем",
            byteArrayOf(0x9A.toByte(), 0x02, 0x0A, 0x32, 0x08, 0x08, 0x84.toByte(),
                0x07, 0x10, 0xA0.toByte(), 0x38, 0x18, 0x01),
            pkt.payload,
        )
        assertTrue(session.moduleConfigBusy)

        // ACK по request_id (корреляция — MeshPacket.id закодированного пакета)
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertFalse(session.moduleConfigBusy)
        assertTrue("ACK-статус: ${session.statusText}",
            session.statusText.contains("сохранено"))
    }

    @Test
    fun testSetModuleConfigNak() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.refreshModuleConfig(ModuleConfigKind.NEIGHBOR_INFO)
        session.handleFromRadioBytes(moduleConfigResponsePacket(10, neighborInfoSection(true, 21600u), 21u))

        sent.clear()
        session.setNeighborInfoConfig(
            session.neighborInfoConfig!!.copy(updateInterval = 1000u)
        )
        val pkt = decodeSentPacket()
        // NeighborInfoConfig{enabled=true, update_interval=1000,
        // transmit_over_lora=true (из кэша)}: varint(1000) = [0xE8,0x07];
        // тело 7 байт → ModuleConfig{10} len 0x07 → AdminMessage{35} len 0x09
        assertArrayEquals(
            "set neighbor_info: секция",
            byteArrayOf(0x9A.toByte(), 0x02, 0x09, 0x52, 0x07, 0x08, 0x01,
                0x10, 0xE8.toByte(), 0x07, 0x18, 0x01),
            pkt.payload,
        )

        // NAK (BAD_REQUEST = 6 «канал отключён» — любой ненулевой reason)
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = 6))
        assertFalse(session.moduleConfigBusy)
        assertNotNull(session.lastError)
        assertTrue("NAK-ошибка: ${session.lastError}",
            session.lastError!!.contains("отклонила"))
    }

    // ---- Таймауты ACK set-операций (P3-хвост ревью 06) ----
    // Без таймаута busy повисал бы навсегда при потере ACK (для модулей
    // обычно спасал перезапуск рации после ACK, но при потере ACK без
    // перезапуска — нет). 10 с, симметрично таймауту get.

    @Test
    fun testModuleSetTimeoutReleasesBusy() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        session.handleFromRadioBytes(moduleConfigResponsePacket(6, telemetrySection(3600u, 7200u), 30u))

        sent.clear()
        val mark = sched.mark()
        session.setTelemetryConfig(session.telemetryConfig!!.copy(deviceUpdateInterval = 900u))
        assertTrue(session.moduleConfigBusy)

        // ACK не пришёл → таймаут снимает busy, статус — «нет подтверждения»
        sched.fireNewerThan(mark)
        assertFalse(session.moduleConfigBusy)
        assertTrue("Статус таймаута: ${session.statusText}",
            session.statusText.contains("нет подтверждения сохранения"))

        // busy снят — новый get проходит гейт (busy не завис)
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        assertEquals(1, sent.size)
    }

    @Test
    fun testModuleSetAckCancelsTimeout() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        session.handleFromRadioBytes(moduleConfigResponsePacket(6, telemetrySection(3600u, 7200u), 31u))

        sent.clear()
        val mark = sched.mark()
        session.setTelemetryConfig(session.telemetryConfig!!.copy(deviceUpdateInterval = 900u))
        val pkt = decodeSentPacket()

        // ACK по request_id — штатный статус; таймаут отменён: поздний фаер
        // (включая 3-секундный refresh после ACK) статус не перетирает
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertFalse(session.moduleConfigBusy)
        val statusAfterAck = session.statusText
        sched.fireNewerThan(mark)
        assertEquals(statusAfterAck, session.statusText)
    }

    @Test
    fun testSetStoreForwardAndExtNotifViaJni() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.refreshModuleConfig(ModuleConfigKind.STORE_FORWARD)
        session.handleFromRadioBytes(moduleConfigResponsePacket(4, storeForwardSection(true, 250u), 22u))
        sent.clear()
        session.setStoreForwardConfig(
            session.storeForwardConfig!!.copy(historyReturnMax = 50u)
        )
        val sfPkt = decodeSentPacket()
        // StoreForwardConfig{enabled=true, records=250, history_return_max=50,
        // is_server=true (из кэша)}: [0x08,0x01][0x18,0xFA,0x01][0x20,0x32]
        // [0x30,0x01] — тело 9 байт → ModuleConfig{4} len 0x09 → Admin len 0x0B
        assertArrayEquals(
            "set store_forward: секция",
            byteArrayOf(0x9A.toByte(), 0x02, 0x0B, 0x22, 0x09,
                0x08, 0x01, 0x18, 0xFA.toByte(), 0x01, 0x20, 0x32, 0x30, 0x01),
            sfPkt.payload,
        )
        session.handleFromRadioBytes(routingPacket(requestID = sfPkt.id, errorReason = null))

        session.refreshModuleConfig(ModuleConfigKind.EXTERNAL_NOTIFICATION)
        session.handleFromRadioBytes(moduleConfigResponsePacket(3, extNotifSection(true, 500u), 23u))
        sent.clear()
        session.setExternalNotificationConfig(
            session.externalNotificationConfig!!.copy(nagTimeout = 90u)
        )
        val enPkt = decodeSentPacket()
        // ExternalNotificationConfig{enabled=true, output_ms=500, nag_timeout=90}:
        // [0x08,0x01][0x10,0xF4,0x03][0x70,0x5A] — тело 7 байт →
        // ModuleConfig{3} len 0x07 → AdminMessage{35} len 0x09
        assertArrayEquals(
            "set extnotif: секция",
            byteArrayOf(0x9A.toByte(), 0x02, 0x09, 0x1A, 0x07,
                0x08, 0x01, 0x10, 0xF4.toByte(), 0x03, 0x70, 0x5A),
            enPkt.payload,
        )
        session.handleFromRadioBytes(routingPacket(requestID = enPkt.id, errorReason = null))
        assertTrue(session.statusText.contains("сохранено"))
    }

    // ---- PositionConfig: дамп, ответ get_config, установка ----

    @Test
    fun testPositionConfigFromDumpAndSet() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        // PositionConfig из config-дампа: broadcast=3600, fixed_position=true
        val pos = WireWriter().apply {
            u32(1, 3600) // position_broadcast_secs
            u32(3, 1)    // fixed_position (bool)
        }.toByteArray()
        val cfg = WireWriter().apply { bytes(2, pos) }.toByteArray() // Config{position=2}
        session.handleFromRadioBytes(WireWriter().apply { bytes(5, cfg) }.toByteArray())
        val pc = session.positionConfig
        assertNotNull("positionConfig из дампа", pc)
        assertEquals(3600u, pc!!.positionBroadcastSecs)
        assertTrue(pc.fixedPosition)
        assertEquals(true, session.positionFixed)

        // Установка: broadcast 3600 → 7200 (остальное из кэша — copy-modify-send)
        sent.clear()
        session.setPositionConfig(pc.copy(positionBroadcastSecs = 7200u))
        val pkt = decodeSentPacket()
        assertEquals(6u, pkt.portnum)
        // AdminMessage{set_config=34}: tag [0x92,0x02] + len 0x07 +
        // Config{position=2}: [0x12,0x05] + PositionConfig{1: 7200, 3: true}
        // (fixed_position сохранён из кэша): varint(7200) = [0xA0,0x38]
        assertArrayEquals(
            "set position: полная секция",
            byteArrayOf(0x92.toByte(), 0x02, 0x07, 0x12, 0x05,
                0x08, 0xA0.toByte(), 0x38, 0x18, 0x01),
            pkt.payload,
        )
        // ACK → статус «сохранено» (рация перезагрузится)
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertTrue(session.statusText.contains("сохранено"))
        assertFalse(session.moduleConfigBusy)
    }

    @Test
    fun testPositionConfigAdminResponse() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Точечный перезапрос позиции: get → ответ AdminMessage{6: Config{position}}
        session.refreshModuleConfig(ModuleConfigKind.POSITION)
        assertTrue(session.moduleConfigBusy)
        val pos = WireWriter().apply {
            u32(1, 7200)
            u32(2, 1) // position_broadcast_smart_enabled
        }.toByteArray()
        val cfg = WireWriter().apply { bytes(2, pos) }.toByteArray()
        val admin = WireWriter().apply { bytes(6, cfg) }.toByteArray() // AdminMessage{6}
        val data = WireWriter().apply {
            u32(1, 6)
            bytes(2, admin)
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, 7u)
        pkt.fixed32Field(6, 30u)
        pkt.bytes(4, data)
        session.handleFromRadioBytes(WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray())
        val pc = session.positionConfig
        assertNotNull(pc)
        assertEquals(7200u, pc!!.positionBroadcastSecs)
        assertTrue(pc.positionBroadcastSmartEnabled)
        assertFalse("ответ снимает pending get", session.moduleConfigBusy)
    }

    // ---- Очистка pending при обрыве ----

    @Test
    fun testModuleConfigDisconnectCleanup() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        assertTrue(session.moduleConfigBusy)
        session.handleConnectionChanged(false)
        assertFalse("обрыв снимает busy", session.moduleConfigBusy)
        // Кэши сбрасывает следующее подключение; после обрыва новый get
        // невозможен (нет подключения) — сессия не висит в pending
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.refreshModuleConfig(ModuleConfigKind.TELEMETRY)
        assertEquals("повторный get после реконнекта проходит", 1, sent.size)
    }

    @Test
    fun testSetWithoutLoadedCacheRejected() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear() // want_config_id от подключения — не «установка конфига»
        // Кэш не загружен — установка отклоняется (частичный set запрещён:
        // прошивка заменяет секцию целиком)
        session.setTelemetryConfig(ModuleTelemetryConfig())
        assertEquals(0, sent.size)
        assertNotNull(session.lastError)
        assertTrue(session.lastError!!.contains("не загружена"))
        assertNull(session.telemetryConfig)
    }

    // ---- Хелперы секций (синтетические wire-байты) ----

    /** TelemetryConfig{device_update_interval, environment_update_interval,
        environment_measurement_enabled=true} */
    private fun telemetrySection(deviceInterval: UInt, envInterval: UInt): ByteArray {
        val w = WireWriter()
        if (deviceInterval > 0u) w.u32(1, deviceInterval.toLong())
        if (envInterval > 0u) w.u32(2, envInterval.toLong())
        w.u32(3, 1) // environment_measurement_enabled
        return w.toByteArray()
    }

    /** NeighborInfoConfig{enabled=true, update_interval} */
    private fun neighborInfoSection(enabled: Boolean, interval: UInt): ByteArray {
        val w = WireWriter()
        if (enabled) w.u32(1, 1)
        if (interval > 0u) w.u32(2, interval.toLong())
        w.u32(3, 1) // transmit_over_lora
        return w.toByteArray()
    }

    /** StoreForwardConfig{enabled=true, records, is_server=true} */
    private fun storeForwardSection(enabled: Boolean, records: UInt): ByteArray {
        val w = WireWriter()
        if (enabled) w.u32(1, 1)
        if (records > 0u) w.u32(3, records.toLong())
        w.u32(6, 1) // is_server
        return w.toByteArray()
    }

    /** ExternalNotificationConfig{enabled=true, output_ms, nag_timeout=60} */
    private fun extNotifSection(enabled: Boolean, outputMs: UInt): ByteArray {
        val w = WireWriter()
        if (enabled) w.u32(1, 1)
        if (outputMs > 0u) w.u32(2, outputMs.toLong())
        w.u32(14, 60) // nag_timeout
        return w.toByteArray()
    }

    /** FromRadio{packet{decoded{ADMIN_APP, AdminMessage{8: ModuleConfig{tag: section}}}}} */
    private fun moduleConfigResponsePacket(sectionTag: Int, section: ByteArray, id: UInt): ByteArray {
        val mc = WireWriter().apply { bytes(sectionTag, section) }.toByteArray()
        val admin = WireWriter().apply { bytes(8, mc) }.toByteArray()
        val data = WireWriter().apply {
            u32(1, 6) // Data.portnum = ADMIN_APP
            bytes(2, admin)
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, 7u) // from (наша нода)
        pkt.fixed32Field(6, id)
        pkt.bytes(4, data)
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** FromRadio{packet{decoded{ADMIN_APP, AdminMessage{6: Config{2: PositionConfig{1: secs}}}}}} */
    private fun positionConfigResponsePacket(secs: UInt, smart: Boolean, id: UInt): ByteArray {
        val pos = WireWriter().apply {
            if (secs > 0u) u32(1, secs.toLong())
            if (smart) u32(2, 1)
        }.toByteArray()
        val cfg = WireWriter().apply { bytes(2, pos) }.toByteArray()
        val admin = WireWriter().apply { bytes(6, cfg) }.toByteArray()
        val data = WireWriter().apply {
            u32(1, 6)
            bytes(2, admin)
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, 7u)
        pkt.fixed32Field(6, id)
        pkt.bytes(4, data)
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    // ---- Хелперы конвейера (стиль SessionPipelineTest) ----

    private fun decodeSentPacket(): MeshEvent.MeshPacketEvent {
        assertEquals("ожидался один отправленный пакет", 1, sent.size)
        val fromRadio = wrapToRadioAsFromRadio(sent[0])
        val json = MeshCBridge.nativeDecodeFromRadio(fromRadio)
        assertNotNull("закодированный пакет должен декодироваться", json)
        val event = MeshEventParser.parse(json!!)
        assertTrue(event is MeshEvent.MeshPacketEvent)
        return event as MeshEvent.MeshPacketEvent
    }

    private fun myInfoPacket(myNodeNum: UInt): ByteArray {
        val myInfo = WireWriter().apply { u32(1, myNodeNum.toLong()) }.toByteArray()
        return WireWriter().apply { bytes(3, myInfo) }.toByteArray() // FromRadio.my_info = 3
    }

    private fun routingPacket(requestID: UInt, errorReason: Int?, from: UInt = 0u): ByteArray {
        val routing = WireWriter()
        errorReason?.let { routing.u32(3, it.toLong()) } // Routing.error_reason
        val data = WireWriter().apply {
            u32(1, 5) // portnum ROUTING
            bytes(2, routing.toByteArray())
            fixed32Field(6, requestID) // Data.request_id
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from)
        pkt.fixed32Field(6, 999u) // id routing-пакета (не requestID!)
        pkt.bytes(4, data)
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** ToRadio{packet: MeshPacket} → FromRadio{packet: MeshPacket} */
    private fun wrapToRadioAsFromRadio(toRadio: ByteArray): ByteArray {
        assertEquals(0x0A.toByte(), toRadio[0])
        val (length, offset) = readVarInt(toRadio, 1)
        val pkt = toRadio.copyOfRange(offset, offset + length)
        return WireWriter().apply { bytes(2, pkt) }.toByteArray() // FromRadio.packet = 2
    }

    private fun readVarInt(data: ByteArray, start: Int): Pair<Int, Int> {
        var result = 0L
        var shift = 0
        var i = start
        while (i < data.size) {
            val b = data[i].toInt() and 0xFF
            result = result or ((b and 0x7F).toLong() shl shift)
            i++
            if (b and 0x80 == 0) break
            shift += 7
        }
        return result.toInt() to i
    }

    // ---- Минимальный wire-писатель (protobuf, стиль SessionPipelineTest) ----

    private class WireWriter {
        private val out = ByteArrayOutputStream()

        fun u32(field: Int, value: Long) {
            writeVarInt(((field shl 3) or 0).toLong())
            writeVarInt(value)
        }

        fun u32(field: Int, value: Int) = u32(field, value.toLong())

        fun fixed32Field(field: Int, value: UInt) {
            writeVarInt(((field shl 3) or 5).toLong())
            val v = value
            out.write((v and 0xFFu).toByte().toInt())
            out.write(((v shr 8) and 0xFFu).toByte().toInt())
            out.write(((v shr 16) and 0xFFu).toByte().toInt())
            out.write(((v shr 24) and 0xFFu).toByte().toInt())
        }

        fun bytes(field: Int, data: ByteArray) {
            writeVarInt(((field shl 3) or 2).toLong())
            writeVarInt(data.size.toLong())
            out.write(data)
        }

        private fun writeVarInt(variant: Long) {
            var v = variant
            while (v and 0x7FL.inv() != 0L) {
                out.write(((v and 0x7F) or 0x80).toInt())
                v = v shr 7
            }
            out.write(v.toInt())
        }

        fun toByteArray(): ByteArray = out.toByteArray()
    }
}
