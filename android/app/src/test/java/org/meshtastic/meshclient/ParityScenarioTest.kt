package org.meshtastic.meshclient

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assume
import org.junit.Before
import org.junit.Test
import org.meshtastic.meshc.MeshCBridge
import java.io.File

/**
 * Паритет-харнесс Android (волна 1: docs/analysis/09 §3.1.4) — зеркало
 * Tests/MeshCEmulatorTests (macOS): те же сценарии из Tests/Scenarios
 * проигрываются через JNI-конвейер (байты → meshc_emul → JNI → C →
 * MeshEventParser → MeshSession) и сверяются с теми же золотыми файлами
 * Tests/Scenarios/expected/<имя>.json.
 *
 * Контракт снапшота — Tests/Scenarios/README.md (зеркало
 * MeshSession.snapshotJson() ↔ MeshSession+Snapshot.swift).
 *
 * Раннер-цикл паритет 1:1 с macOS: emul_load → подключение → цикл
 * сходимости (события ↔ ToRadio) → actions → второй цикл → снапшот.
 *
 * Пропуск: JNI-библиотека не собрана (-Dmeshc.jni.lib — задача
 * buildHostJniLib) или нет сценариев/золотых файлов.
 */
class ParityScenarioTest {

    /** Ручной планировщик (зеркало ManualScheduler macOS-харнесса и
        SessionPipelineTest): задачи не фаерятся автоматически; fireAll()
        фаерит все накопленные таймауты (действие сценария fire_timeouts —
        ACK 60 с / canned 10 с / module 10 с; шов DelayScheduler, B8). */
    private class ManualScheduler : DelayScheduler {
        private class Task(val index: Int, val block: () -> Unit) { var cancelled = false }
        private val pending = mutableListOf<Task>()
        private var nextIndex = 0
        override fun schedule(delayMs: Long, block: () -> Unit): () -> Unit {
            val t = Task(nextIndex++, block)
            pending.add(t)
            return { t.cancelled = true; pending.remove(t) }
        }

        /** Фаерит все накопленные задачи; перепланированные внутри фаера
            задачи ждут следующего вызова. */
        fun fireAll() {
            val toRun = pending.filter { !it.cancelled }.toList()
            pending.removeAll(toRun)
            toRun.forEach { it.block() }
        }
    }

    @Before
    fun setUp() {
        val libPath = System.getProperty("meshc.jni.lib")
        Assume.assumeTrue(
            "JNI-библиотека не найдена (meshc.jni.lib)",
            libPath != null && File(libPath).exists(),
        )
        Class.forName("org.meshtastic.meshc.MeshCBridge")
    }

    @Test
    fun testScenarios() {
        val dir = File(System.getProperty("meshc.scenarios", "../../Tests/Scenarios"))
        val files = dir.listFiles { f -> f.isFile && f.extension == "json" }
            ?.sortedBy { it.name } ?: emptyList()
        Assume.assumeTrue("Нет сценариев в ${dir.path}", files.isNotEmpty())

        for (f in files) {
            val name = f.nameWithoutExtension
            val golden = File(f.parentFile, "expected/$name.json")
            Assume.assumeTrue("Нет золотого файла ${golden.path}", golden.exists())
            val snapshot = runScenario(f.readText())
            assertEquals(
                "Паритет-расхождение сценария $name (золотой — macOS)",
                golden.readText(), snapshot,
            )
        }
    }

    // ---- Прогон сценария (зеркало runScenario Swift) ----

