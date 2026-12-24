package org.meshtastic.meshc;

/**
 * JVM-зеркало Kotlin-API MeshCBridge (этап 3 Android-порта).
 *
 * Тот же FQN (org.meshtastic.meshc.MeshCBridge) и статические native-методы,
 * что и у Kotlin object — JNI-имена Java_org_meshtastic_meshc_MeshCBridge_*
 * совпадают. Содержит main() с хост-тестами: доказывает корректность
 * marshaling-слоя (byte[]/String ↔ C) до установки Android-устройства.
 *
 * Сборка/запуск: Scripts/run_ctests.sh (секция "JNI bridge: host test").
 */
public class MeshCBridge {

    static {
        System.load(System.getProperty("meshc.jni.lib", "/tmp/libmeshc_jni.dylib"));
    }

    // Зеркало MeshCBridge (частичное — то, что проверяем на хосте)
    static native byte[] nativeEncodeWantConfigId(int id);
    static native byte[] nativeEncodeTextMessage(int packetId, int to, int channel, byte[] text,
                                                 boolean wantAck, int hopLimit, int replyId,
                                                 int emojiFlag);
    static native byte[] nativeEncodeAdminSetOwner(int myNodeNum, int packetId,
                                                   String userId, String longName, String shortName);
    static native byte[] nativeEncodeAdminSetBluetooth(int myNodeNum, int packetId,
                                                       boolean enabled, int mode, int fixedPin);
    static native byte[] nativeEncodeAdminGetCannedMessages(int myNodeNum, int packetId);
    static native byte[] nativeEncodeAdminSetCannedMessages(int myNodeNum, int packetId,
                                                            String messages);
    static native byte[] nativeEncodeAdminGetModuleConfig(int myNodeNum, int packetId,
                                                          int moduleType);
    static native byte[] nativeEncodeAdminSetNeighborInfo(int myNodeNum, int packetId,
                                                          boolean enabled, int updateInterval,
                                                          boolean transmitOverLora);
    static native byte[] nativeEncodeAdminSetStoreForward(int myNodeNum, int packetId,
                                                          boolean enabled, boolean heartbeat,
                                                          int records, int historyReturnMax,
                                                          int historyReturnWindow, boolean isServer);
    static native byte[] nativeEncodeAdminSetPositionConfig(int myNodeNum, int packetId,
                                                            int positionBroadcastSecs,
                                                            boolean positionBroadcastSmartEnabled,
                                                            boolean fixedPosition, boolean gpsEnabled,
                                                            int gpsUpdateInterval, int gpsAttemptTime,
                                                            int positionFlags, int rxGpio, int txGpio,
                                                            int broadcastSmartMinimumDistance,
                                                            int broadcastSmartMinimumIntervalSecs,
                                                            int gpsEnGpio, int gpsMode);
    static native byte[] nativeEncodeAdminGetPositionConfig(int myNodeNum, int packetId);
    // 17 аргументов — наиболее вероятные ошибки маршаллинга (ревью B7/G6);
    // подписи сверены с mesh_jni.c и Kotlin-эталоном MeshCBridge.kt.
    static native byte[] nativeEncodeAdminSetTelemetry(int myNodeNum, int packetId,
                                                       int deviceUpdateInterval,
                                                       int environmentUpdateInterval,
                                                       boolean environmentMeasurementEnabled,
                                                       boolean environmentScreenEnabled,
                                                       boolean environmentDisplayFahrenheit,
                                                       boolean airQualityEnabled,
                                                       int airQualityInterval,
                                                       boolean powerMeasurementEnabled,
                                                       int powerUpdateInterval,
                                                       boolean powerScreenEnabled,
                                                       boolean healthMeasurementEnabled,
                                                       int healthUpdateInterval,
                                                       boolean healthScreenEnabled,
                                                       boolean deviceTelemetryEnabled,
                                                       boolean airQualityScreenEnabled);
    static native byte[] nativeEncodeAdminSetExternalNotification(int myNodeNum, int packetId,
                                                                  boolean enabled, int outputMs,
                                                                  int output, boolean active,
                                                                  boolean alertMessage,
                                                                  boolean alertBell,
                                                                  boolean usePwm,
                                                                  int outputVibra,
                                                                  int outputBuzzer,
                                                                  boolean alertMessageVibra,
                                                                  boolean alertMessageBuzzer,
                                                                  boolean alertBellVibra,
                                                                  boolean alertBellBuzzer,
                                                                  int nagTimeout,
                                                                  boolean useI2sAsBuzzer);
    static native String nativeDecodeFromRadio(byte[] bytes);

