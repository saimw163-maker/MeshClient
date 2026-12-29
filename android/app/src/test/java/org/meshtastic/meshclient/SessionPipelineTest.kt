package org.meshtastic.meshclient

import org.meshtastic.meshc.MeshCBridge
import org.junit.Assert.assertEquals
import org.junit.Assert.assertArrayEquals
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
 * Тесты конвейера этапа 4: реальные байты протокола → JNI (host dylib) →
 * C-декодер MeshC → JSON → MeshEventParser → MeshSession.
 *
 * Host-JNI dylib собирается gradle-задачей buildHostJniLib (тот же путь,
 * что и в Scripts/run_ctests.sh); путь передаётся -Dmeshc.jni.lib.
 * Пакеты: перехваченные с живого дампа firmware 2.7.19 + синтезированные.
 */
class SessionPipelineTest {

    private lateinit var sent: MutableList<ByteArray>
    private lateinit var session: MeshSession
    private val noOpScheduler = DelayScheduler { _, _ -> {} }

    /** Часы rate-limitera (S9) для класс-сессии: фиксированы по умолчанию;
        тесты с несколькими отправками одного portnum продвигают их вручную
        (окно прошивки: TEXT 2 с / POSITION 10 с / TRACEROUTE 30 с) */
    private var rateClockMs = 0L

