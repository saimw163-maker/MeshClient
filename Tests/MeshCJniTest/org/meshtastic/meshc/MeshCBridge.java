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