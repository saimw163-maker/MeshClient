// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "MeshClient",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        // SwiftProtobuf нужен только таргету MeshtasticProto (кросс-валидация
        // в тестах MeshCTests; основной кодек — C-ядро MeshC).
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.43.0")
    ],
    targets: [
        // Сгенерированный код protobuf Meshtastic (third_party/meshtastic-protobufs)
        .target(
            name: "MeshtasticProto",
            dependencies: [
                .product(name: "SwiftProtobuf", package: "swift-protobuf")
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // BLE-транспорт + протокольная сессия + модель данных
        .target(
            name: "MeshClientCore",
            dependencies: ["MeshC"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // SQLite (ROADMAP 1.0.0 п.2: chats.json → SQLite): системная
            // libsqlite3 macOS — хранилище истории чатов ChatStore.
            linkerSettings: [.linkedLibrary("sqlite3")],
        ),
        // C-ядро протокола Meshtastic + ARM64 asm varint ("машинный" остров)
        .target(
            name: "MeshC",
            path: "Sources/MeshC",
            // JNI-мост (этап 3 Android-порта) — вне SPM: jni.h есть только
            // в NDK/JDK; собирается через Sources/MeshC/CMakeLists.txt
            exclude: ["JNI"],
            publicHeadersPath: "include"
        ),
        // Виртуальный radio-эмулятор (волна 1 системной рекомендации,
        // docs/analysis/09 §3.1.2): детерминированный генератор FromRadio
        // + петля ответов на ToRadio — пайплайн «сессия ↔ протокол» в CI
        // без живого радио (паритет macOS FakeTransport ↔ Android JNI).
        .target(
            name: "MeshCEmulator",
            dependencies: ["MeshC"],
            path: "Sources/MeshCEmulator",
            publicHeadersPath: "include",
            // libm: llround в deg_to_i (mesh_emul.c) — на Linux явная
            // линковка (на macOS libm часть libSystem)
            linkerSettings: [.linkedLibrary("m")]
        ),
        .executableTarget(
            name: "MeshCTests",
            dependencies: [
                "MeshC",
                "MeshClientCore", // GeoMath: расстояния/пеленги (юнит-тесты)
                "MeshtasticProto",
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            ],
            path: "Tests/MeshCTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // SwiftUI-приложение
        .executableTarget(
            name: "MeshClient",
            dependencies: ["MeshClientCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Паритет-харнесс (волна 1: docs/analysis/09 §3.1.4): сценарии
        // Tests/Scenarios → MeshSession.swift (FakeTransport) → снапшот vs
        // золотые файлы Tests/Scenarios/expected. Запуск:
        // swift run MeshCEmulatorTests [--update-golden]
        .executableTarget(
            name: "MeshCEmulatorTests",
            dependencies: ["MeshC", "MeshCEmulator", "MeshClientCore"],
            path: "Tests/MeshCEmulatorTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