    @Before
    fun setUp() {
        // dylib должен быть собран gradle-задачей; если пути нет — пропускаем
        val libPath = System.getProperty("meshc.jni.lib")
        Assume.assumeTrue(
            "JNI-библиотека не найдена (meshc.jni.lib)",
            libPath != null && File(libPath).exists(),
        )
        // Инициализация MeshCBridge (загрузка dylib)
        Class.forName("org.meshtastic.meshc.MeshCBridge")

        sent = mutableListOf()
        session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = noOpScheduler,
            rateClock = { rateClockMs },
        )
    }

    // ---- Перехваченные пакеты (живой дамп firmware 2.7.19) ----

    @Test
    fun testMyInfoCapturedPacket() {
        // my_info с pio_env "tbeamxn" — 23-байтный пакет, ранее ломавший MeshC
        val myInfo = byteArrayOf(
            0x1a, 0x15, 0x08, 0x84.toByte(), 0xbf.toByte(), 0xa5.toByte(), 0xdd.toByte(), 0x0b,
            0x40, 0x0c, 0x58, 0xf8.toByte(), 0xeb.toByte(), 0x01, 0x6a, 0x05,
            't'.code.toByte(), 'b'.code.toByte(), 'e'.code.toByte(), 'a'.code.toByte(),
            'm'.code.toByte(), 'x'.code.toByte(), 'n'.code.toByte(),
        )
        session.handleFromRadioBytes(myInfo)
        assertEquals(3148439428u, session.myNodeNum)
        assertEquals(12u, session.deviceInfo.rebootCount)
    }

    @Test
    fun testModuleConfigIgnored() {
        // moduleConfig (field 9) → type NONE — не роняет сессию, состояние не меняется
        val modCfg = byteArrayOf(0x4a, 0x02, 0x42, 0x00)
        session.handleFromRadioBytes(modCfg)
        assertEquals(0u, session.myNodeNum)
        assertTrue(session.nodesSnapshot().isEmpty())
    }

    // ---- Синтезированные события (полный конвейер через JNI) ----

    @Test
    fun testNodeInfoWithPositionAndMetrics() {
        feedNodeInfo(num = 999u, latI = 532443100, lonI = 501858300, alt = 150,
            hopsAway = 2, battery = 87u, hwModel = 1, role = 2, longName = "test-node")

        val node = session.node(999u)
        assertNotNull(node)
        assertEquals("test-node", node!!.longName)
        assertEquals(53.24431, node.latitude!!, 1e-9)
        assertEquals(50.18583, node.longitude!!, 1e-9)
        assertEquals(150, node.altitude)
        assertEquals(2u, node.hopsAway)
        assertEquals(87u, node.batteryLevel)
        assertEquals("Router", node.roleText)
        assertTrue(node.isRecentlyHeard())
    }

    @Test
    fun testTelemetryDeviceAndEnvironment() {
        // TELEMETRY_APP DeviceMetrics: battery=87, voltage≈4.05, uptime=9370
        val devMetrics = WireWriter().apply {
            u32(1, 87)                                   // battery_level
            fixed32Field(2, 4.05f.toRawBits().toUInt())  // voltage
            fixed32Field(3, 0.123f.toRawBits().toUInt()) // channel_utilization
            fixed32Field(4, 0.032f.toRawBits().toUInt()) // air_util_tx
            u32(5, 9370)                                 // uptime_seconds
        }.toByteArray()
        val telDevice = WireWriter().apply { bytes(2, devMetrics) }.toByteArray()
        session.handleFromRadioBytes(telemetryPacket(from = 999u, telemetry = telDevice))

        val node = session.node(999u)
        assertNotNull(node)
        assertEquals(87u, node!!.batteryLevel)
        assertEquals(9370u, node.uptimeSeconds)
        assertEquals(4.05f, node.voltage!!, 1e-4f)
        assertNotNull(node.telemetry)

        // EnvironmentMetrics: temperature=21.5, humidity=48.25, iaq=75
        val envMetrics = WireWriter().apply {
            fixed32Field(1, 21.5f.toRawBits().toUInt())
            fixed32Field(2, 48.25f.toRawBits().toUInt())
            u32(7, 75)
        }.toByteArray()
        val telEnv = WireWriter().apply { bytes(3, envMetrics) }.toByteArray()
        val beforeEnv = session.node(999u)
        session.handleFromRadioBytes(telemetryPacket(from = 999u, telemetry = telEnv))
        val afterEnv = session.node(999u)
        // Экземпляр ноды ЗАМЕНЯЕТСЯ (копия), а не мутируется на месте:
        // Compose strong skipping перерисовывает открытую карточку ноды
        // только при изменении параметра-экземпляра ( регрессия: телеметрия
        // не появлялась в открытой карточке при in-place мутации)
        assertTrue(beforeEnv !== afterEnv)

        val tel = session.node(999u)!!.telemetry
        assertNotNull(tel)
        assertEquals(21.5f, tel!!.temperature!!, 1e-3f)
        assertEquals(48.25f, tel.humidity!!, 1e-3f)
        assertEquals(75u, tel.iaq)
        // Метрики устройства сохраняются после env-пакета
        assertEquals(87u, session.node(999u)!!.batteryLevel)
    }

    @Test
    fun testRefreshNodesReRequestsConfig() {
        // Подключение + my_info + config_complete → база готова
        session.handleConnectionChanged(true)
        sent.clear()
        session.handleFromRadioBytes(myInfoPacket(42u))
        // FromRadio.config_complete_id = поле 7 (varint)
        val complete = WireWriter().apply { u32(7, 0x1234) }.toByteArray()
        session.handleFromRadioBytes(complete)
        assertFalse(session.refreshingNodes)

        // Кнопка «Обновить» → отправлен новый want_config_id (ToRadio field 3),
        // refreshingNodes=true; повторный вызов игнорируется
        sent.clear()
        session.refreshNodes()
        assertTrue(session.refreshingNodes)
        assertEquals(1, sent.size)
        assertEquals(0x18.toByte(), sent[0][0])
        session.refreshNodes()
        assertEquals(1, sent.size)

        // Второй config_complete → перезапрос завершён
        session.handleFromRadioBytes(complete)
        assertFalse(session.refreshingNodes)
    }

    @Test
    fun testTracerouteResponseStored() {
        // TRACEROUTE_APP-пакет с RouteDiscovery{route=[111,222,333]}
        val rd = WireWriter().apply {
            fixed32Field(1, 111u)
            fixed32Field(1, 222u)
            fixed32Field(1, 333u)
        }.toByteArray()
        val data = WireWriter().apply {
            u32(1, 70)     // Data.portnum = TRACEROUTE_APP
            bytes(2, rd)   // Data.payload = RouteDiscovery
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, 777u)           // from (respondent)
        pkt.fixed32Field(2, 42u)            // to (requester)
        pkt.fixed32Field(6, 31u)            // id
        pkt.bytes(4, data)                  // decoded
        session.handleFromRadioBytes(
            WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray(),
        )

        val node = session.node(777u)
        assertNotNull(node)
        // Full route: [to] + route + [from] (semantics of the meshtastic-python client)
        assertEquals(listOf(42u, 111u, 222u, 333u, 777u), node!!.tracerouteRoute)
        assertNotNull(node.tracerouteAt)
    }

    @Test
    fun testManualPositionLockIgnoresBroadcast() {
        // Моя нода + ручная позиция → broadcast-позиции игнорируются
        session.handleConnectionChanged(true) // myNodeNum ещё 0 — установим через my_info
        val myInfo = byteArrayOf(
            0x1a, 0x02, 0x08, 0x2a, // FromRadio.my_info{my_node_num=42}
        )
        session.handleFromRadioBytes(myInfo)
        assertEquals(42u, session.myNodeNum)

        // Ручная позиция (инкодируется admin-пакет; транспорт перехватывает)
        session.setFixedPosition(latitude = 55.0, longitude = 37.0, altitude = null)
        assertEquals(55.0, session.manualPosition!!.latitude, 1e-9)
        assertEquals(55.0, session.node(42u)!!.latitude!!, 1e-9) // оптимистично

        // Входящий nodeinfo с другой позицией своей ноды → игнор (manual lock)
        feedNodeInfo(num = 42u, latI = 111000000, lonI = 222000000, alt = null,
            hopsAway = null, battery = null, hwModel = null, role = null, longName = "")
        assertEquals(55.0, session.node(42u)!!.latitude!!, 1e-9)
    }

    @Test
    fun testManualPositionPersistedAndRestored() {
        // «Нет данных о спутнике», координаты заданы в настройках →
        // они переживают перезапуск приложения (персист в ChatStore) и
        // применяются к своей ноде сразу после my_info: список, карта,
        // расстояния и карточка работают без ожидания broadcast рации
        val storeFile = File.createTempFile("meshclient-manualpos-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val session1 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        session1.handleConnectionChanged(true)
        session1.handleFromRadioBytes(myInfoPacket(42u))
        session1.setFixedPosition(latitude = 55.7558, longitude = 37.6173, altitude = 200)
        assertEquals(55.7558, session1.manualPosition!!.latitude, 1e-9)
        // Дебаунс-запись (scheduleSave): flush перед «рестартом» — тест
        // читает БД синхронно (прод-путь: flush при close() сервиса)
        store.flushPending()

        // «Рестарт»: новая сессия на том же файле — позиция восстановлена
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertNotNull(session2.manualPosition)
        assertEquals(55.7558, session2.manualPosition!!.latitude, 1e-9)
        assertEquals(37.6173, session2.manualPosition!!.longitude, 1e-9)
        assertEquals(200, session2.manualPosition!!.altitude)

        // Позиция применяется к своей ноде при my_info (до nodeinfo рации)
        session2.handleFromRadioBytes(myInfoPacket(42u))
        val my = session2.node(42u)
        assertNotNull(my)
        assertEquals(55.7558, my!!.latitude!!, 1e-9)
        assertEquals(37.6173, my.longitude!!, 1e-9)
        assertEquals(200, my.altitude)
        assertTrue(my.hasValidPosition)

        // Расстояние считается от восстановленной ручной позиции
        session2.handleFromRadioBytes(nodeInfoPacket(num = 999u, latI = 557600000, lonI = 376200000))
        assertNotNull(session2.distanceKm(999u))
        assertNotNull(session2.distanceText(999u))
    }

    @Test
    fun testChannelMuteToggleAndPersistence() {
        // Mute канала: локальная настройка (у каналов нет admin-mute на
        // рации), персистится в ChatStore — переживает перезапуск
        // приложения/сервиса (порт mutedChannels macOS)
        val storeFile = File.createTempFile("meshclient-chanmute-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val session1 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        session1.handleConnectionChanged(true)
        assertFalse(session1.isChannelMuted(0))
        // Включить → выключить → снова включить (итог: канал 0 заглушён)
        session1.toggleChannelMuted(0)
        assertTrue(session1.isChannelMuted(0))
        session1.toggleChannelMuted(0)
        assertFalse(session1.isChannelMuted(0))
        session1.toggleChannelMuted(2)
        assertTrue(session1.isChannelMuted(2))
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()

        // «Рестарт»: новая сессия на том же файле — состояние из ChatStore
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertTrue(session2.isChannelMuted(2))
        assertFalse(session2.isChannelMuted(0))
        assertFalse(session2.isChannelMuted(1)) // нетронутые каналы не задеты
    }

    @Test
    fun testQuickReplySendsTextAndClearsUnread() {
        // Быстрый ответ из уведомления (сторона сессии): входящее сообщение
        // стало непрочитанным → ответ отправляется sendText, непрочитанные
        // сбрасываются markConversationRead — ровно эти два API вызывают
        // из обвязки RemoteInput (Android) / onQuickReply (macOS)
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Входящее в личный чат (разговор не открыт → непрочитанное)
        session.handleFromRadioBytes(textPacket(from = 777u, to = 7u, id = 200u, channel = 0u, text = "привет"))
        assertEquals(1, session.unreadCount("node:777"))

        // Ответ: что делает handleQuickReply (Android) / quickReply (macOS)
        sent.clear()
        session.sendText(777u, "и тебе")
        session.markConversationRead("node:777")
        assertEquals(0, session.unreadCount("node:777"))

        // Ответ ушёл на рацию и лёг в историю чата (входящее «привет» + ответ)
        val pkt = decodeSentPacket()
        assertEquals(777u, pkt.to)
        assertEquals(2, session.conversation(777u).size)
        assertEquals("и тебе", session.conversation(777u).last().text)
    }

    @Test
    fun testBatteryAlertFiresOnceAndRearms() {
        // Алерт батареи ноды: срабатывает один раз на условие, перезаряжается
        // после восстановления; спец-значения прошивки (101 = USB) игнорируются
        var alerts = 0
        session.onAlert = { _, _, _ -> alerts++ }
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.setAlertsFavoritesOnly(false) // охват: все ноды кроме своей
        fun batteryPacket(level: UInt) = telemetryPacket(
            from = 999u,
            telemetry = WireWriter().apply {
                // Telemetry.variant = DeviceMetrics; battery_level = 1
                bytes(2, WireWriter().apply { u32(1, level.toLong()) }.toByteArray())
            }.toByteArray(),
        )
        // 15% < порога 20% — алерт
        session.handleFromRadioBytes(batteryPacket(15u))
        assertEquals(1, alerts)
        // Та же низкая батарея снова — без дубля (дедупликация)
        session.handleFromRadioBytes(batteryPacket(15u))
        assertEquals(1, alerts)
        // Восстановление выше порога — перезарядка; 10% снова — новый алерт
        session.handleFromRadioBytes(batteryPacket(80u))
        session.handleFromRadioBytes(batteryPacket(10u))
        assertEquals(2, alerts)
        // Спец-значение прошивки (101 = USB) — не алерт
        session.handleFromRadioBytes(batteryPacket(101u))
        assertEquals(2, alerts)
    }

    @Test
    fun testNotHeardAlertFiresOnceAndRearms() {
        // Алерт «не слышна N часов»: нода со старым last_heard срабатывает
        // один раз, после нового пакета (свежий last_heard) — перезарядка
        var alerts = 0
        session.onAlert = { _, _, _ -> alerts++ }
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.setAlertsFavoritesOnly(false)
        // Нода, последний раз услышанная 30 ч назад (порог 24 ч)
        val oldEpoch = (System.currentTimeMillis() / 1000 - 30 * 3600).toUInt()
        session.handleFromRadioBytes(nodeInfoPacket(num = 999u, latI = 0, lonI = 0, lastHeardEpoch = oldEpoch))
        session.evaluateNodeAlerts()
        assertEquals(1, alerts)
        // Повторная оценка — без дубля (дедупликация)
        session.evaluateNodeAlerts()
        assertEquals(1, alerts)
        // Слышна снова (свежий last_heard) — перезарядка; оценка — без алерта
        session.handleFromRadioBytes(nodeInfoPacket(num = 999u, latI = 0, lonI = 0))
        session.evaluateNodeAlerts()
        assertEquals(1, alerts)
    }

    @Test
    fun testNewNodeAppearedAlertAndPersistence() {
        // Алерт «новая нода в сети»: первый NodeInfo ноды за все сессии.
        // Дамп базы при подключении молчит (шторма уведомлений нет); после
        // config_complete — уведомление с дедупликацией; knownNodes
        // персистится в ChatStore — при «рестарте» повторного уведомления нет
        val storeFile = File.createTempFile("meshclient-newnode-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        var alerts = 0
        var lastBody: String? = null
        val session1 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        session1.onAlert = { _, body, _ -> alerts++; lastBody = body }
        session1.handleConnectionChanged(true)
        session1.handleFromRadioBytes(myInfoPacket(7u))
        // Дамп базы: незнакомая нода приходит молча
        session1.handleFromRadioBytes(nodeInfoPacket(num = 999u, latI = 0, lonI = 0))
        val cfgComplete = WireWriter().apply { u32(7, 777) }.toByteArray() // FromRadio.config_complete_id
        session1.handleFromRadioBytes(cfgComplete)
        assertTrue(session1.configReady)
        assertEquals(0, alerts) // дамп — молча
        // Новая нода после загрузки базы — «появилась»
        session1.handleFromRadioBytes(nodeInfoPacket(num = 555u, latI = 0, lonI = 0))
        assertEquals(1, alerts)
        assertEquals("Новая нода в сети", lastBody)
        // Повторный nodeinfo той же ноды — без дубля
        session1.handleFromRadioBytes(nodeInfoPacket(num = 555u, latI = 0, lonI = 0))
        assertEquals(1, alerts)
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()
        // «Рестарт»: knownNodes из ChatStore — 555 уже не новая
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        var alerts2 = 0
        session2.onAlert = { _, _, _ -> alerts2++ }
        session2.handleConnectionChanged(true)
        session2.handleFromRadioBytes(myInfoPacket(7u))
        session2.handleFromRadioBytes(cfgComplete)
        // Известная из ChatStore нода после config_ready — молчит
        session2.handleFromRadioBytes(nodeInfoPacket(num = 555u, latI = 0, lonI = 0))
        assertEquals(0, alerts2)
        // Действительно новая нода — уведомление
        session2.handleFromRadioBytes(nodeInfoPacket(num = 123u, latI = 0, lonI = 0))
        assertEquals(1, alerts2)
    }

    @Test
    fun testRemoveFixedPositionClearsPersistence() {
        // Сброс координат тоже персистится: после рестарта фиксации нет
        val storeFile = File.createTempFile("meshclient-manualpos-clear-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val s1 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        s1.handleConnectionChanged(true)
        s1.handleFromRadioBytes(myInfoPacket(42u))
        s1.setFixedPosition(latitude = 55.0, longitude = 37.0, altitude = null)
        assertNotNull(s1.manualPosition)
        s1.removeFixedPosition()
        assertNull(s1.manualPosition)
        // Дебаунс-запись (scheduleSave): flush перед «рестартом» — иначе
        // тест проходил бы вакуумно (ничего не записано = «фиксации нет»)
        store.flushPending()

        val s2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertNull(s2.manualPosition)
    }

    @Test
    fun testPhoneGpsPositionPriority() {
        // GPS телефона имеет приоритет над ручной позицией и позицией рации:
        // при включённом «использовать GPS телефона» своя нода = фикс телефона
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        // Ручная позиция активна (GPS ещё выключен)
        session.setFixedPosition(latitude = 55.0, longitude = 37.0, altitude = null)
        assertEquals(55.0, session.effectivePosition()!!.first, 1e-9)
        // Включаем GPS телефона — теперь он приоритетнее
        session.setPhoneGpsEnabled(true)
        session.updatePhoneGpsFix(latitude = 56.5, longitude = 38.5, accuracy = 10f)
        val pos = session.effectivePosition()
        assertNotNull(pos)
        assertEquals(56.5, pos!!.first, 1e-9)
        assertEquals(38.5, pos.second, 1e-9)
        // Своя нода получила координаты GPS телефона (карта/список/карточка
        // читают nodes[myNodeNum])
        assertEquals(56.5, session.node(42u)!!.latitude!!, 1e-9)
        assertEquals(38.5, session.node(42u)!!.longitude!!, 1e-9)
    }

    @Test
    fun testPhoneGpsLocksRadioPosition() {
        // При включённом GPS телефона позиция своей ноды от рации не
        // перезатирается (block в applyNodeInfo/POSITION_APP)
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        session.setPhoneGpsEnabled(true)
        session.updatePhoneGpsFix(latitude = 56.5, longitude = 38.5, accuracy = 10f)
        assertEquals(56.5, session.node(42u)!!.latitude!!, 1e-9)
        // nodeinfo с другой своей позицией → игнор (блокировка)
        session.handleFromRadioBytes(nodeInfoPacket(num = 42u, latI = 532000000, lonI = 501000000))
        assertEquals(56.5, session.node(42u)!!.latitude!!, 1e-9) // всё ещё GPS телефона
    }

    @Test
    fun testPhoneGpsDisableRestoresManual() {
        // При выключении GPS телефона ручная позиция возвращается своей ноде;
        // переключение GPS НЕ сбивает ручные координаты из настроек
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        session.setFixedPosition(latitude = 55.0, longitude = 37.0, altitude = null)
        // ВКЛ GPS — ручные координаты не сбиваются
        session.setPhoneGpsEnabled(true)
        assertNotNull(session.manualPosition) // вкл GPS не сбивает ручные координаты
        assertEquals(55.0, session.manualPosition!!.latitude, 1e-9)
        session.updatePhoneGpsFix(latitude = 56.5, longitude = 38.5, accuracy = 10f)
        assertEquals(56.5, session.node(42u)!!.latitude!!, 1e-9)
        assertNotNull(session.manualPosition) // фикс GPS не сбивает ручные координаты
        // ВЫКЛ GPS — ручные координаты не сбиваются и восстанавливаются ноде
        session.setPhoneGpsEnabled(false)
        assertNull(session.phoneGpsFix)
        assertNotNull(session.manualPosition) // выкл GPS не сбивает ручные координаты
        assertEquals(55.0, session.manualPosition!!.latitude, 1e-9)
        assertEquals(37.0, session.manualPosition!!.longitude, 1e-9)
        assertEquals(55.0, session.node(42u)!!.latitude!!, 1e-9) // ручная восстановлена
        assertEquals(55.0, session.effectivePosition()!!.first, 1e-9)
    }

    @Test
    fun testZeroPositionIsNotValid() {
        // (0,0) = GPS без фикса / позиция не задана — не валидная позиция
        // (список/карта/расстояния/«На карте» её игнорируют)
        session.handleFromRadioBytes(myInfoPacket(42u))
        session.handleFromRadioBytes(nodeInfoPacket(num = 999u, latI = 0, lonI = 0))
        val node = session.node(999u)
        assertNotNull(node)
        assertFalse(node!!.hasValidPosition)
    }

    @Test
    fun testSelfMessageMarkedDelivered() {
        // Личное сообщение себе (карточка своей ноды из списка): рация не
        // подтверждает его эхом — статус сразу «доставлено», без ожидания ACK
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.sendText(7u, "note to self")
        assertEquals(1, sent.size)
        decodeSentPacket() // пакет кодируется и декодируется (want_ack=false)
        val msgs = session.conversation(7u)
        assertEquals(1, msgs.size)
        assertEquals("note to self", msgs[0].text)
        assertEquals(MessageStatus.Delivered, msgs[0].status)
    }

    @Test
    fun testSendPositionViaJni() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Ручная позиция (приоритет manual → рация — та же семантика,
        // что у effectivePosition/карты)
        session.setFixedPosition(latitude = 55.7558, longitude = 37.6173, altitude = 200)
        rateClockMs += 10_000 // S9: setFixedPosition отправил POSITION_APP — окно 10 с прошло
        sent.clear()
        assertTrue(session.sendPosition(1234u))
        assertEquals(1, sent.size)

        // ToRadio → FromRadio → JNI decode → проверка полей
        val fromRadio = wrapToRadioAsFromRadio(sent[0])
        val json = MeshCBridge.nativeDecodeFromRadio(fromRadio)
        assertNotNull("закодированный пакет должен декодироваться", json)
        val event = MeshEventParser.parse(json!!)
        assertTrue(event is MeshEvent.MeshPacketEvent)
        val pkt = event as MeshEvent.MeshPacketEvent
        assertEquals(1234u, pkt.to)
        assertEquals(3u, pkt.portnum) // POSITION_APP
        assertTrue(pkt.hasPosPayload)
        assertEquals(557558000, pkt.posLatitudeI!!)  // 55.7558° в 1e-7
        assertEquals(376173000, pkt.posLongitudeI!!) // 37.6173° в 1e-7
        assertEquals(200, pkt.posAltitude)

        // Состояние сессии: сообщение геопозиции со статусом Sending
        // (личный чат — want_ack=true, ACK придёт отдельно)
        val msgs = session.conversation(1234u)
        assertEquals(1, msgs.size)
        val msg = msgs[0]
        assertTrue(msg.isLocation)
        assertEquals(55.7558, msg.latitude!!, 1e-9)
        assertEquals(37.6173, msg.longitude!!, 1e-9)
        assertEquals(200, msg.altitude)
        assertEquals(MessageStatus.Sending, msg.status)
        assertEquals("📍 55.75580, 37.61730 · 200 м", msg.text)

        // Routing ACK для этого пакета → Delivered
        val ack = routingPacket(requestID = msg.packetID, errorReason = null)
        session.handleFromRadioBytes(ack)
        assertEquals(MessageStatus.Delivered, session.conversation(1234u)[0].status)
    }

    @Test
    fun testRxLevelRequestViaJni() {
        // Запрос уровня приёма («ping»): POSITION_APP + want_response/want_ack
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.handleFromRadioBytes(nodeInfoPacket(num = 1234u, latI = 557558000, lonI = 376173000))
        // Ручная позиция (включается в ping-пакет — протокольная семантика
        // запроса позиции; та же приоритетная цепочка, что у sendPosition)
        session.setFixedPosition(latitude = 55.7558, longitude = 37.6173, altitude = null)
        rateClockMs += 10_000 // S9: setFixedPosition отправил POSITION_APP — окно 10 с прошло
        sent.clear()
        session.sendRxLevelRequest(1234u)
        assertEquals(1, sent.size)

        // ToRadio → FromRadio → JNI decode → проверка полей запроса
        val fromRadio = wrapToRadioAsFromRadio(sent[0])
        val json = MeshCBridge.nativeDecodeFromRadio(fromRadio)
        assertNotNull(json)
        val req = MeshEventParser.parse(json!!) as MeshEvent.MeshPacketEvent
        assertEquals(1234u, req.to)
        assertEquals(3u, req.portnum) // POSITION_APP
        assertTrue(req.hasPosPayload)
        assertEquals(557558000, req.posLatitudeI!!)
        assertEquals(376173000, req.posLongitudeI!!)
        // Состояние сессии: запрос уровня приёма идёт
        val nodePending = session.node(1234u)
        assertNotNull(nodePending)
        assertTrue(nodePending!!.rxLevelPending)
        assertNull(nodePending.rxLevelError)

        // Implicit ACK от своей же рации (from = myNodeNum; прошивка услышала
        // ретрансляцию пакета — пакет распространяется, но это НЕ ответ цели):
        // запрос НЕ завершается — pending остаётся, ждём настоящий ответ ноды
        val implicitAck = routingPacket(requestID = req.id, errorReason = null, from = 7u)
        session.handleFromRadioBytes(implicitAck)
        val nodePropagating = session.node(1234u)
        assertNotNull(nodePropagating)
        assertTrue("implicit ACK не должен завершать запрос", nodePropagating!!.rxLevelPending)
        assertNull(nodePropagating.rxLevelSnr)
        assertNull(nodePropagating.rxLevelRssi)

        // ACK от ноды с метриками приёма → уровень записан (rx_snr/rx_rssi
        // заполняет прошивка при приёме «для отображения»)
        val ack = routingPacket(requestID = req.id, errorReason = null, from = 1234u,
                                rxSnr = 7.5f, rxRssi = -85)
        session.handleFromRadioBytes(ack)
        val node = session.node(1234u)
        assertNotNull(node)
        assertFalse(node!!.rxLevelPending)
        assertNull(node.rxLevelError)
        assertEquals(7.5f, node.rxLevelSnr!!, 1e-3f)
        assertEquals(-85, node.rxLevelRssi)
        assertNotNull(node.rxLevelAt)
        // Текст уровня и грубая оценка дальности (-85 дБм ≈ 2.3 км по модели)
        assertEquals("-85 dBm · SNR 7.5 dB", session.rxLevelText(1234u))
        val km = session.rxLevelDistanceKm(1234u)
        assertNotNull(km)
        assertTrue(km!! in 1.0..5.0)

        // NAK от самой ноды (например, NO_RESPONSE — «нет сервиса отвечать»):
        // ноду услышали — уровень записывается, ошибка не ставится
        sent.clear()
        rateClockMs += 10_000 // S9: окно позиции (10 с) прошло — ping принимается
        session.sendRxLevelRequest(1234u)
        assertEquals(1, sent.size)
        val req2 = wrapToRadioAsFromRadio(sent[0]).let {
            MeshEventParser.parse(MeshCBridge.nativeDecodeFromRadio(it)!!) as MeshEvent.MeshPacketEvent
        }
        val nak = routingPacket(requestID = req2.id, errorReason = 8, from = 1234u,
                                rxSnr = 6.0f, rxRssi = -90)
        session.handleFromRadioBytes(nak)
        val node2 = session.node(1234u)
        assertNotNull(node2)
        assertFalse(node2!!.rxLevelPending)
        assertNull("NAK от ноды — не ошибка уровня приёма", node2.rxLevelError)
        assertEquals(6.0f, node2.rxLevelSnr!!, 1e-3f)
        assertEquals(-90, node2.rxLevelRssi)

        // Позиция-ответ на ping (хук want_response): уровень записан, но в
        // чат НЕ добавлен (ответ на запрос не засоряет переписку), позиция
        // ноды обновлена; дедуп-трекер не тронут — штатная рассылка той же
        // позиции позже всё равно попадёт в чат
        sent.clear()
        rateClockMs += 10_000 // S9: окно позиции (10 с) прошло — ping принимается
        session.sendRxLevelRequest(1234u)
        assertEquals(1, sent.size)
        val req3 = wrapToRadioAsFromRadio(sent[0]).let {
            MeshEventParser.parse(MeshCBridge.nativeDecodeFromRadio(it)!!) as MeshEvent.MeshPacketEvent
        }
        val posResponse = positionResponsePacket(requestID = req3.id, from = 1234u,
                                                 latI = 532000000, lonI = 501000000,
                                                 rxSnr = 5.0f, rxRssi = -95)
        session.handleFromRadioBytes(posResponse)
        val node3 = session.node(1234u)
        assertNotNull(node3)
        assertFalse(node3!!.rxLevelPending)
        assertNull(node3.rxLevelError)
        assertEquals(5.0f, node3.rxLevelSnr!!, 1e-3f)
        assertEquals(-95, node3.rxLevelRssi)
        assertTrue("позиция-ответ ping-запроса не должна попадать в чат",
                   session.conversation(1234u).isEmpty())
        assertEquals(53.2, node3.latitude!!, 1e-9) // позиция ноды обновлена
        assertEquals(50.1, node3.longitude!!, 1e-9)

        // Входящий ping-запрос (мы — цель): другая нода пингует нас. Позиция
        // в пакете — позиция просящей стороны: позиция ноды обновляется, но
        // в чат не добавляется и не уведомляет (регресс: ping-запрос с другой
        // станции ронял 📍-сообщение в чат цели как обычную позицию)
        session.handleFromRadioBytes(nodeInfoPacket(num = 555u, latI = 550000000, lonI = 370000000))
        session.handleFromRadioBytes(
            incomingPingRequestPacket(from = 555u, to = 7u, latI = 557000000, lonI = 377000000),
        )
        val node555 = session.node(555u)
        assertNotNull(node555)
        assertEquals(55.7, node555!!.latitude!!, 1e-9) // позиция обновлена
        assertEquals(37.7, node555.longitude!!, 1e-9)
        assertTrue("входящий ping-запрос не должен попадать в чат",
                   session.conversation(555u).isEmpty())
    }

    @Test
    fun testSendPositionToChannelViaJni() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        session.setFixedPosition(latitude = 55.7558, longitude = 37.6173, altitude = null)
        rateClockMs += 10_000 // S9: setFixedPosition отправил POSITION_APP — окно 10 с прошло
        sent.clear()
        assertTrue(session.sendPosition(2))
        assertEquals(1, sent.size)

        val fromRadio = wrapToRadioAsFromRadio(sent[0])
        val json = MeshCBridge.nativeDecodeFromRadio(fromRadio)
        assertNotNull(json)
        val pkt = MeshEventParser.parse(json!!) as MeshEvent.MeshPacketEvent
        assertEquals(0xFFFFFFFFu, pkt.to) // broadcast
        assertEquals(2, pkt.channel.toInt())
        assertEquals(3u, pkt.portnum)
        assertTrue(pkt.hasPosPayload)
        assertNull("высота не задана — поле опускается", pkt.posAltitude)

        // Broadcast: статус сразу «доставлено» (ACK не ждём — как у текста канала)
        val msgs = session.channelConversation(2)
        assertEquals(1, msgs.size)
        assertTrue(msgs[0].isLocation)
        assertEquals(MessageStatus.Delivered, msgs[0].status)
        assertEquals("📍 55.75580, 37.61730", msgs[0].text)
    }

    @Test
    fun testIncomingPositionMessage() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Личный POSITION_APP от ноды 777 → сообщение геопозиции в личный чат
        session.handleFromRadioBytes(
            positionPacket(from = 777u, to = 7u, id = 100u, channel = 0u,
                           latI = 557558000, lonI = 376173000, alt = 200))
        val msgs = session.conversation(777u)
        assertEquals(1, msgs.size)
        val msg = msgs[0]
        assertTrue(msg.isLocation)
        assertTrue(msg.isIncoming)
        assertEquals(55.7558, msg.latitude!!, 1e-9)
        assertEquals(37.6173, msg.longitude!!, 1e-9)
        assertEquals(200, msg.altitude)
        assertEquals("📍 55.75580, 37.61730 · 200 м", msg.text)
        // Непрочитанные: разговор не открыт
        assertEquals(1, session.unreadCount("node:777"))

        // Дедупликация: та же нода + те же координаты в течение 5 минут —
        // не добавляем повторно (авто-рассылка/дубликат доставки)
        session.handleFromRadioBytes(
            positionPacket(from = 777u, to = 7u, id = 101u, channel = 0u,
                           latI = 557558000, lonI = 376173000, alt = 200))
        assertEquals(1, session.conversation(777u).size)

        // Новые координаты — новое сообщение
        session.handleFromRadioBytes(
            positionPacket(from = 777u, to = 7u, id = 102u, channel = 0u,
                           latI = 557600000, lonI = 376200000, alt = null))
        assertEquals(2, session.conversation(777u).size)
        assertTrue(session.conversation(777u)[1].isLocation)
        assertNull(session.conversation(777u)[1].altitude)

        // Broadcast POSITION_APP → сообщение в чат канала (канал 2) —
        // только при включённой настройке показа рассылок каналов
        session.setShowChannelPositions(true)
        session.handleFromRadioBytes(
            positionPacket(from = 888u, to = 0xFFFFFFFFu, id = 103u, channel = 2u,
                           latI = 557500000, lonI = 376100000, alt = null))
        val chanMsgs = session.channelConversation(2)
        assertEquals(1, chanMsgs.size)
        assertTrue(chanMsgs[0].isLocation)
        assertEquals(888u, chanMsgs[0].fromNode)
        assertEquals(2, chanMsgs[0].channelIndex)

        // (0,0) — GPS без фикса: сообщение не создаётся
        session.handleFromRadioBytes(
            positionPacket(from = 999u, to = 7u, id = 104u, channel = 0u,
                           latI = 0, lonI = 0, alt = null))
        assertTrue(session.conversation(999u).isEmpty())
    }

    @Test
    fun testDeleteMessageLocal() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Два сообщения в личном чате
        session.handleFromRadioBytes(textPacket(from = 777u, to = 7u, id = 100u, channel = 0u, text = "первое"))
        session.handleFromRadioBytes(textPacket(from = 777u, to = 7u, id = 101u, channel = 0u, text = "второе"))
        assertEquals(2, session.conversation(777u).size)

        // Удаление первого — остальная история сохраняется
        val first = session.conversation(777u)[0]
        session.deleteMessage(first, 777u)
        val remaining = session.conversation(777u)
        assertEquals(1, remaining.size)
        assertEquals("второе", remaining[0].text)

        // Повторное удаление уже удалённого — no-op (не падает)
        session.deleteMessage(first, 777u)
        assertEquals(1, session.conversation(777u).size)

        // Удаление сообщения с реакциями: реакции сообщения тоже стираются
        session.handleFromRadioBytes(textPacket(from = 777u, to = 7u, id = 102u, channel = 0u, text = "с реакцией"))
        val target = session.conversation(777u).last()
        session.handleFromRadioBytes(reactionPacket(from = 777u, to = 7u, id = 103u, channel = 0u,
            emoji = "👍", replyID = target.packetID))
        assertEquals(1, session.reactionChips("node:777", target.packetID).size)
        session.deleteMessage(target, 777u)
        assertTrue(session.reactionChips("node:777", target.packetID).isEmpty())
    }

    @Test
    fun testClearConversationAndChannel() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Личный чат и канал с сообщениями
        session.handleFromRadioBytes(textPacket(from = 777u, to = 7u, id = 100u, channel = 0u, text = "dm"))
        session.handleFromRadioBytes(textPacket(from = 888u, to = 0xFFFFFFFFu, id = 101u, channel = 2u, text = "chan"))
        assertEquals(1, session.conversation(777u).size)
        assertEquals(1, session.channelConversation(2).size)

        // Очистка личного и каналовой истории
        session.clearConversation(777u)
        session.clearConversation(2)
        assertTrue(session.conversation(777u).isEmpty())
        assertTrue(session.channelConversation(2).isEmpty())
    }

    @Test
    fun testDeleteMessagePersisted() {
        // Удаление → «рестарт»: сообщение не восстанавливается из архива
        val storeFile = File.createTempFile("meshclient-delete-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val session1 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        session1.handleConnectionChanged(true)
        session1.handleFromRadioBytes(myInfoPacket(7u))
        session1.handleFromRadioBytes(textPacket(from = 777u, to = 7u, id = 100u, channel = 0u, text = "keep me"))
        assertEquals(1, session1.conversation(777u).size)
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()

        // Новая сессия на том же файле — сообщение восстановлено
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertEquals(1, session2.conversation(777u).size)
        session2.deleteMessage(session2.conversation(777u)[0], 777u)
        assertTrue(session2.conversation(777u).isEmpty())
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()

        // Ещё один «рестарт» — сообщение не вернулось
        val session3 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertTrue(session3.conversation(777u).isEmpty())
    }

    @Test
    fun testChannelPositionBroadcastHiddenByDefault() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Нода 777 уже известна (nodeinfo с позицией 55.0, 37.0)
        session.handleFromRadioBytes(nodeInfoPacket(num = 777u, latI = 550000000, lonI = 370000000))

        // Broadcast POSITION_APP: сообщение НЕ создаётся (настройка по
        // умолчанию выключена — авто-рассылки не спамят чаты каналов),
        // но позиция ноды обновляется (карта, расстояния)
        session.handleFromRadioBytes(
            positionPacket(from = 777u, to = 0xFFFFFFFFu, id = 100u, channel = 0u,
                           latI = 557558000, lonI = 376173000, alt = 200))
        assertTrue(session.channelConversation(0).isEmpty())
        val node = session.node(777u)
        assertNotNull(node)
        assertEquals(55.7558, node!!.latitude!!, 1e-9)
        assertEquals(37.6173, node.longitude!!, 1e-9)
        assertEquals(200, node.altitude)

        // Личная позиция (DM) показывается всегда, даже при выключенной настройке
        session.handleFromRadioBytes(
            positionPacket(from = 777u, to = 7u, id = 101u, channel = 0u,
                           latI = 557600000, lonI = 376200000, alt = null))
        assertEquals(1, session.conversation(777u).size)
        assertTrue(session.conversation(777u)[0].isLocation)

        // Включение настройки → следующий broadcast становится сообщением канала
        session.setShowChannelPositions(true)
        session.handleFromRadioBytes(
            positionPacket(from = 888u, to = 0xFFFFFFFFu, id = 102u, channel = 0u,
                           latI = 558000000, lonI = 377000000, alt = null))
        assertEquals(1, session.channelConversation(0).size)
        assertEquals(888u, session.channelConversation(0)[0].fromNode)
    }

    @Test
    fun testShowChannelPositionsPersisted() {
        val storeFile = File.createTempFile("meshclient-pospref-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val session1 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        // По умолчанию выключено (новый/старый файл без поля)
        assertFalse(session1.showChannelPositions)
        session1.setShowChannelPositions(true)
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()

        // «Рестарт»: настройка восстановлена из архива
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertTrue(session2.showChannelPositions)
    }

    /** FromRadio{packet{decoded{portnum=3 POSITION_APP, payload=Position}}} */
    private fun positionPacket(from: UInt, to: UInt, id: UInt, channel: UInt,
                               latI: Int, lonI: Int, alt: Int?): ByteArray {
        val pos = WireWriter()
        pos.fixed32Field(1, latI.toUInt())   // latitude_i (sfixed32)
        pos.fixed32Field(2, lonI.toUInt())   // longitude_i (sfixed32)
        alt?.let { pos.u32(3, it.toLong()) } // altitude (varint int32)
        val data = WireWriter().apply {
            u32(1, 3)                        // Data.portnum = POSITION_APP
            bytes(2, pos.toByteArray())      // Data.payload
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from)
        pkt.fixed32Field(2, to)
        if (channel != 0u) pkt.u32(3, channel.toLong())
        pkt.fixed32Field(6, id)
        pkt.bytes(4, data)
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** NodeInfo-пакет (FromRadio.node_info) для произвольной сессии */
    private fun nodeInfoPacket(num: UInt, latI: Int, lonI: Int, lastHeardEpoch: UInt? = null): ByteArray {
        val ni = WireWriter()
        ni.u32(1, num.toLong()) // NodeInfo.num
        val pos = WireWriter()
        pos.fixed32Field(1, latI.toUInt()) // latitude_i (sfixed32)
        pos.fixed32Field(2, lonI.toUInt()) // longitude_i (sfixed32)
        ni.bytes(3, pos.toByteArray()) // NodeInfo.position
        ni.fixed32Field(5, lastHeardEpoch ?: (System.currentTimeMillis() / 1000).toUInt()) // last_heard
        return WireWriter().apply { bytes(4, ni.toByteArray()) }.toByteArray()
    }

    /** User{...} для payload NODEINFO_APP mesh-пакета (S3): только переданные
        поля (proto3 default omission — нули/пустые строки не кодируются) */
    private fun userInfo(id: String? = null, longName: String? = null,
                         shortName: String? = null, hwModel: Int? = null,
                         role: Int? = null): ByteArray {
        val w = WireWriter()
        id?.let { w.bytes(1, it.toByteArray()) }        // User.id = 1
        longName?.let { w.bytes(2, it.toByteArray()) }  // User.long_name = 2
        shortName?.let { w.bytes(3, it.toByteArray()) } // User.short_name = 3
        hwModel?.let { w.u32(5, it.toLong()) }          // User.hw_model = 5
        role?.let { w.u32(7, it.toLong()) }             // User.role = 7
        return w.toByteArray()
    }

    /** NODEINFO_APP mesh-пакет: FromRadio{packet{from, to=broadcast, id,
        decoded{portnum=4, payload=User}}} — рантайм-данные нод (S3) */
    private fun nodeInfoMeshPacket(from: UInt, id: UInt, user: ByteArray): ByteArray {
        val data = WireWriter().apply {
            u32(1, 4L)       // Data.portnum = NODEINFO_APP
            bytes(2, user)   // Data.payload = User
        }.toByteArray()
        val pkt = WireWriter().apply {
            fixed32Field(1, from)                          // MeshPacket.from
            fixed32Field(2, MeshEventParser.BROADCAST_ADDR) // MeshPacket.to
            fixed32Field(6, id)                            // MeshPacket.id
            bytes(4, data)                                 // MeshPacket.decoded
        }.toByteArray()
        return WireWriter().apply { bytes(2, pkt) }.toByteArray() // FromRadio.packet
    }

    @Test
    fun testChannelAndConfigComplete() {
        // Channel: index=2, role=1 (primary), name="Main", psk=0x01
        val psk = byteArrayOf(0x01)
        val name = "Main".toByteArray()
        val channelSettings = WireWriter().apply {
            bytes(2, psk)   // ChannelSettings.psk = 2
            bytes(3, name)  // ChannelSettings.name = 3
        }.toByteArray()
        val channel = WireWriter().apply {
            u32(1, 2)                      // Channel.index = 2
            bytes(2, channelSettings)      // Channel.settings = 2
            u32(3, 1)                      // Channel.role = 1 (primary)
        }.toByteArray()
        val fromRadio = WireWriter().apply { bytes(10, channel) }.toByteArray() // FromRadio.channel = 10
        session.handleFromRadioBytes(fromRadio)

        val channels = session.channelsSnapshot()
        assertEquals(1, channels.size)
        assertEquals("Main", channels[0].name)
        assertTrue(channels[0].isPrimary)
        assertEquals(1, channels[0].pskSize)

        // config_complete_id
        val cfgComplete = WireWriter().apply { u32(7, 777) }.toByteArray() // field 7 varint
        session.handleFromRadioBytes(cfgComplete)
        assertTrue(session.configReady)
    }

    // ---- NODEINFO_APP mesh-пакет: рантайм-данные нод (находка S3) ----
    // Вне дампа конфигурации FromRadio.node_info не отправляется (PhoneAPI),
    // а прошивка доставляет NODEINFO_APP broadcast-пакеты как FromRadio.packet
    // с decoded User-payload (периодическая рассылка/ответ на запрос/push
    // профиля) — байты → JNI → C → JSON → сессия.

    @Test
    fun testNodeInfoMeshPacketUpdatesKnownNode() {
        // Подключение + my_info + дамп ноды 999 («old-name») + config_complete
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        feedNodeInfo(num = 999u, latI = 0, lonI = 0, alt = null, hopsAway = null,
            battery = null, hwModel = null, role = null, longName = "old-name")
        session.handleFromRadioBytes(WireWriter().apply { u32(7, 777) }.toByteArray())
        assertEquals("old-name", session.nodesSnapshot().first { it.num == 999u }.longName)

        // NODEINFO_APP-пакет от 999 с новым именем — база обновляется без дампа
        session.handleFromRadioBytes(nodeInfoMeshPacket(from = 999u, id = 101u,
            user = userInfo(longName = "new-name", shortName = "NN")))
        val node = session.nodesSnapshot().first { it.num == 999u }
        assertEquals("new-name", node.longName)
        assertEquals("NN", node.shortName)
        // lastHeard свежий (нода «услышана» — индикатор «в эфире»)
        assertNotNull(node.lastHeard)
        assertTrue(System.currentTimeMillis() - node.lastHeard!!.time < 10_000)
    }

    @Test
    fun testNodeInfoMeshPacketNewNodeAlert() {
        var alerts = 0
        var lastBody: String? = null
        session.onAlert = { _, body, _ -> alerts++; lastBody = body }
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        session.handleFromRadioBytes(WireWriter().apply { u32(7, 777) }.toByteArray())
        assertTrue(session.configReady)

        // Незнакомая нода прислала NODEINFO_APP-пакет — «Новая нода в сети»
        session.handleFromRadioBytes(nodeInfoMeshPacket(from = 555u, id = 102u,
            user = userInfo(id = "!0000022b", longName = "fresh-node", shortName = "FN",
                hwModel = 5, role = 2)))
        assertEquals(1, alerts)
        assertEquals("Новая нода в сети", lastBody)
        val node = session.nodesSnapshot().first { it.num == 555u }
        assertEquals("fresh-node", node.longName)
        assertEquals("FN", node.shortName)
        assertEquals("heltecV20", node.hwModelText)
        assertEquals("Router", node.roleText)
        assertNotNull(node.lastHeard)

        // Повторный пакет той же ноды — без дубля алерта; имя не меняется
        session.handleFromRadioBytes(nodeInfoMeshPacket(from = 555u, id = 103u,
            user = userInfo(id = "!0000022b", longName = "fresh-node", shortName = "FN")))
        assertEquals(1, alerts)
        assertEquals("fresh-node", session.nodesSnapshot().first { it.num == 555u }.longName)
    }

    @Test
    fun testLastHeardUpdatedByTextPacket() {
        // S3(a): текстовые сообщения обновляют lastHeard (раньше фиксировался
        // лишь на дампе). Дамп без last_heard → lastHeard = null → текст → свежий
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        val ni = WireWriter().apply {
            u32(1, 999L)                                // NodeInfo.num
            bytes(2, userInfo(longName = "txt-node"))   // NodeInfo.user
        }.toByteArray()
        session.handleFromRadioBytes(WireWriter().apply { bytes(4, ni) }.toByteArray())
        session.handleFromRadioBytes(WireWriter().apply { u32(7, 777) }.toByteArray())
        val before = session.nodesSnapshot().first { it.num == 999u }.lastHeard
        assertNull(before) // в дампе нет last_heard — lastHeard не задан

        // Текст от ноды 999 → lastHeard обновлён
        session.handleFromRadioBytes(textPacket(from = 999u, to = 42u, id = 55u,
            channel = 0u, text = "hello"))
        val after = session.nodesSnapshot().first { it.num == 999u }.lastHeard
        assertNotNull(after)
        assertTrue(System.currentTimeMillis() - after!!.time < 10_000)
    }

    @Test
    fun testNodeInfoMeshPacketBrokenUserIgnored() {
        // Битый User-payload (обрезанное LEN-поле): C-декодер пакет валиден,
        // но флаг User не выставлен — сессия данные не применяет (порт macOS)
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(42u))
        feedNodeInfo(num = 999u, latI = 0, lonI = 0, alt = null, hopsAway = null,
            battery = null, hwModel = null, role = null, longName = "known")
        session.handleFromRadioBytes(WireWriter().apply { u32(7, 777) }.toByteArray())

        session.handleFromRadioBytes(nodeInfoMeshPacket(from = 999u, id = 104u,
            user = byteArrayOf(0x0A, 0xFF.toByte())))
        val node = session.nodesSnapshot().first { it.num == 999u }
        assertEquals("known", node.longName) // имя не изменилось
        assertEquals(1, session.nodesSnapshot().size) // новая нода не создана
    }

    // ---- Таймаут ACK (долг S6) ----
    // Подтверждение доставки может потеряться на сети (или прошивка молчит для
    // oversized-пакетов — живой тест 2026-12-23): без таймаута сообщение висело
    // «⏳» навсегда. Теперь через ACK_TIMEOUT_MS (60 с) — Failed («нет
    // подтверждения»). ManualScheduler фаерит таймаут вручную.

    @Test
    fun testAckTimeoutMarksFailed() {
        val sched = ManualScheduler()
        val sent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val mark = sched.mark() // после подключения: фаерим только ACK-таймаут
        session.sendText(1234u, "проверка таймаута ACK")
        assertEquals(MessageStatus.Sending, session.conversation(1234u)[0].status)
        // ACK не пришёл → таймаут помечает сообщение Failed («нет подтверждения»)
        sched.fireNewerThan(mark)
        assertEquals(MessageStatus.Failed, session.conversation(1234u)[0].status)
    }

    @Test
    fun testAckCancelsTimeout() {
        // ACK от ноды-получателя → Delivered, таймаут отменён (доставленное
        // сообщение не должно стать Failed спустя 60 с).
        val sched = ManualScheduler()
        val sent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val mark = sched.mark()
        session.sendText(1234u, "проверка отмены таймаута")
        val pktID = session.conversation(1234u)[0].packetID
        session.handleFromRadioBytes(routingPacket(requestID = pktID, errorReason = null, from = 1234u))
        assertEquals(MessageStatus.Delivered, session.conversation(1234u)[0].status)
        // Таймаут отменён — фаерим его: доставленное сообщение остаётся Delivered
        sched.fireNewerThan(mark)
        assertEquals(MessageStatus.Delivered, session.conversation(1234u)[0].status)
    }

    // ---- 0.15.0: таймаут ACK реакции (follow-up S6 из 0.10.1 п.1.7) ----
    // Личная реакция не висит «⏳» навсегда: нет ACK/NAK за 60 с → Failed
    // («нет подтверждения доставки»). Broadcast-реакции не ждут ACK по
    // политике (оптимистично Delivered, без регистрации в reactionPackets) —
    // паритет с macOS sendReactionPacket. ManualScheduler фаерит таймаут
    // вручную; зеркала macOS testReactionAck*ManualScheduler.

    @Test
    fun testReactionAckTimeoutMarksFailed() {
        val sched = ManualScheduler()
        val sent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val mark = sched.mark()
        session.sendReaction(1234u, "👍", 999u)
        assertEquals(MessageStatus.Sending,
            session.reactionChips("node:1234", 999u).first().myStatus)
        // ACK не пришёл → таймаут помечает реакцию Failed
        sched.fireNewerThan(mark)
        assertEquals(MessageStatus.Failed,
            session.reactionChips("node:1234", 999u).first().myStatus)
    }

    @Test
    fun testReactionAckCancelsTimeout() {
        val sched = ManualScheduler()
        val sent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val mark = sched.mark()
        sent.clear()   // want_config_id setup'а не считаем
        session.sendReaction(1234u, "👍", 999u)
        // packet_id реакции сессия назначает случайно — из закодированного
        // ToRadio (локальный sent: decodeSentPacket ссылается на классовое
        // поле — здесь инлайн-декод)
        assertEquals(1, sent.size)
        val pktJson = MeshCBridge.nativeDecodeFromRadio(wrapToRadioAsFromRadio(sent[0]))
        assertNotNull(pktJson)
        val pktID = (MeshEventParser.parse(pktJson!!) as MeshEvent.MeshPacketEvent).id
        session.handleFromRadioBytes(routingPacket(requestID = pktID, errorReason = null, from = 1234u))
        assertEquals(MessageStatus.Delivered,
            session.reactionChips("node:1234", 999u).first().myStatus)
        // Таймаут отменён — фаерим: доставленная реакция остаётся Delivered
        sched.fireNewerThan(mark)
        assertEquals(MessageStatus.Delivered,
            session.reactionChips("node:1234", 999u).first().myStatus)
    }

    @Test
    fun testDisconnectCancelsReactionTimeout() {
        val sched = ManualScheduler()
        val sent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val mark = sched.mark()
        session.sendReaction(1234u, "👍", 999u)
        session.handleConnectionChanged(false)   // обрыв → failPendingOnDisconnect
        assertEquals(MessageStatus.Failed,
            session.reactionChips("node:1234", 999u).first().myStatus)
        // Таймаут отменён (общий реестр ackTimeouts) — фаер no-op
        sched.fireNewerThan(mark)
        assertEquals(MessageStatus.Failed,
            session.reactionChips("node:1234", 999u).first().myStatus)
    }

    @Test
    fun testBroadcastReactionNoAckWait() {
        // 0.15.0 паритет: канальная реакция не ждёт ACK — оптимистично
        // Delivered; обрыв НЕ помечает её Failed (не в reactionPackets —
        // подтверждения от всех нод затопили бы канал, та же политика,
        // что у текста/позиции канала; паритет с macOS)
        val sched = ManualScheduler()
        val sent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { sent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sched.mark()
        session.sendReaction(2, "❤", 999u)   // channelIndex 2 — broadcast
        assertEquals(MessageStatus.Delivered,
            session.reactionChips("chan:2", 999u).first().myStatus)
        session.handleConnectionChanged(false)
        assertEquals(MessageStatus.Delivered,
            session.reactionChips("chan:2", 999u).first().myStatus)
    }

    @Test
    fun testOfflineQueueRestoredAfterRestart() {
        // 0.15.0 §3: персист офлайн-очереди — вторая сессия с тем же стором
        // видит очередь после «рестарта» («sending» + offlineQueueCount);
        // при подключении flush обычным путём, запись персиста удалена
        // (паритет с macOS testOfflineQueueRestoredAfterRestart)
        val storeFile = File.createTempFile("meshclient-offline-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val sent1 = mutableListOf<ByteArray>()
        val session1 = MeshSession(
            transport = MeshSession.Transport { sent1.add(it) },
            store = store,
            scheduler = noOpScheduler,
        )
        // Офлайн: sendText встаёт в очередь (персистится сразу)
        session1.sendText(1234u, "офлайн сообщение")
        assertEquals(1, session1.offlineQueueCount)
        assertEquals(MessageStatus.Sending, session1.conversation(1234u)[0].status)
        store.flushPending()   // архив (debounce) — в БД до «рестарта»
        assertEquals(1, store.load().offlineSends.size)

        // «Рестарт»: сессия 2 на том же сторе
        val sent2 = mutableListOf<ByteArray>()
        val session2 = MeshSession(
            transport = MeshSession.Transport { sent2.add(it) },
            store = store,
            scheduler = noOpScheduler,
        )
        assertEquals(1, session2.offlineQueueCount)
        assertEquals(MessageStatus.Sending, session2.conversation(1234u)[0].status)

        // Подключение — flush: пакет очереди ушёл в транспорт
        session2.handleConnectionChanged(true)
        assertEquals(0, session2.offlineQueueCount)
        assertTrue(sent2.isNotEmpty())
        // Запись персиста удалена после flush
        assertEquals(0, store.load().offlineSends.size)
    }

    @Test
    fun testOversizedTextRejected() {
        // Валидация длины (живая находка 2026-12-23): oversized-пакет (>~215 байт
        // текста) прошивка игнорирует молча — сообщение висело бы «⏳» навсегда.
        // Клиент блокирует отправку >200 байт до передачи и явно сообщает об
        // ошибке (lastError), а не молча отбрасывает/не подтверждает.
        val session = MeshSession(
            transport = MeshSession.Transport { },
            store = null,
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val longText = "ы".repeat(150) // 150 кириллических = 300 байт > 200
        session.sendText(1234u, longText)
        assertTrue(session.conversation(1234u).isEmpty()) // oversized не добавлено
        assertNotNull(session.lastError)
        assertTrue(session.lastError!!.contains("слишком длинное"))
        // Короткое сообщение (< лимита) уходит как обычно
        session.sendText(1234u, "короткое") // 16 байт < 200
        assertEquals(1, session.conversation(1234u).size)
    }

    // ---- Rate-limit исходящих (находка S9) ----
    // Прошивка троттлит per portnum (TEXT 2 с / POSITION 10 с / TRACEROUTE 30 с;
    // PhoneAPI.cpp; превышение — NAK RATE_LIMIT_EXCEEDED=38). С ManualScheduler
    // и инъектированными rateClock — детерминированно (без ожидания реального
    // времени). Чистая логика гейта — SendRateLimitTest.

    private class FakeClock(var ms: Long = 0L)

    /** Ручной планировщик: задачи фаерятся явно из теста. Watermark (mark +
        fireNewerThan) — чтобы фаерить только drain-задачи тестового шага,
        не задевая задачи, запланированные setup'ом (config retry и т.п.) */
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
        /** Фаерит незаcancelled-задачи, запланированные не раньше watermark
            (в порядке планов); перепланированные внутри фаера задачи ждут
            следующего вызова */
        fun fireNewerThan(markIndex: Int) {
            val toRun = pending.filter { !it.cancelled && it.index >= markIndex }.toList()
            pending.removeAll(toRun)
            toRun.forEach { it.block() }
        }
    }

    private class RateLimitFixture {
        val clock = FakeClock()
        val sent = mutableListOf<ByteArray>()
        val scheduler = ManualScheduler()
        /** Watermark планировщика после setup (drain-задачи — новее) */
        var mark: Int = 0
        lateinit var session: MeshSession
    }

    /** Сессия с ручным планировщиком и фейковыми часами; подключение + my_info;
        sent очищается (want_config_id из requestConfig не считаем) */
    private fun setupRateLimitTest(): RateLimitFixture {
        val f = RateLimitFixture()
        f.session = MeshSession(
            transport = MeshSession.Transport { f.sent.add(it) },
            store = null,
            scheduler = f.scheduler,
            rateClock = { f.clock.ms },
        )
        f.session.handleConnectionChanged(true)
        f.session.handleFromRadioBytes(myInfoPacket(42u))
        f.sent.clear()
        f.mark = f.scheduler.mark()
        return f
    }

    @Test
    fun testRateLimitQueuesSecondText() {
        val f = setupRateLimitTest()
        // Первое сообщение — сразу (окно открыто)
        f.session.sendText(999u, "first")
        assertEquals(1, f.sent.size)
        // Второе внутри 2-секундного окна — в очередь, не отправляется
        f.session.sendText(999u, "second")
        assertEquals(1, f.sent.size)
        assertEquals(1, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        // Окно не прошло — фаер drain ничего не отправляет (перепланируется)
        f.scheduler.fireNewerThan(f.mark)
        assertEquals(1, f.sent.size)
        // Сдвигаемся за окно и фаерим — отправлено
        f.clock.ms += 2_000
        f.scheduler.fireNewerThan(f.mark)
        assertEquals(2, f.sent.size)
        assertEquals(0, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
    }

    @Test
    fun testRateLimitQueueOrderAndSpacing() {
        val f = setupRateLimitTest()
        f.session.sendText(999u, "m1") // сразу (t=0)
        f.session.sendText(999u, "m2") // очередь
        f.session.sendText(999u, "m3") // очередь (FIFO)
        assertEquals(1, f.sent.size)
        assertEquals(2, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        f.clock.ms += 2_000
        f.scheduler.fireNewerThan(f.mark)          // m2 отправлен; drain перепланируется на m3
        assertEquals(2, f.sent.size)
        assertEquals(1, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        f.clock.ms += 2_000
        f.scheduler.fireNewerThan(f.mark)          // m3 отправлен
        assertEquals(3, f.sent.size)
        assertEquals(0, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
    }

    @Test
    fun testRateLimitDefersSecondPosition() {
        val f = setupRateLimitTest()
        // Позиция своей ноды (иначе отправлять нечего)
        f.session.handleFromRadioBytes(nodeInfoPacket(num = 42u, latI = 532443100, lonI = 501858300))
        assertTrue(f.session.sendPosition(999u))
        assertEquals(1, f.sent.size)
        // Вторая 📍 внутри 10-секундного окна позиции — принята, но в очереди
        assertTrue(f.session.sendPosition(999u))
        assertEquals(1, f.sent.size)
        assertEquals(1, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_POSITION_APP))
        f.clock.ms += 10_000
        f.scheduler.fireNewerThan(f.mark)
        assertEquals(2, f.sent.size)
        assertEquals(0, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_POSITION_APP))
    }

    @Test
    fun testRateLimitRejectsTracerouteInWindow() {
        val f = setupRateLimitTest()
        f.session.sendTraceroute(999u)
        assertEquals(1, f.sent.size)
        // Второй внутри 30-секундного окна — отклонён (не в очереди)
        f.session.sendTraceroute(999u)
        assertEquals(1, f.sent.size)
        assertEquals(0, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TRACEROUTE))
        assertTrue(f.session.statusText.contains("Трассировка"))
        // После окна — снова принимается
        f.clock.ms += 30_000
        f.session.sendTraceroute(999u)
        assertEquals(2, f.sent.size)
    }

    @Test
    fun testRateLimitRejectsRxLevelInPositionWindow() {
        val f = setupRateLimitTest()
        f.session.handleFromRadioBytes(nodeInfoPacket(num = 42u, latI = 532443100, lonI = 501858300))
        // Позиция отправлена — 10-секундное окно позиции занято
        assertTrue(f.session.sendPosition(999u))
        assertEquals(1, f.sent.size)
        // rx-level ping внутри окна позиции — отклонён (не отправляется)
        f.session.sendRxLevelRequest(999u)
        assertEquals(1, f.sent.size)
        assertTrue(f.session.statusText.contains("Уровень приёма"))
        // После окна позиции — ping уходит
        f.clock.ms += 10_000
        f.session.sendRxLevelRequest(999u)
        assertEquals(2, f.sent.size)
    }

    @Test
    fun testRateLimitQueueClearedOnDisconnect() {
        val f = setupRateLimitTest()
        f.session.sendText(999u, "first")
        f.session.sendText(999u, "second") // очередь
        assertEquals(1, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        // Обрыв: drain-задачи отменены, очередь очищена
        f.session.handleConnectionChanged(false)
        assertEquals(0, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        f.scheduler.fireNewerThan(f.mark) // все задачи отменены обрывом — фаерить нечего
        assertEquals(1, f.sent.size)
        // Переподключение: rate-limiter переживает reconnect (состояние
        // лимитера прошивки тоже не сбрасывается) — окно от первого сообщения
        // ещё открыто, новое сообщение встаёт в очередь
        f.session.handleConnectionChanged(true)
        f.session.handleFromRadioBytes(myInfoPacket(42u))
        f.sent.clear()
        val mark2 = f.scheduler.mark() // config retry переподключения — не фаерим
        f.session.sendText(999u, "after reconnect")
        assertEquals(0, f.sent.size)
        assertEquals(1, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        f.clock.ms += 2_000
        f.scheduler.fireNewerThan(mark2)
        assertEquals(1, f.sent.size)
    }

    @Test
    fun testRateLimitReactionSharesTextWindow() {
        val f = setupRateLimitTest()
        f.session.sendText(999u, "msg") // сразу (t=0)
        // Реакция внутри окна текста — тот же portnum TEXT_MESSAGE → очередь
        f.session.sendReaction(999u, "👍", 777u)
        assertEquals(1, f.sent.size)
        assertEquals(1, f.session.rateLimitedQueueDepth(MeshEventParser.PORT_TEXT_MESSAGE))
        f.clock.ms += 2_000
        f.scheduler.fireNewerThan(f.mark)
        assertEquals(2, f.sent.size)
    }

    @Test
    fun testLoraConfigSection() {
        // Config{oneof lora=6: LoRaConfig{region=9, modem_preset=0, hop_limit=7, tx_power=27}}
        val lora = WireWriter().apply {
            u32(7, 9)    // region = 9 (RU)
            u32(8, 7)    // hop_limit = 7
            i32(10, 27)  // tx_power = 27
        }.toByteArray()
        val config = WireWriter().apply { bytes(6, lora) }.toByteArray() // Config.lora = 6
        val fromRadio = WireWriter().apply { bytes(5, config) }.toByteArray() // FromRadio.config = 5
        session.handleFromRadioBytes(fromRadio)

        val loraInfo = session.loraInfo
        assertNotNull(loraInfo)
        assertEquals(9, loraInfo!!.regionRaw)
        assertEquals(7u, loraInfo.hopLimit)
        assertEquals(27, loraInfo.txPower)
    }

    @Test
    fun testLoraIgnoreIncomingPacked() {
        // LoRaConfig{ignore_incoming=103 PACKED [10,20,30]} — форма, в которой
        // прошивка (nanopb «always pack arrays») шлёт repeated-скаляры (P-S2).
        // Полная цепь: байты → JNI → C-декодер (packed-декод) → JSON →
        // MeshEventParser → сессия → loraInfo.ignoreIncoming.
        val packedBlock = byteArrayOf(0x0A, 0x14, 0x1E) // варинты 10, 20, 30
        val lora = WireWriter().apply {
            u32(7, 9)                       // region = 9 (RU)
            bytes(103, packedBlock)         // ignore_incoming packed (field 103, LEN)
        }.toByteArray()
        val config = WireWriter().apply { bytes(6, lora) }.toByteArray() // Config.lora = 6
        val fromRadio = WireWriter().apply { bytes(5, config) }.toByteArray() // FromRadio.config = 5
        session.handleFromRadioBytes(fromRadio)

        val loraInfo = session.loraInfo
        assertNotNull(loraInfo)
        assertEquals(listOf(10u, 20u, 30u), loraInfo!!.ignoreIncoming)
        assertEquals(9, loraInfo.regionRaw)
    }

    @Test
    fun testIncomingDmAndBroadcast() {
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Личное сообщение: from=555, to=7 (мы), id=100, текст "privet"
        // Разговор ключуется peer-нодой (555) — как в Swift-версии
        val dm = textPacket(from = 555u, to = 7u, id = 100u, channel = 0u, text = "privet")
        session.handleFromRadioBytes(dm)
        assertEquals(1, session.conversation(555u).size)
        assertEquals("privet", session.conversation(555u)[0].text)
        assertTrue(session.conversation(555u)[0].isIncoming)

        // Broadcast в канал 2: to=0xFFFFFFFF, id=101, текст "poka"
        val bc = textPacket(from = 556u, to = 0xFFFFFFFFu, id = 101u, channel = 2u, text = "poka")
        session.handleFromRadioBytes(bc)
        assertEquals(1, session.channelConversation(2).size)
        assertEquals("poka", session.channelConversation(2)[0].text)
    }

    @Test
    fun testReactionPacketAndChips() {
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Сообщение, на которое реагируют (разговор ключуется peer-нодой 555)
        val dm = textPacket(from = 555u, to = 7u, id = 100u, channel = 0u, text = "privet")
        session.handleFromRadioBytes(dm)

        // Реакция: from=555, to=7, id=200, emoji "👍" (F0 9F 91 8D), reply_id=100, emoji_flag=1
        val reaction = reactionPacket(from = 555u, to = 7u, id = 200u, channel = 0u,
            emoji = "👍", replyID = 100u)
        session.handleFromRadioBytes(reaction)

        // Реакция НЕ попала в чат
        assertEquals(1, session.conversation(555u).size)

        // Чипы агрегируются (convKey — по peer-ноде 555)
        val chips = session.reactionChips("node:555", 100u)
        assertEquals(1, chips.size)
        assertEquals("👍", chips[0].emoji)
        assertEquals(1, chips[0].count)
        assertTrue(!chips[0].mine) // чужая реакция
    }

    @Test
    fun testSendTextRoundTripViaJni() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Канал для DM: нет каналов → sendChannelIndex = 0
        sent.clear()
        session.sendText(1234u, "hello")
        assertEquals(1, sent.size)

        // ToRadio → FromRadio → JNI decode → проверка полей
        val fromRadio = wrapToRadioAsFromRadio(sent[0])
        val json = MeshCBridge.nativeDecodeFromRadio(fromRadio)
        assertNotNull("закодированный пакет должен декодироваться", json)
        val event = MeshEventParser.parse(json!!)
        assertTrue(event is MeshEvent.MeshPacketEvent)
        val pkt = event as MeshEvent.MeshPacketEvent
        assertEquals(1234u, pkt.to)
        assertEquals(0u, pkt.from) // from не пишется (local admin/from==0 implicit)ете
        assertEquals(1u, pkt.portnum)
        assertEquals("hello", pkt.payload.toString(Charsets.UTF_8))
        assertEquals(0u, pkt.emojiFlag)

        // Состояние сессии: сообщение со статусом Sending
        val msgs = session.conversation(1234u)
        assertEquals(1, msgs.size)
        assertEquals("hello", msgs[0].text)
        assertEquals(MessageStatus.Sending, msgs[0].status)

        // Routing ACK для этого пакета → Delivered
        val packetID = msgs[0].packetID
        val ack = routingPacket(requestID = packetID, errorReason = null)
        session.handleFromRadioBytes(ack)
        assertEquals(MessageStatus.Delivered, session.conversation(1234u)[0].status)
    }

    @Test
    fun testRoutingNakRemoteNoChannel() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.sendText(1234u, "hello")
        val packetID = session.conversation(1234u)[0].packetID

        // Удалённый NAK NO_CHANNEL (6) от ноды-получателя
        val nak = routingPacket(requestID = packetID, errorReason = 6, from = 1234u)
        session.handleFromRadioBytes(nak)
        val msg = session.conversation(1234u)[0]
        assertEquals(MessageStatus.Failed, msg.status)
    }

    @Test
    fun testAdminAckFlow() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.setChannel(index = 3, name = "Test", psk = byteArrayOf(0x01), role = ChannelRole.Secondary)
        assertEquals(1, sent.size)

        // Закодированный admin-пакет: обёртка → decode → admin-событие
        val fromRadio = wrapToRadioAsFromRadio(sent[0])
        val event = MeshEventParser.parse(MeshCBridge.nativeDecodeFromRadio(fromRadio)!!)
        assertTrue(event is MeshEvent.MeshPacketEvent)
        val pkt = event as MeshEvent.MeshPacketEvent
        assertEquals(6u, pkt.portnum) // ADMIN_APP
        assertTrue(pkt.isAdminResponse)

        // adminRequests[packetID] внутренен (id случайный); проверяем,
        // что кодирование прошло и статус-машина жива (ACK-поток покрыт
        // тестом тестом testSendTextRoundTripViaJni для pendingAcks)
        assertEquals("Сохраняю настройки на рации…", session.statusText)
    }

    // ---- Быстрые сообщения (CannedMessageModule; порт Epic 2.2 macOS) ----

    @Test
    fun testCannedMessagesGetRequest() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.refreshCannedMessages()
        assertEquals(1, sent.size)

        val pkt = decodeSentPacket()
        assertEquals(6u, pkt.portnum) // ADMIN_APP
        assertTrue(pkt.isAdminResponse)
        // Golden: AdminMessage{get_canned_message_module_messages_request=10: true}
        // tag (10<<3)|0 = 80 → варинт 0x50 (80 < 128 — один байт); значение 1
        assertArrayEquals(byteArrayOf(0x50, 0x01), pkt.payload)
        assertTrue(session.cannedMessagesBusy)
    }

    @Test
    fun testCannedMessagesResponseUpdatesList() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.refreshCannedMessages()
        val req = decodeSentPacket()

        // Ответ рации: ADMIN_APP{AdminMessage{11: "Помогите|Ок|Извините"}}
        session.handleFromRadioBytes(cannedResponsePacket("Помогите|Ок|Извините", req.id))
        assertEquals(listOf("Помогите", "Ок", "Извините"), session.cannedMessages)
        assertFalse(session.cannedMessagesBusy)

        // Строка без разделителя — одно сообщение
        session.handleFromRadioBytes(cannedResponsePacket("Одно сообщение", req.id))
        assertEquals(listOf("Одно сообщение"), session.cannedMessages)

        // Пустая строка (поле 11 передано, len=0) — список пуст
        session.handleFromRadioBytes(cannedResponsePacket("", req.id))
        assertEquals(emptyList<String>(), session.cannedMessages)
        assertFalse(session.cannedMessagesBusy)
    }

    @Test
    fun testCannedMessagesSetAck() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.setCannedMessages(listOf("X", "Y"))
        assertEquals(1, sent.size)

        val pkt = decodeSentPacket()
        assertEquals(6u, pkt.portnum) // ADMIN_APP
        assertTrue(pkt.isAdminResponse)
        // Golden: AdminMessage{set_canned_message_module_messages=36: "X|Y"}
        // tag (36<<3)|2 = 290 → варинт A2 02; len 03; "X|Y"
        assertArrayEquals(
            byteArrayOf(0xA2.toByte(), 0x02, 0x03, 'X'.code.toByte(), '|'.code.toByte(), 'Y'.code.toByte()),
            pkt.payload,
        )
        assertTrue(session.cannedMessagesBusy)

        // ACK по request_id — свой статус (не «Канал сохранён»)
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertFalse(session.cannedMessagesBusy)
        assertEquals("Быстрые сообщения сохранены", session.statusText)
    }

    @Test
    fun testCannedMessagesSetRejectsOverlong() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()

        // 201 байт: прошивка хранит char[201] (200 байт + NUL) — переполнение
        // обрезается strncpy без NUL (UB прошивки) и рвёт UTF-8 посередине.
        // Сессия отклоняет переполнение, не отправляя пакет (ревью P1.2).
        session.setCannedMessages(listOf("x".repeat(201)))
        assertEquals(0, sent.size)
        assertTrue(session.lastError?.contains("200 байт") == true)
        assertFalse(session.cannedMessagesBusy)

        // Ровно 200 байт — граница проходит (пакет уходит на рацию)
        session.setCannedMessages(listOf("x".repeat(200)))
        assertEquals(1, sent.size)
        assertTrue(session.cannedMessagesBusy)
    }

    @Test
    fun testAdminResponseFromOtherNodeIgnored() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.refreshCannedMessages()
        val req = decodeSentPacket()

        // Легитимный ответ нашей рации (from == myNodeNum) — кэш обновлён
        session.handleFromRadioBytes(cannedResponsePacket("Своя", req.id))
        assertEquals(listOf("Своя"), session.cannedMessages)

        // Admin-пакет «другой ноды» mesh (from != myNodeNum) игнорируется:
        // admin-payload-ответы применяются только от своей рации — защита
        // от отравления кэша, который потом уехал бы copy-modify-send
        // на рацию (ревью P1.3)
        session.handleFromRadioBytes(cannedResponsePacket("Отравленный", req.id, from = 999u))
        assertEquals(listOf("Своя"), session.cannedMessages)
    }

    @Test
    fun testCannedMessagesSetNak() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.setCannedMessages(listOf("X"))
        val pkt = decodeSentPacket()

        // NAK (NO_CHANNEL) — ошибка в lastError, busy снят
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = 6))
        assertFalse(session.cannedMessagesBusy)
        assertTrue(session.lastError?.contains("отклонила быстрые сообщения") == true)
    }

    @Test
    fun testCannedMessagesSetEmptyEncodesExplicitField() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.setCannedMessages(emptyList())
        assertEquals(1, sent.size)

        val pkt = decodeSentPacket()
        // Пустая строка кодируется явно: tag(36,LEN) + len=0 — протокольно
        // корректная передача «пустого списка». ВНИМАНИЕ (ревью P1.1):
        // прошивка v2.8.x на пустую строку — no-op (список НЕ очищается,
        // но ACK возвращается); UI очистку не обещает, кнопка при пустом
        // черновике неактивна.
        assertArrayEquals(
            byteArrayOf(0xA2.toByte(), 0x02, 0x00),
            pkt.payload,
        )
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertFalse(session.cannedMessagesBusy)
    }

    // ---- Таймауты set-операций (P3-хвост ревью 06) ----
    // У set_canned/set_module_config не было таймаута — при потере ACK busy
    // повисал бы навсегда. Теперь 10 с (симметрично таймауту get): статус
    // «нет подтверждения сохранения» (рация могла применить set — это не
    // «рация не ответила»); ACK отменяет таймаут. Локальные сессии с
    // ManualScheduler (паттерн testAckTimeoutMarksFailed).

    @Test
    fun testCannedSetTimeoutReleasesBusy() {
        val sched = ManualScheduler()
        val localSent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { localSent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val mark = sched.mark()
        session.setCannedMessages(listOf("X"))
        assertTrue(session.cannedMessagesBusy)
        // ACK не пришёл → таймаут снимает busy, статус — «нет подтверждения»
        sched.fireNewerThan(mark)
        assertFalse(session.cannedMessagesBusy)
        assertTrue("Статус таймаута: ${session.statusText}",
            session.statusText.contains("нет подтверждения сохранения"))
        // busy снят — новый get проходит гейт (busy не завис)
        localSent.clear()
        session.refreshCannedMessages()
        assertEquals(1, localSent.size)
    }

    @Test
    fun testCannedSetAckCancelsTimeout() {
        val sched = ManualScheduler()
        val localSent = mutableListOf<ByteArray>()
        val session = MeshSession(
            transport = MeshSession.Transport { localSent.add(it) },
            store = null,
            scheduler = sched,
            rateClock = { 0L },
        )
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        localSent.clear() // connect+my_info шлют config-запрос — не в выборке
        val mark = sched.mark()
        session.setCannedMessages(listOf("X"))
        val pkt = decodePacket(localSent[0])
        // ACK по request_id — штатный статус; таймаут отменён: поздний фаер
        // его не перетирает
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertFalse(session.cannedMessagesBusy)
        assertEquals("Быстрые сообщения сохранены", session.statusText)
        sched.fireNewerThan(mark)
        assertEquals("Быстрые сообщения сохранены", session.statusText)
    }

    @Test
    fun testSessionPreloadedArchiveSkipsStoreLoad() {
        // Async-старт сервиса (ROADMAP техдолг: «load() при старте вне
        // main-потока»): стор загружен в потоке mesh-startup, снимок передан
        // сессии — init сессии не делает I/O. Состояние взято из снимка, а
        // не из стора (стор здесь ПУСТ: при вызове load() чат был бы пуст)
        val file = File.createTempFile("preloaded-archive", ".json")
        file.deleteOnExit()
        val store = jdbcChatStore(file)
        val archive = ChatStore.Archive()
        archive.direct[1234u] = mutableListOf(
            ChatMessage(packetID = 7u, fromNode = 555u, text = "из снимка",
                        isIncoming = true),
        )
        val session = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            preloadedArchive = archive,
        )
        val msgs = session.conversation(1234u)
        assertEquals(1, msgs.size)
        assertEquals("из снимка", msgs[0].text)
    }

    @Test
    fun testIncomingMessageHook() {
        // Хук входящих сообщений (уведомления foreground-сервиса, этап 5)
        session.handleFromRadioBytes(myInfoPacket(7u))
        val received = mutableListOf<Pair<ChatMessage, String>>()
        session.onIncomingMessage = { msg, convKey -> received.add(msg to convKey) }

        // Личное сообщение от 555 → хук сconvKey node:555
        session.handleFromRadioBytes(textPacket(from = 555u, to = 7u, id = 100u, channel = 0u, text = "hi"))
        // Broadcast в канал 2 → хук с convKey chan:2
        session.handleFromRadioBytes(textPacket(from = 556u, to = 0xFFFFFFFFu, id = 101u, channel = 2u, text = "chan"))
        // Реакция → хук НЕ срабатывает (это не сообщение чата)
        session.handleFromRadioBytes(reactionPacket(from = 555u, to = 7u, id = 200u, channel = 0u, emoji = "\ud83d\udc4d", replyID = 100u))

        assertEquals(2, received.size)
        assertEquals("node:555", received[0].second)
        assertEquals("chan:2", received[1].second)
        assertEquals("hi", received[0].first.text)
        assertEquals("chan", received[1].first.text)
    }

    // ---- Непрочитанные (порт этапа A macOS) ----

    @Test
    fun testUnreadCounter() {
        session.handleFromRadioBytes(myInfoPacket(7u))

        // Личные сообщения при закрытом разговоре — копятся
        session.handleFromRadioBytes(textPacket(from = 555u, to = 7u, id = 100u, channel = 0u, text = "hi"))
        assertEquals(1, session.unreadCount("node:555"))
        session.handleFromRadioBytes(textPacket(from = 555u, to = 7u, id = 101u, channel = 0u, text = "hi2"))
        assertEquals(2, session.unreadCount("node:555"))

        // Открыли разговор — счётчик сброшен
        session.markConversationRead("node:555")
        assertEquals(0, session.unreadCount("node:555"))

        // Активный разговор — новые сообщения не считаются
        session.setActiveConversation("node:555")
        session.handleFromRadioBytes(textPacket(from = 555u, to = 7u, id = 102u, channel = 0u, text = "hi3"))
        assertEquals(0, session.unreadCount("node:555"))

        // Broadcast в закрытый канал — ключ chan:
        session.handleFromRadioBytes(textPacket(from = 556u, to = 0xFFFFFFFFu, id = 103u, channel = 2u, text = "chan"))
        assertEquals(1, session.unreadCount("chan:2"))

        // Реакция не считается непрочитанным
        session.handleFromRadioBytes(reactionPacket(from = 555u, to = 7u, id = 104u, channel = 0u,
            emoji = "👍", replyID = 100u))
        assertEquals(0, session.unreadCount("node:555"))
    }

    @Test
    fun testUnreadAndNodePrefsPersistence() {
        val storeFile = File.createTempFile("meshclient-chats-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val sessionWithStore = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        sessionWithStore.handleConnectionChanged(true)
        sessionWithStore.handleFromRadioBytes(myInfoPacket(7u))
        sessionWithStore.handleFromRadioBytes(textPacket(from = 555u, to = 7u, id = 100u, channel = 0u, text = "hi"))
        sessionWithStore.toggleFavorite(999u)
        sessionWithStore.toggleMuted(888u)
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()

        // Новая сессия на том же файле — непрочитанные и настройки восстановлены
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertEquals(1, session2.unreadCount("node:555"))
        assertTrue(session2.isFavorite(999u))
        assertTrue(session2.isMuted(888u))
    }

    // ---- Управление нодами (порт этапа B macOS) ----

    @Test
    fun testNodeOpEncodeAndAck() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.toggleFavorite(999u)

        val pkt = decodeSentPacket()
        assertEquals(6u, pkt.portnum) // ADMIN_APP
        assertTrue(pkt.isAdminResponse)
        // Golden: AdminMessage{set_favorite_node=39: 999}
        // tag (39<<3)|0 = 312 → varint B8 02; 999 → varint E7 07
        assertArrayEquals(
            byteArrayOf(0xB8.toByte(), 0x02, 0xE7.toByte(), 0x07),
            pkt.payload,
        )

        assertTrue(session.isFavorite(999u)) // оптимистично
        // ACK — состояние подтверждено
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertTrue(session.isFavorite(999u))
    }

    @Test
    fun testNodeOpNakRollback() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        sent.clear()
        session.toggleIgnored(999u)
        assertTrue(session.isIgnored(999u)) // оптимистично

        val pkt = decodeSentPacket()
        // NAK (NO_ROUTE) — откат оптимистичного состояния
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = 1))
        assertFalse(session.isIgnored(999u))
    }

    @Test
    fun testMuteToggle() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))

        sent.clear()
        session.toggleMuted(999u)
        assertTrue(session.isMuted(999u)) // оптимистично: заглушено
        val pkt = decodeSentPacket()
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertTrue(session.isMuted(999u))

        // Второй toggle — снова не заглушено
        sent.clear()
        session.toggleMuted(999u)
        assertFalse(session.isMuted(999u))
        val pkt2 = decodeSentPacket()
        session.handleFromRadioBytes(routingPacket(requestID = pkt2.id, errorReason = null))
        assertFalse(session.isMuted(999u))
    }

    @Test
    fun testRemoveNodeAckWipesCacheAndHistory() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        // Нода 999: nodeinfo + история чата
        feedNodeInfo(num = 999u, latI = null, lonI = null, alt = null,
            hopsAway = null, battery = null, hwModel = null, role = null, longName = "doomed")
        session.handleFromRadioBytes(textPacket(from = 999u, to = 7u, id = 100u, channel = 0u, text = "hi"))
        assertNotNull(session.node(999u))
        assertEquals(1, session.conversation(999u).size)

        sent.clear()
        session.removeNode(999u)
        val pkt = decodeSentPacket()
        // ACK — кэш ноды и история чата стёрты
        session.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertNull(session.node(999u))
        assertTrue(session.conversation(999u).isEmpty())
    }

    @Test
    fun testRemoveNodeAckWipesHistoryPersisted() {
        // 0.16.0 §1: ACK-путь Remove стирает строки чата явно (инкрементальная
        // запись: полная замена больше не сотрёт их) — история удалённой ноды
        // не возвращается из БД при следующем load() (документация removeNode;
        // порт macOS commitNodeOpOnAck)
        val storeFile = File.createTempFile("meshclient-removenode-test", ".json")
        storeFile.deleteOnExit()
        val store = jdbcChatStore(storeFile)
        val sent2 = mutableListOf<ByteArray>()
        val session1 = MeshSession(
            transport = MeshSession.Transport { sent2.add(it) },
            store = store,
            scheduler = noOpScheduler,
        )
        session1.handleConnectionChanged(true)
        session1.handleFromRadioBytes(myInfoPacket(7u))
        feedNodeInfo(num = 999u, latI = null, lonI = null, alt = null,
            hopsAway = null, battery = null, hwModel = null, role = null, longName = "doomed")
        session1.handleFromRadioBytes(textPacket(from = 999u, to = 7u, id = 100u, channel = 0u, text = "hi"))
        assertEquals(1, session1.conversation(999u).size)
        // Дебаунс-запись (scheduleSave): flush перед операцией — история в БД
        store.flushPending()
        assertEquals(1, store.allMessages("node:999").size)

        sent2.clear() // до операции были отправки (паритет с sent.clear() в тесте выше)
        session1.removeNode(999u)
        assertEquals("ожидался один отправленный пакет", 1, sent2.size)
        // ACK — кэш ноды + история чата стёрты (строки явно, 0.16.0 §1)
        val pkt = decodePacket(sent2[0])
        session1.handleFromRadioBytes(routingPacket(requestID = pkt.id, errorReason = null))
        assertNull(session1.node(999u))
        assertTrue(session1.conversation(999u).isEmpty())
        // Дебаунс-запись (scheduleSave): flush перед «рестартом»
        store.flushPending()

        // Ещё один «рестарт» — история и нода удалённой ноды не вернулись
        assertTrue("removeNode: история не возвращается из БД",
                   store.allMessages("node:999").isEmpty())
        val session2 = MeshSession(
            transport = MeshSession.Transport { },
            store = store,
            scheduler = noOpScheduler,
        )
        assertTrue(session2.conversation(999u).isEmpty())
        assertNull(session2.node(999u))
    }

    @Test
    fun testFavoriteNodesFirstInSnapshot() {
        session.handleConnectionChanged(true)
        session.handleFromRadioBytes(myInfoPacket(7u))
        feedNodeInfo(num = 100u, latI = null, lonI = null, alt = null,
            hopsAway = null, battery = null, hwModel = null, role = null, longName = "aaa")
        feedNodeInfo(num = 200u, latI = null, lonI = null, alt = null,
            hopsAway = null, battery = null, hwModel = null, role = null, longName = "bbb")
        session.toggleFavorite(200u)

        val snapshot = session.nodesSnapshot()
        assertEquals(2, snapshot.size)
        // Избранная 200 ("bbb") — первыми, несмотря на алфавит
        assertEquals(200u, snapshot[0].num)
    }

    // ---- Хелперы сборки пакетов ----

    /** Последний отправленный пакет: ToRadio → FromRadio → JNI decode → событие */
    private fun decodeSentPacket(): MeshEvent.MeshPacketEvent {
        assertEquals("ожидался один отправленный пакет", 1, sent.size)
        return decodePacket(sent[0])
    }

    /** Локальный вариант: декод пакета из произвольного списка отправок
        (тесты с локальной сессией — таймауты set-операций) */
    private fun decodePacket(toRadio: ByteArray): MeshEvent.MeshPacketEvent {
        val fromRadio = wrapToRadioAsFromRadio(toRadio)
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

    private fun feedNodeInfo(num: UInt, latI: Int?, lonI: Int?, alt: Int?,
                             hopsAway: Int?, battery: UInt?, hwModel: Int?, role: Int?,
                             longName: String) {
        val ni = WireWriter()
        ni.u32(1, num.toLong()) // NodeInfo.num
        if (latI != null || lonI != null || alt != null) {
            val pos = WireWriter()
            latI?.let { pos.fixed32Field(1, it.toUInt()) }  // latitude_i (sfixed32)
            lonI?.let { pos.fixed32Field(2, it.toUInt()) }  // longitude_i (sfixed32)
            alt?.let { pos.u32(3, it.toLong()) }            // altitude (varint)
            ni.bytes(3, pos.toByteArray()) // NodeInfo.position = 3
        }
        if (battery != null) {
            val metrics = WireWriter().apply { u32(1, battery.toLong()) }
            ni.bytes(6, metrics.toByteArray()) // NodeInfo.device_metrics = 6
        }
        hopsAway?.let { ni.i32(9, it) } // NodeInfo.hops_away = 9
        if (longName.isNotEmpty() || hwModel != null || role != null) {
            val user = WireWriter()
            if (longName.isNotEmpty()) user.bytes(2, longName.toByteArray())
            hwModel?.let { user.u32(5, it.toLong()) }
            role?.let { user.u32(7, it.toLong()) }
            ni.bytes(2, user.toByteArray()) // NodeInfo.user = 2
        }
        ni.fixed32Field(5, (System.currentTimeMillis() / 1000).toUInt()) // last_heard (fixed32)
        val fromRadio = WireWriter().apply { bytes(4, ni.toByteArray()) }.toByteArray()
        session.handleFromRadioBytes(fromRadio)
    }

    private fun textPacket(from: UInt, to: UInt, id: UInt, channel: UInt, text: String): ByteArray {
        val data = WireWriter().apply {
            u32(1, 1) // Data.portnum = TEXT_MESSAGE
            bytes(2, text.toByteArray()) // Data.payload
        }.toByteArray()
        // MeshPacket.from/to/id — fixed32; channel — varint
        val pktFixed = WireWriter()
        pktFixed.fixed32Field(1, from)  // from
        pktFixed.fixed32Field(2, to)    // to
        if (channel != 0u) pktFixed.u32(3, channel.toLong()) // channel
        pktFixed.fixed32Field(6, id)    // id
        pktFixed.bytes(4, data)         // decoded
        return WireWriter().apply { bytes(2, pktFixed.toByteArray()) }.toByteArray()
    }

    private fun reactionPacket(from: UInt, to: UInt, id: UInt, channel: UInt,
                               emoji: String, replyID: UInt): ByteArray {
        val data = WireWriter().apply {
            u32(1, 1)                      // portnum TEXT_MESSAGE
            bytes(2, emoji.toByteArray()) // payload = эмодзи
            fixed32Field(7, replyID)       // reply_id
            fixed32Field(8, 1u)            // Data.emoji = 1 (tapback)
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from)
        pkt.fixed32Field(2, to)
        if (channel != 0u) pkt.u32(3, channel.toLong())
        pkt.fixed32Field(6, id)
        pkt.bytes(4, data)
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** FromRadio{packet{decoded{portnum=67, payload=Telemetry}}} */
    private fun telemetryPacket(from: UInt, telemetry: ByteArray): ByteArray {
        val data = WireWriter().apply {
            u32(1, 67)             // Data.portnum = TELEMETRY_APP
            bytes(2, telemetry)    // Data.payload
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from)        // from
        pkt.fixed32Field(2, 0xFFFFFFFFu) // to broadcast
        pkt.u32(3, 0)                    // channel
        pkt.fixed32Field(6, 42u)         // id
        pkt.bytes(4, data)               // decoded
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    private fun routingPacket(requestID: UInt, errorReason: Int?, from: UInt = 0u,
                              rxSnr: Float? = null, rxRssi: Int? = null): ByteArray {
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
        // Метрики приёма MeshPacket (прошивка заполняет при приёме
        // «для отображения»): rx_snr=8 (fixed32 float), rx_rssi=12
        // (int32 varint — отрицательные как 64-битное знаковое расширение)
        rxSnr?.let { pkt.fixed32Field(8, it.toRawBits().toUInt()) }
        rxRssi?.let { pkt.u64(12, it.toULong()) }
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** FromRadio{packet{decoded{portnum=POSITION_APP, payload=Position,
        request_id}}} с метриками приёма — позиция-ответ на ping-запрос
        уровня приёма (хук Data.want_response) */
    private fun positionResponsePacket(requestID: UInt, from: UInt, latI: Int, lonI: Int,
                                       rxSnr: Float?, rxRssi: Int?): ByteArray {
        val pos = WireWriter()
        pos.fixed32Field(1, latI.toUInt()) // latitude_i (sfixed32)
        pos.fixed32Field(2, lonI.toUInt()) // longitude_i (sfixed32)
        val data = WireWriter().apply {
            u32(1, 3) // Data.portnum = POSITION_APP
            bytes(2, pos.toByteArray())
            fixed32Field(6, requestID) // Data.request_id
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from)
        pkt.fixed32Field(2, 7u) // to (наша нода)
        pkt.fixed32Field(6, 998u)
        pkt.bytes(4, data)
        rxSnr?.let { pkt.fixed32Field(8, it.toRawBits().toUInt()) }
        rxRssi?.let { pkt.u64(12, it.toULong()) }
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** FromRadio{packet{decoded{portnum=POSITION_APP, payload=Position,
        want_response=true}}} — входящий ping-запрос уровня приёма (другая
        нода пингует нас; позиция в пакете — позиция просящей стороны) */
    private fun incomingPingRequestPacket(from: UInt, to: UInt, latI: Int, lonI: Int): ByteArray {
        val pos = WireWriter()
        pos.fixed32Field(1, latI.toUInt()) // latitude_i (sfixed32)
        pos.fixed32Field(2, lonI.toUInt()) // longitude_i (sfixed32)
        val data = WireWriter().apply {
            u32(1, 3) // Data.portnum = POSITION_APP
            bytes(2, pos.toByteArray())
            u32(3, 1) // Data.want_response = true
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from)
        pkt.fixed32Field(2, to)
        pkt.fixed32Field(6, 997u)
        pkt.bytes(4, data)
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** FromRadio{packet{decoded{portnum=6, payload=AdminMessage{11: messages}}}}
        — ответ рации на get_canned-запрос (быстрые сообщения через '|') */
    private fun cannedResponsePacket(messages: String, id: UInt, from: UInt = 7u): ByteArray {
        val admin = WireWriter().apply { bytes(11, messages.toByteArray()) }.toByteArray()
        val data = WireWriter().apply {
            u32(1, 6) // Data.portnum = ADMIN_APP
            bytes(2, admin) // Data.payload
        }.toByteArray()
        val pkt = WireWriter()
        pkt.fixed32Field(1, from) // from (по умолчанию — наша нода)
        pkt.fixed32Field(6, id) // id
        pkt.bytes(4, data)      // decoded
        return WireWriter().apply { bytes(2, pkt.toByteArray()) }.toByteArray()
    }

    /** ToRadio{packet: MeshPacket} → FromRadio{packet: MeshPacket} */
    private fun wrapToRadioAsFromRadio(toRadio: ByteArray): ByteArray {
        // ToRadio.packet = field 1, wire LEN: tag 0x0A, varint length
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

    // ---- Минимальный wire-писатель (protobuf) ----

    private class WireWriter {
        private val out = ByteArrayOutputStream()

        fun u32(field: Int, value: Long) {
            writeVarInt(((field shl 3) or 0).toLong())
            writeVarInt(value)
        }

        fun u32(field: Int, value: Int) = u32(field, value.toLong())

        fun i32(field: Int, value: Int) = u32(field, value.toLong())

        /** varint беззнакового 64-битного значения (логический сдвиг):
            для отрицательных int32 (proto3 знаковое расширение в 64 бита,
            например rx_rssi=-85 → 10 байт). Каноническая форма: бит
            продолжения ставится, пока остались значащие биты выше
            младших семи (как в writeVarInt) — 11-байтовый varint
            C-декодер отклоняет (shift > 63) */
        fun u64(field: Int, value: ULong) {
            writeVarInt(((field shl 3) or 0).toLong())
            val mask7 = 0x7F.toULong()
            val zero = 0.toULong()
            var v = value
            while (v and mask7.inv() != zero) {
                out.write(((v and mask7) or 0x80.toULong()).toLong().toInt())
                v = v shr 7
            }
            out.write(v.toLong().toInt())
        }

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
