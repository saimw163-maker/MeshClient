# MeshClient

[Русская версия](README.md) · [License: GPL-3.0](LICENSE) ·
[Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md)

Native **Meshtastic** client for macOS (Swift/SwiftUI/CoreBluetooth) and
Android (Kotlin/Compose), speaking the Meshtastic 2.x BLE protocol
(`ToRadio`/`FromRadio` protobufs) over Bluetooth LE. Both platforms share
one protocol core — a hand-written C11 codec with an ARM64 assembly varint
island (`Sources/MeshC/`), cross-validated against SwiftProtobuf and against
real-world firmware traffic dumps.

## Features

- BLE discovery and connection (Meshtastic API service), auto-reconnect
- Node database: names, positions, firmware version, "heard in the last
  hour" indicators; quick list filters (all / favorites / heard in the
  last hour) combined with text search
- On-demand node database refresh (button in the nodes list / nodes
  screen) — full node_info re-dump from the radio without reconnecting
- Traceroute: on-demand route discovery to a node across the mesh
  (TRACEROUTE_APP → RouteDiscovery), shown in the node info panel
- Geoposition as a chat message: the 📍 button in the chat input sends your
  current position as a POSITION_APP packet (protocol-native — other
  Meshtastic clients recognize it) after a confirmation dialog showing the
  coordinates to be sent; a "📍 lat, lon · alt m" bubble appears in the chat
  and tapping it opens the map centered on that point. Incoming positions:
  direct messages are shown in personal chats; channel broadcasts update the
  node's position on the map (shown as channel messages via a setting, off
  by default — like the official client); 5-minute dedup of auto-broadcasts
- Message and history management: delete a single message or clear the whole
  chat/channel history (local only — the Meshtastic protocol carries no
  deletions, so copies on other devices remain)
- Full telemetry (TELEMETRY_APP packets): device metrics (battery,
  voltage, channel/air utilization, uptime), environment metrics
  (temperature, humidity, pressure, gas resistance, IAQ) and power
  channels — shown in the device and node info panels on both platforms
- Direct chats with per-message delivery status (sent → delivered / routing
  error), reply quoting, emoji picker (~170 emojis, sent as plain UTF-8),
  native tapback reactions (Meshtastic format, ACK/NAK tracked)
- Group channel chats: broadcast send, per-channel routing, sender names,
  channel creation/editing (name, PSK base64/hex, role)
- Device settings: node name (`set_owner`), Bluetooth pairing mode and
  fixed PIN, fixed position, LoRa region/modem preset/hop limit — full
  copy-modify-send `set_config` sections
- Built-in map (MapKit on macOS, osmdroid on Android)
- Chat history persisted to local JSON; BLE error classification incl.
  the famous pairing error 133 with user guidance
- Android foreground service keeps the connection alive in background
  with incoming-message notifications

Channel encryption is performed by the radio firmware: the app passes
`decoded.payload` in clear and the firmware encrypts/decrypts under the
channel PSK — no local crypto needed. PSKs are never written to disk.

## Screenshots (Android)

**Node list** — search, "on air" indicators, unread badges,
favorite/ignored markers
![Node list](docs/screenshots/android-nodes.png)

**Chat with a node** — info panel with management buttons (favorite /
mute / ignore / remove), delivery statuses, tapback reactions
![Chat](docs/screenshots/android-chat.png)

**Node search** — by name, short name, ID, number, hardware model
![Search](docs/screenshots/android-search.png)

**Node actions** — long-press menu: favorite, mute, ignore, remove
![Node menu](docs/screenshots/android-node-menu.png)

**Message actions** — react, reply, copy, forward, system share
![Message menu](docs/screenshots/android-message-menu.png)

**Forwarding** — destination picker (node/channel) and editable text
![Forward](docs/screenshots/android-forward.png)

**Channels** — list with last-message previews and search
![Channels](docs/screenshots/android-channels.png)

**Node map** — 113 nodes with positions (osmdroid / OSM)
![Map](docs/screenshots/android-map.png)