    static int checks = 0;
    static int failures = 0;

    static void check(boolean cond, String name) {
        checks++;
        if (!cond) {
            failures++;
            System.out.println("  x " + name);
        }
    }

    /** ToRadio{packet} → FromRadio{packet}: сменить обёртку field 1 → field 2. */
    static byte[] wrapAsFromRadio(byte[] toRadio) {
        // ToRadio.packet = field 1, wire LEN → tag 0x0A, затем varint длины
        if (toRadio.length < 2 || (toRadio[0] & 0xFF) != 0x0A) return null;
        int pktLen = toRadio[1] & 0xFF;
        if (toRadio.length < 2 + pktLen) return null;
        byte[] fr = new byte[2 + pktLen];
        fr[0] = 0x12;          // FromRadio.packet = field 2, wire LEN
        fr[1] = (byte) pktLen;
        System.arraycopy(toRadio, 2, fr, 2, pktLen);
        return fr;
    }

    public static void main(String[] args) {
        System.out.println("MeshCBridge: JNI-мост MeshC (host, JDK "
                + System.getProperty("java.version") + ")");

        // 1. Golden: want_config_id(12345) = [0x18, 0xB9, 0x60]
        byte[] wc = nativeEncodeWantConfigId(12345);
        check(wc != null && wc.length == 3
                        && (wc[0] & 0xFF) == 0x18 && (wc[1] & 0xFF) == 0xB9
                        && (wc[2] & 0xFF) == 0x60,
                "want_config_id golden");

        // 2. Text message: encode → обёртка → decode → JSON
        byte[] toRadio = nativeEncodeTextMessage(77, -1, 2, "hi".getBytes(),
                                                 true, 3, 0xABCD1234, 0);
        check(toRadio != null && toRadio.length > 0, "text message encoded");
        if (toRadio != null) {
            byte[] fr = wrapAsFromRadio(toRadio);
            check(fr != null, "text message: обёртка ToRadio→FromRadio");
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            check(json != null, "text message decoded via JNI");
            if (json != null) {
                check(json.contains("\"pkt_id\":77"), "json pkt_id");
                check(json.contains("\"pkt_to\":4294967295"), "json pkt_to broadcast");
                check(json.contains("\"pkt_portnum\":1"), "json portnum TEXT");
                check(json.contains("\"pkt_reply_id\":2882343476"), "json reply_id");
                check(json.contains("\"pkt_payload\":\"6869\""), "json payload hex 'hi'");
            }
        }

        // 3. Reaction: emojiFlag=1
        byte[] reactRadio = nativeEncodeTextMessage(88, 42, 1,
                new byte[] {(byte) 0xF0, (byte) 0x9F, (byte) 0x91, (byte) 0x8D},
                true, 3, 777, 1);
        check(reactRadio != null, "reaction encoded");
        if (reactRadio != null) {
            byte[] fr = wrapAsFromRadio(reactRadio);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            check(json != null && json.contains("\"pkt_emoji_flag\":1")
                            && json.contains("\"pkt_reply_id\":777"),
                    "reaction JSON: emoji flag + reply_id");
        }

        // 4. Captured moduleConfig → {"type":0}
        byte[] modCfg = {(byte) 0x4a, 0x02, 0x42, 0x00};
        check("{\"type\":0}".equals(nativeDecodeFromRadio(modCfg)),
                "captured moduleConfig → type 0");

        // 5. Captured my_info (pio_env) → JSON с полями
        byte[] myInfo = {(byte) 0x1a, 0x15, 0x08, (byte) 0x84, (byte) 0xbf, (byte) 0xa5,
                         (byte) 0xdd, 0x0b, 0x40, 0x0c, 0x58, (byte) 0xf8, (byte) 0xeb,
                         0x01, 0x6a, 0x05,
                         't', 'b', 'e', 'a', 'm', 'x', 'n'};
        String jsonMi = nativeDecodeFromRadio(myInfo);
        check(jsonMi != null
                        && jsonMi.contains("\"my_node_num\":3148439428")
                        && jsonMi.contains("\"reboot_count\":12"),
                "captured my_info JSON");

        // 6. Admin set_owner → encode → обёртка → decode → admin-событие
        byte[] ownerRadio = nativeEncodeAdminSetOwner(42, 101, "!a1b2c3d4", "Test Node", "TN");
        check(ownerRadio != null && ownerRadio.length > 0, "set_owner encoded");
        if (ownerRadio != null) {
            byte[] fr = wrapAsFromRadio(ownerRadio);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            check(json != null && json.contains("\"is_admin_response\":true")
                            && json.contains("\"pkt_portnum\":6")
                            && json.contains("\"pkt_id\":101"),
                    "set_owner admin JSON");
        }

        // 7. Bluetooth set_config → encode (smoke: непустые байты)
        byte[] btRadio = nativeEncodeAdminSetBluetooth(42, 102, true, 1, 123456);
        check(btRadio != null && btRadio.length > 0, "set_bluetooth encoded");

        // 8. Битый пакет → null (без падения)
        byte[] garbage = {(byte) 0xFF, (byte) 0xFF, (byte) 0xFF};
        check(nativeDecodeFromRadio(garbage) == null, "garbage → null");

        // 9. Быстрые сообщения: get-запрос → encode → обёртка → decode
        byte[] getCanned = nativeEncodeAdminGetCannedMessages(42, 103);
        check(getCanned != null && getCanned.length > 0, "get_canned encoded");
        if (getCanned != null) {
            byte[] fr = wrapAsFromRadio(getCanned);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            check(json != null && json.contains("\"is_admin_response\":true")
                            && json.contains("\"pkt_portnum\":6")
                            && json.contains("\"pkt_id\":103"),
                    "get_canned admin JSON");
        }

        // 10. set_canned: encode → обёртка → decode; payload содержит
        //     AdminMessage{36: "A|B"} (tag 36,LEN = A2 02, len 03, 'A|B')
        byte[] setCanned = nativeEncodeAdminSetCannedMessages(42, 104, "A|B");
        check(setCanned != null && setCanned.length > 0, "set_canned encoded");
        if (setCanned != null) {
            byte[] fr = wrapAsFromRadio(setCanned);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            check(json != null && json.contains("\"is_admin_response\":true")
                            && json.contains("a20203417c42"),
                    "set_canned admin JSON: payload AdminMessage{36: \"A|B\"}");
        }

        // 11. Декод ADMIN_APP-ответа AdminMessage{11: "A|B"} → JSON
        //     FromRadio{packet{from=7, decoded{portnum=6, payload}, id=42}}
        byte[] adminResp = {(byte) 0x12, 0x15,
                0x0D, 7, 0, 0, 0,                        // from (fixed32)
                0x22, 9, 0x08, 6, 0x12, 5, 0x5A, 3, 'A', '|', 'B', // decoded
                0x35, 0x2A, 0, 0, 0};                    // id (fixed32)
        String jsonCanned = nativeDecodeFromRadio(adminResp);
        check(jsonCanned != null && jsonCanned.contains("\"canned_messages\":\"A|B\""),
                "canned response JSON: ключ canned_messages");

        // 12. Конфигурации модулей: get-запрос → encode → payload
        //     AdminMessage{7: type} (golden: tag 0x38 + значение типа)
        byte[] getMc = nativeEncodeAdminGetModuleConfig(42, 105, 5 /* TELEMETRY */);
        check(getMc != null && getMc.length > 0, "get_module_config encoded");
        if (getMc != null) {
            byte[] fr = wrapAsFromRadio(getMc);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            // pkt_payload = байты AdminMessage: tag(7,VARINT)=0x38 + тип 5
            check(json != null && json.contains("\"is_admin_response\":true")
                            && json.contains("\"pkt_payload\":\"3805\""),
                    "get_module_config admin JSON: payload AdminMessage{7: 5}");
        }
        byte[] getMcNi = nativeEncodeAdminGetModuleConfig(42, 106, 9 /* NEIGHBORINFO */);
        check(getMcNi != null && getMcNi.length > 0, "get_module_config neighbor_info encoded");

        // 13. set neighbor_info: AdminMessage{35: ModuleConfig{10: {1: true, 2: 21600}}}
        byte[] setNi = nativeEncodeAdminSetNeighborInfo(42, 107, true, 21600, false);
        check(setNi != null && setNi.length > 0, "set_neighbor_info encoded");
        if (setNi != null) {
            byte[] fr = wrapAsFromRadio(setNi);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            // payload: 9a02 08 5206 0801 10e0a801 — tag(35,LEN) + len,
            // ModuleConfig{10: len 6}, enabled=true, update_interval=21600
            check(json != null && json.contains("9a02085206080110e0a801"),
                    "set_neighbor_info admin JSON: секция ModuleConfig{neighbor_info}");
        }

        // 14. set store_forward: enabled=true, records=100
        byte[] setSf = nativeEncodeAdminSetStoreForward(42, 108, true, false, 100, 0, 0, false);
        check(setSf != null && setSf.length > 0, "set_store_forward encoded");
        if (setSf != null) {
            byte[] fr = wrapAsFromRadio(setSf);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            // payload: 9a02 06 2204 0801 1864 — tag(35,LEN) + len,
            // ModuleConfig{4: len 4}, enabled=true, records=100
            check(json != null && json.contains("9a0206220408011864"),
                    "set_store_forward admin JSON: секция ModuleConfig{store_forward}");
        }

        // 15. set position_config: broadcast_secs=3600, smart=true
        byte[] setPos = nativeEncodeAdminSetPositionConfig(42, 109, 3600, true, false, false,
                0, 0, 0, 0, 0, 0, 0, 0, 0);
        check(setPos != null && setPos.length > 0, "set_position_config encoded");
        if (setPos != null) {
            byte[] fr = wrapAsFromRadio(setPos);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            // payload: 9202 07 1205 08 901c 1001 — tag(34,LEN) + len,
            // Config{position: len 5}, broadcast_secs=3600, smart=true
            check(json != null && json.contains("920207120508901c1001"),
                    "set_position_config admin JSON: секция Config{position}");
        }

        // 16. get position_config: AdminMessage{5: 1} (golden: 0x28 0x01)
        byte[] getPos = nativeEncodeAdminGetPositionConfig(42, 110);
        check(getPos != null && getPos.length > 0, "get_position_config encoded");
        if (getPos != null) {
            byte[] fr = wrapAsFromRadio(getPos);
            String json = fr != null ? nativeDecodeFromRadio(fr) : null;
            // pkt_payload = байты AdminMessage: tag(5,VARINT)=0x28 + POSITION_CONFIG=1
            check(json != null && json.contains("\"pkt_payload\":\"2801\""),
                    "get_position_config admin JSON: payload AdminMessage{5: 1}");
        }

        // 17. Декод ADMIN_APP-ответа AdminMessage{8: ModuleConfig{6: TelemetryConfig{1: 3600}}}
        //     → JSON с ключами mc_module / mc_tel_device_update_interval
        byte[] telBody = {0x08, (byte) 0x90, 0x1C};       // field 1 = 3600
        byte[] mcMsg = new byte[2 + telBody.length];
        mcMsg[0] = 0x32;                                   // ModuleConfig{telemetry = 6}
        mcMsg[1] = (byte) telBody.length;
        System.arraycopy(telBody, 0, mcMsg, 2, telBody.length);
        byte[] admMsg = new byte[2 + mcMsg.length];
        admMsg[0] = 0x42;                                   // AdminMessage{get_module_config_response = 8}
        admMsg[1] = (byte) mcMsg.length;
        System.arraycopy(mcMsg, 0, admMsg, 2, mcMsg.length);
        byte[] dataMsg = new byte[4 + admMsg.length];
        dataMsg[0] = 0x08; dataMsg[1] = 0x06;              // Data.portnum = ADMIN_APP
        dataMsg[2] = 0x12; dataMsg[3] = (byte) admMsg.length;
        System.arraycopy(admMsg, 0, dataMsg, 4, admMsg.length);
        byte[] pktMsg = new byte[7 + dataMsg.length];      // from(1+4) + tag/len(2)
        pktMsg[0] = 0x0D;                                  // MeshPacket.from (fixed32)
        pktMsg[1] = 7; pktMsg[2] = 0; pktMsg[3] = 0; pktMsg[4] = 0;
        pktMsg[5] = 0x22; pktMsg[6] = (byte) dataMsg.length;
        System.arraycopy(dataMsg, 0, pktMsg, 7, dataMsg.length);
        byte[] frResp = new byte[2 + pktMsg.length];
        frResp[0] = 0x12; frResp[1] = (byte) pktMsg.length; // FromRadio.packet
        System.arraycopy(pktMsg, 0, frResp, 2, pktMsg.length);
        String jsonMc = nativeDecodeFromRadio(frResp);
        check(jsonMc != null && jsonMc.contains("\"mc_module\":5")
                        && jsonMc.contains("\"mc_tel_device_update_interval\":3600"),
                "module_config response JSON: mc_module + mc_tel_device_update_interval");

        // 18. NODEINFO_APP-пакет (S3): User{id="!a1b2c3d4", long_name="hbb",
        //     hw_model=5} в payload → JSON с ключами nodeinfo_*
        //     FromRadio{packet{from=555, to=broadcast,
        //     decoded{portnum=4, payload=User}, id=22}}
        byte[] userMsg = {
                0x0A, 0x09, '!', 'a', '1', 'b', '2', 'c', '3', 'd', '4', // id (field 1)
                0x12, 0x03, 'h', 'b', 'b',                                // long_name (field 2)
                0x28, 0x05                                                 // hw_model=5 (field 5)
        };
        byte[] dataMsg2 = new byte[4 + userMsg.length];
        dataMsg2[0] = 0x08; dataMsg2[1] = 0x04;              // Data.portnum = NODEINFO_APP
        dataMsg2[2] = 0x12; dataMsg2[3] = (byte) userMsg.length;
        System.arraycopy(userMsg, 0, dataMsg2, 4, userMsg.length);
        byte[] pktMsg2 = new byte[17 + dataMsg2.length];     // from(5)+to(5)+decoded(2+..)+id(5)
        pktMsg2[0] = 0x0D;                                   // MeshPacket.from (fixed32)
        pktMsg2[1] = 0x2B; pktMsg2[2] = 0x02; pktMsg2[3] = 0; pktMsg2[4] = 0; // from=555
        pktMsg2[5] = 0x15;                                   // MeshPacket.to (fixed32)
        pktMsg2[6] = (byte) 0xFF; pktMsg2[7] = (byte) 0xFF;
        pktMsg2[8] = (byte) 0xFF; pktMsg2[9] = (byte) 0xFF;  // to=broadcast
        pktMsg2[10] = 0x22; pktMsg2[11] = (byte) dataMsg2.length;
        System.arraycopy(dataMsg2, 0, pktMsg2, 12, dataMsg2.length);
        pktMsg2[12 + dataMsg2.length] = 0x35;                // MeshPacket.id (fixed32)
        pktMsg2[13 + dataMsg2.length] = 22;
        pktMsg2[14 + dataMsg2.length] = 0; pktMsg2[15 + dataMsg2.length] = 0;
        byte[] frResp2 = new byte[2 + pktMsg2.length];
        frResp2[0] = 0x12; frResp2[1] = (byte) pktMsg2.length; // FromRadio.packet
        System.arraycopy(pktMsg2, 0, frResp2, 2, pktMsg2.length);
        String jsonNi = nativeDecodeFromRadio(frResp2);
        check(jsonNi != null && jsonNi.contains("\"pkt_portnum\":4")
                        && jsonNi.contains("\"nodeinfo_present\":true")
                        && jsonNi.contains("\"nodeinfo_user_id\":\"!a1b2c3d4\"")
                        && jsonNi.contains("\"nodeinfo_long_name\":\"hbb\"")
                        && jsonNi.contains("\"nodeinfo_hw_model\":5")
                        && jsonNi.contains("\"nodeinfo_short_name\":\"\"")
                        && !jsonNi.contains("\"nodeinfo_role\""),
                "nodeinfo packet JSON: ключи nodeinfo_* (S3)");

        // 19. LoRa ignore_incoming — PACKED-форма (находка P-S2): field 103,
        //     wire LEN, varint'ы [10,20,30] внутри LEN-блока → JSON-массив
        //     lora_ignore_incoming (декодер MeshC принимает packed — фикс P-S2).
        //     FromRadio{config=5: Config{lora=6: LoRaConfig{103 packed}}}
        //     tag(103,LEN)=(103<<3)|2=826 → varint [0xBA,0x06]; блок len=3.
        byte[] loraPacked = {
                (byte) 0x2A, 0x08,                          // FromRadio.config (field 5, LEN) len=8
                0x32, 0x06,                                 // Config.lora (field 6, LEN) len=6
                (byte) 0xBA, 0x06,                          // LoRaConfig.ignore_incoming (field 103, LEN)
                0x03,                                       // packed-блок len=3
                0x0A, 0x14, 0x1E                            // varint 10, 20, 30
        };
        String jsonLora = nativeDecodeFromRadio(loraPacked);
        check(jsonLora != null && jsonLora.contains("\"lora_ignore_incoming\":[10,20,30]"),
                "lora ignore_incoming packed JSON: массив [10,20,30] (P-S2)");

        // 20. NODEINFO-дамп (FromRadio.node_info field 4 → JSON type 2) —
        //     основной путь базы нод при подключении (B1/G6: событие не
        //     было протестировано вовсе). NodeInfo{num=12345,
        //     user{id="!a1b2c3d4", long="TestLong", short="TL", hw_model=5},
        //     snr=7.5, last_heard=1700000000,
        //     device_metrics{battery=87, voltage=4.1}, channel=2,
        //     via_mqtt=false, hops_away=3}.
        byte[] user20 = {
                0x0A, 0x09, '!', 'a', '1', 'b', '2', 'c', '3', 'd', '4', // id (field 1)
                0x12, 0x08, 'T', 'e', 's', 't', 'L', 'o', 'n', 'g',      // long_name (field 2)
                0x1A, 0x02, 'T', 'L',                                     // short_name (field 3)
                0x28, 0x05                                                // hw_model=5 (field 5)
        };
        byte[] devMet20 = {
                0x08, 0x57,                                              // battery_level=87 (field 1)
                0x15, 0x33, 0x33, (byte) 0x83, 0x40                      // voltage=4.1f (field 2, fixed32)
        };
        byte[] nodeInfo20 = new byte[3 + (2 + user20.length) + 5 + 5
                + (2 + devMet20.length) + 2 + 2 + 2];
        int p20 = 0;
        nodeInfo20[p20++] = 0x08; nodeInfo20[p20++] = (byte) 0xB9;
        nodeInfo20[p20++] = 0x60;                                        // num=12345 (field 1)
        nodeInfo20[p20++] = 0x12; nodeInfo20[p20++] = (byte) user20.length;
        System.arraycopy(user20, 0, nodeInfo20, p20, user20.length);
        p20 += user20.length;
        nodeInfo20[p20++] = 0x25; nodeInfo20[p20++] = 0x00; nodeInfo20[p20++] = 0x00;
        nodeInfo20[p20++] = (byte) 0xF0; nodeInfo20[p20++] = 0x40;       // snr=7.5 (fixed32)
        nodeInfo20[p20++] = 0x2D; nodeInfo20[p20++] = 0x00;
        nodeInfo20[p20++] = (byte) 0xF1; nodeInfo20[p20++] = 0x53;
        nodeInfo20[p20++] = 0x65;                                        // last_heard (fixed32)
        nodeInfo20[p20++] = 0x32; nodeInfo20[p20++] = (byte) devMet20.length;
        System.arraycopy(devMet20, 0, nodeInfo20, p20, devMet20.length);
        p20 += devMet20.length;
        nodeInfo20[p20++] = 0x38; nodeInfo20[p20++] = 0x02;              // channel=2 (field 7)
        nodeInfo20[p20++] = 0x40; nodeInfo20[p20++] = 0x00;              // via_mqtt=false (field 8)
        nodeInfo20[p20++] = 0x48; nodeInfo20[p20++] = 0x03;              // hops_away=3 (field 9)
        byte[] fr20 = new byte[2 + nodeInfo20.length];
        fr20[0] = 0x22; fr20[1] = (byte) nodeInfo20.length;              // FromRadio.node_info (field 4)
        System.arraycopy(nodeInfo20, 0, fr20, 2, nodeInfo20.length);
        String json20 = nativeDecodeFromRadio(fr20);
        check(json20 != null && json20.contains("\"type\":2")
                        && json20.contains("\"node_num\":12345")
                        && json20.contains("\"long_name\":\"TestLong\"")
                        && json20.contains("\"short_name\":\"TL\"")
                        && json20.contains("\"user_id\":\"!a1b2c3d4\"")
                        && json20.contains("\"channel\":2")
                        && json20.contains("\"snr\":7.50")
                        && json20.contains("\"last_heard\":1700000000")
                        && json20.contains("\"hops_away\":3")
                        && json20.contains("\"via_mqtt\":false")
                        && json20.contains("\"battery_level\":87")
                        && json20.contains("\"voltage\":4.100")
                        && json20.contains("\"hw_model\":5"),
                "node_info дамп JSON: type 2 + все поля (B1/G6)");

        // 21. Канальный дамп (FromRadio.channel field 10 → JSON type 3)
        //     (B1/G6). Channel{index=2, settings{psk=[AA,BB], name="TestChan"},
        //     role=3} — маппинг сверен с channel.proto: Channel{index=1,
        //     settings=2, role=3}, ChannelSettings{channelNum=1, psk=2, name=3}.
        byte[] settings21 = {
                0x12, 0x02, (byte) 0xAA, (byte) 0xBB,                    // psk (field 2)
                0x1A, 0x08, 'T', 'e', 's', 't', 'C', 'h', 'a', 'n'       // name (field 3)
        };
        byte[] channel21 = new byte[2 + (2 + settings21.length) + 2];
        channel21[0] = 0x08; channel21[1] = 0x02;                        // index=2 (field 1)
        channel21[2] = 0x12; channel21[3] = (byte) settings21.length;    // settings (field 2)
        System.arraycopy(settings21, 0, channel21, 4, settings21.length);
        channel21[4 + settings21.length] = 0x18;                         // role=3 (field 3)
        channel21[5 + settings21.length] = 0x03;
        byte[] fr21 = new byte[2 + channel21.length];
        fr21[0] = 0x52; fr21[1] = (byte) channel21.length;               // FromRadio.channel (field 10)
        System.arraycopy(channel21, 0, fr21, 2, channel21.length);
        String json21 = nativeDecodeFromRadio(fr21);
        check(json21 != null && json21.contains("\"type\":3")
                        && json21.contains("\"ch_index\":2")
                        && json21.contains("\"ch_role\":3")
                        && json21.contains("\"ch_name\":\"TestChan\"")
                        && json21.contains("\"ch_psk\":\"aabb\""),
                "channel JSON: type 3 + index/role/name/psk (B1/G6)");

        // 22. Конфиг-дамп (FromRadio.config field 5 → JSON type 5) (B1/G6):
        //     PositionConfig{broadcast_secs=3600, smart=true, fixed=true} +
        //     LoRaConfig{use_preset, preset=12, region=25, hop=7, tx_enabled,
        //     tx_power=17, ignore_incoming UNPACKED [10,20]} — varint-форма
        //     (packed-форму покрывает тест 19; декодер принимает обе).
        byte[] pos22 = {0x08, (byte) 0x90, 0x1C, 0x10, 0x01, 0x18, 0x01};
        byte[] lora22 = {
                0x08, 0x01,                       // use_preset=true (field 1)
                0x10, 0x0C,                       // modem_preset=12 (field 2)
                0x38, 0x19,                       // region=25 (field 7)
                0x40, 0x07,                       // hop_limit=7 (field 8)
                0x48, 0x01,                       // tx_enabled=true (field 9)
                0x50, 0x11,                       // tx_power=17 (field 10)
                (byte) 0xB8, 0x06, 0x0A,          // ignore_incoming=10 (field 103, unpacked)
                (byte) 0xB8, 0x06, 0x14           // ignore_incoming=20 (field 103, unpacked)
        };
        byte[] config22 = new byte[(2 + pos22.length) + (2 + lora22.length)];
        config22[0] = 0x12; config22[1] = (byte) pos22.length;           // Config.position (field 2)
        System.arraycopy(pos22, 0, config22, 2, pos22.length);
        config22[2 + pos22.length] = 0x32;
        config22[3 + pos22.length] = (byte) lora22.length;               // Config.lora (field 6)
        System.arraycopy(lora22, 0, config22, 4 + pos22.length, lora22.length);
        byte[] fr22 = new byte[2 + config22.length];
        fr22[0] = 0x2A; fr22[1] = (byte) config22.length;                // FromRadio.config (field 5)
        System.arraycopy(config22, 0, fr22, 2, config22.length);
        String json22 = nativeDecodeFromRadio(fr22);
        check(json22 != null && json22.contains("\"type\":5")
                        && json22.contains("\"pos_cfg_present\":true")
                        && json22.contains("\"pos_cfg_broadcast_secs\":3600")
                        && json22.contains("\"pos_cfg_smart_enabled\":true")
                        && json22.contains("\"pos_cfg_fixed_position\":true")
                        && json22.contains("\"position_fixed\":1")
                        && json22.contains("\"lora_use_preset\":true")
                        && json22.contains("\"lora_modem_preset\":12")
                        && json22.contains("\"lora_region\":25")
                        && json22.contains("\"lora_hop_limit\":7")
                        && json22.contains("\"lora_tx_enabled\":true")
                        && json22.contains("\"lora_tx_power\":17")
                        && json22.contains("\"lora_ignore_incoming\":[10,20]"),
                "config JSON: type 5 + position/lora-секции (B1/G6)");

        // 23. Metadata (FromRadio.metadata field 13 → JSON type 6):
        //     firmware_version (B1/G6).
        byte[] fw23 = "2.7.26.54e0d8d".getBytes();
        byte[] meta23 = new byte[2 + fw23.length];
        meta23[0] = 0x0A; meta23[1] = (byte) fw23.length;                // firmware_version (field 1)
        System.arraycopy(fw23, 0, meta23, 2, fw23.length);
        byte[] fr23 = new byte[2 + meta23.length];
        fr23[0] = 0x6A; fr23[1] = (byte) meta23.length;                  // FromRadio.metadata (field 13)
        System.arraycopy(meta23, 0, fr23, 2, meta23.length);
        String json23 = nativeDecodeFromRadio(fr23);
        check(json23 != null && json23.contains("\"type\":6")
                        && json23.contains("\"firmware_version\":\"2.7.26.54e0d8d\""),
                "metadata JSON: type 6 + firmware_version (B1/G6)");

        // 24. config_complete_id (FromRadio field 7 varint → JSON type 4)
        //     (B1/G6): конец дампа конфигурации.
        byte[] fr24 = {0x38, (byte) 0x86, (byte) 0xA4, 0x3C};            // 987654
        String json24 = nativeDecodeFromRadio(fr24);
        check(json24 != null && json24.contains("\"type\":4")
                        && json24.contains("\"config_complete_id\":987654"),
                "config_complete JSON: type 4 + id (B1/G6)");

        // 25. SetTelemetry через JNI (B7: 17 аргументов — маршаллинг
        //     наиболее вероятных ошибок; подписи ранее сверялись только
        //     вручную). Golden: AdminMessage{35: ModuleConfig{6:
        //     TelemetryConfig{...}}} — поля по возрастанию, false/zero
        //     опущены (proto3 omission): 08901c 10880e 1801 3001 388407
        //     5801 60901c 7001.
        byte[] tel25 = nativeEncodeAdminSetTelemetry(42, 201, 3600, 1800,
                true, false, false, true, 900, false, 0, false,
                true, 3600, false, true, false);
        check(tel25 != null && tel25.length > 0, "set_telemetry encoded");
        if (tel25 != null) {
            byte[] fr25 = wrapAsFromRadio(tel25);
            String json25 = fr25 != null ? nativeDecodeFromRadio(fr25) : null;
            check(json25 != null && json25.contains("\"is_admin_response\":true")
                            && json25.contains("9a0216321408901c10880e18013001388407580160901c7001"),
                    "set_telemetry admin JSON: golden TelemetryConfig (B7)");
        }

        // 26. SetExternalNotification через JNI (B7: 17 аргументов).
        //     Golden: AdminMessage{35: ModuleConfig{3: ExtNotif{...}}}:
        //     0801 10f403 1803 2001 2801 4001 4802 5001 6801 701e.
        byte[] ext26 = nativeEncodeAdminSetExternalNotification(42, 202, true, 500, 3,
                true, true, false, false, 1, 2, true, false, false, true, 30, false);
        check(ext26 != null && ext26.length > 0, "set_external_notification encoded");
        if (ext26 != null) {
            byte[] fr26 = wrapAsFromRadio(ext26);
            String json26 = fr26 != null ? nativeDecodeFromRadio(fr26) : null;
            check(json26 != null && json26.contains("\"is_admin_response\":true")
                            && json26.contains("9a02171a15080110f4031803200128014001480250016801701e"),
                    "set_external_notification admin JSON: golden ExtNotif (B7)");
        }

        System.out.println();
        System.out.println("Проверок выполнено: " + checks);
        if (failures == 0) {
            System.out.println("ВСЕ JNI-ТЕСТЫ ПРОЙДЕНЫ ✓");
            System.exit(0);
        }
        System.out.println("ПРОВАЛЕНО: " + failures);
        System.exit(1);
    }
}