    private fun runScenario(scenarioJson: String): String {
        val handle = MeshCBridge.nativeEmulLoad(scenarioJson)
        check(handle != 0L) { "meshc_emul_load вернул 0" }
        try {
            val sent = mutableListOf<ByteArray>()
            val sched = ManualScheduler()
            val session = MeshSession(
                transport = MeshSession.Transport { sent.add(it) },
                store = null,
                scheduler = sched,
                // Часы rate-limiterа фиксированы: сценарии шлют по одному
                // сообщению каждого portnum (окно прошивки не срабатывает)
                rateClock = { 0L },
            )

            // Подключение: сессия шлёт want_config_id
            session.handleConnectionChanged(true)

            drainLoop(session, sent, handle)

            // Действия (раннер-эквивалент UI-триггеров) → второй цикл
            val actions = JSONObject(scenarioJson).optJSONArray("actions") ?: JSONArray()
            for (i in 0 until actions.length()) {
                runAction(actions.getJSONObject(i), session, sched)
            }
            drainLoop(session, sent, handle)

            return session.snapshotJson()
        } finally {
            MeshCBridge.nativeEmulFree(handle)
        }
    }

    /** Цикл сходимости: события эмулятора ↔ накопленный ToRadio (паритет
        с drainLoop Swift). Ограничение итераций — защита от цикла. */
    private fun drainLoop(session: MeshSession, sent: MutableList<ByteArray>, handle: Long) {
        val buf = ByteArray(4096)
        var iterations = 0
        while (iterations < 200) {
            iterations++
            var progress = false

            // 1. Доставка событий эмулятора сессии
            while (true) {
                val kind = MeshCBridge.nativeEmulNextEvent(handle, buf)
                if (kind == MeshCBridge.EmulEvent.NONE) break
                when (kind) {
                    MeshCBridge.EmulEvent.BYTES -> {
                        val len = MeshCBridge.nativeEmulLastEventLen(handle).toInt()
                        check(len in 1..buf.size) { "длина события невалидна: $len" }
                        session.handleFromRadioBytes(buf.copyOfRange(0, len))
                        progress = true
                    }
                    MeshCBridge.EmulEvent.DISCONNECT -> {
                        session.handleConnectionChanged(false)
                        progress = true
                    }
                    MeshCBridge.EmulEvent.RECONNECT -> {
                        session.handleConnectionChanged(true)
                        progress = true
                    }
                }
            }

            // 2. Накопленный ToRadio сессии → эмулятору
            if (sent.isNotEmpty()) {
                val total = sent.sumOf { it.size }
                val all = ByteArray(total)
                var off = 0
                for (b in sent) {
                    b.copyInto(all, off)
                    off += b.size
                }
                sent.clear()
                check(MeshCBridge.nativeEmulFeedToRadio(handle, all)) {
                    "feed_to_radio вернул false"
                }
                progress = true
            }

            if (!progress) break
        }
    }

    /** Выполнение действия (зеркало runAction Swift; контракт — README). */
    private fun runAction(action: JSONObject, session: MeshSession, sched: ManualScheduler) {
        when (action.getString("type")) {
            "fire_timeouts" -> sched.fireAll()
            "disconnect" -> session.handleConnectionChanged(false)
            "reconnect" -> session.handleConnectionChanged(true)
            "send_text_node" -> session.sendText(
                nodeNum = action.getLong("node").toUInt(),
                text = action.getString("text"),
                replyToID = action.optLong("reply_id", 0L).toUInt().takeIf { it != 0u },
            )
            "send_text_channel" -> session.sendText(
                channelIndex = action.getInt("channel"),
                text = action.getString("text"),
                replyToID = action.optLong("reply_id", 0L).toUInt().takeIf { it != 0u },
            )
            "send_reaction_node" -> session.sendReaction(
                nodeNum = action.getLong("node").toUInt(),
                emoji = action.getString("emoji"),
                targetPacketID = action.getLong("target").toUInt(),
            )
            "send_reaction_channel" -> session.sendReaction(
                channelIndex = action.getInt("channel"),
                emoji = action.getString("emoji"),
                targetPacketID = action.getLong("target").toUInt(),
            )
            "refresh_canned" -> session.refreshCannedMessages()
            else -> error("Неизвестное действие: ${action.getString("type")}")
        }
    }
}