**Settings** — radio connection and appearance (theme: system / light /
dark)
![Settings](docs/screenshots/android-settings.png)

## Build

### macOS (14+)

```bash
./Scripts/make_app.sh   # swift build + build/MeshClient.app bundle + ad-hoc signing
open build/MeshClient.app
```

Requires a Swift 6.x toolchain. The core (`MeshC`/`MeshClientCore`) and the
tests build with Command Line Tools alone; the SwiftUI app target additionally
requires Xcode — the `@State`/`@StateObject` macro plugin
(`libSwiftUIMacros.dylib`) ships only with it. `make_app.sh` wires Xcode's
plugin path automatically when present and fails fast with instructions
otherwise (CI builds the UI on `macos-latest`, where Xcode is available).
Without Xcode you can still run `swift build --target MeshClientCore`,
`swift run MeshCTests` and `./Scripts/run_ctests.sh`.

The `.app` bundle is needed for the macOS Bluetooth permission prompt (TCC).

### Android (8.0+, ARM64)

```bash
cd android
./gradlew :app:assembleDebug          # APK (~10 MB with libmeshc_jni.so)
./gradlew :app:testDebugUnitTest      # 26 unit-test scenarios
./gradlew :app:assembleRelease        # release APK, stable project key
                                      # (CI secrets; see CONTRIBUTING)
```

Requires JDK 17 and Android SDK/NDK (r27c pinned via `ndkVersion`).

## Tests

```bash
swift run MeshCTests        # golden vectors + fuzz asm-vs-ref + SwiftProtobuf cross-validation
./Scripts/run_ctests.sh     # pure-C tests (~800k checks) + Android ELF cross-build + JNI host tests
cmake -S Sources/MeshC -B build -DMESHCT_BUILD_TESTS=ON && cmake --build build && ctest --test-dir build   # any platform
```

On non-ARM64 hosts the assembly varint island is replaced by an equivalent
C fallback automatically (see `Sources/MeshC/CMakeLists.txt`).

## Protocol (short)

GATT service `6ba1b218-15a8-461f-9fa8-5dcae273eafd`:

| Characteristic | UUID | Direction |
|---|---|---|
| ToRadio   | `f75c76d2-129e-4dad-a1dd-7866124401e7` | write (withResponse), chunks ≤ MTU-3 |
| FromRadio | `2c55e69e-4993-11ed-b878-0242ac120002` (new) / `8ba2bcc2-…` (legacy) | read loop until empty |
| FromNum   | `ed9da18c-a800-4f66-a670-aa7547e34453` | notify — "packets available" signal |

After connecting: `ToRadio{want_config_id}` →
`FromRadio{my_info, node_info*, channel*, config_complete_id}`. Incoming
mesh packets arrive as `FromRadio.packet` with `decoded` filled in (the
firmware decrypts). ACK/NAK: `PortNum.ROUTING_APP`, `decoded.request_id`
correlates with the original packet id.

## Repository layout

```
Sources/
  MeshC/           # shared C11 protocol core + ARM64 asm varint + JNI bridge
  MeshtasticProto/ # generated protobufs (tests only; client uses MeshC)
  MeshClientCore/  # BLE transport, protocol session, models, chat store
  MeshClient/      # SwiftUI app
android/           # Kotlin/Compose app (shares MeshC via JNI/CMake)
Tests/             # C tests, Swift tests, JNI host tests
Scripts/           # build, test, tooling bootstrap
```

Proto sources and codegen tools are not vendored; fetch them once with
`./Scripts/fetch_tools.sh` (protoc, swift-protobuf, meshtastic/protobufs).

## Privacy

Chat history is stored as plain-text JSON on the device (same trust model
as any messenger on an unlocked phone). Channel PSKs live in memory only
and are never logged. See [SECURITY.md](SECURITY.md).

## License

GPL-3.0 — see [LICENSE](LICENSE), consistent with meshtastic/protobufs
and the Meshtastic firmware.

## Disclaimer

LoRa transmission is regulated in most countries: configure the correct
region/preset for your location. This project is not affiliated with the
Meshtastic project.
