// Модуль приложения MeshClient (этап 4 Android-порта).
//
// JNI-мост: externalNativeBuild → Sources/MeshC/CMakeLists.txt (MESHCT_BUILD_JNI=ON):
// libmeshc.a + libmeshc_jni.so собираются NDK-тулчейном прямо из gradle.
// Unit-тесты: host-JNI dylib (задача buildHostJniLib) — тот же мост, что и
// в Scripts/run_ctests.sh; тесты гоняют реальный JNI-путь на JVM хоста.
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

val projectRoot = rootProject.projectDir.parentFile
val hostJniLib = layout.buildDirectory.file("host-jni/libmeshc_jni.dylib")
// Единый источник версии для macOS (Scripts/make_app.sh) и Android
val appVersion = file("${projectRoot.absolutePath}/VERSION").readText().trim()
// BUILD_NUMBER — единый счётчик сборок macOS (Info.plist CFBundleVersion)
// и Android (versionCode): релиз bump'ит оба файла вместе
val appBuildNumber = file("${projectRoot.absolutePath}/BUILD_NUMBER").readText().trim().toInt()

// Стабильная подпись релизных APK: ключ проекта (НЕ в репозитории — он
// публичный). Источники: env MESHTASTIC_KEYSTORE (путь к .p12/.jks) +
// MESHTASTIC_STORE_PASSWORD / MESHTASTIC_KEY_ALIAS / MESHTASTIC_KEY_PASSWORD
// (CI берёт их из секретов репозитория). Без ключа release-сборка
// подписывается debug-ключом — локальные dev-сборки не ломаются.
val releaseKeystorePath = System.getenv("MESHTASTIC_KEYSTORE")
val releaseStorePassword = System.getenv("MESHTASTIC_STORE_PASSWORD")
val releaseKeyAlias = System.getenv("MESHTASTIC_KEY_ALIAS")
val releaseKeyPassword = System.getenv("MESHTASTIC_KEY_PASSWORD")
val hasReleaseKeystore = releaseKeystorePath != null && releaseStorePassword != null
        && releaseKeyAlias != null && releaseKeyPassword != null

android {
    namespace = "org.meshtastic.meshclient"
    compileSdk = 35
    // Детерминизм: тот же NDK, что задокументирован в README (r27c) и в CI
    ndkVersion = "27.0.12077973"

    defaultConfig {
        applicationId = "org.meshtastic.meshclient"
        minSdk = 26
        targetSdk = 35
        versionCode = appBuildNumber
        versionName = appVersion

        ndk {
            //_asm-остров varint (mesh_varint_asm.S) — только ARM64
            abiFilters += listOf("arm64-v8a")
        }
        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DMESHCT_BUILD_JNI=ON",
                    "-DMESHCT_BUILD_TESTS=OFF",
                )
            }
        }
    }

    externalNativeBuild {
        cmake {
            // Ядро протокола — общий C-код macOS/Android (один источник истины)
            path = file("${projectRoot.absolutePath}/Sources/MeshC/CMakeLists.txt")
        }
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("projectRelease") {
                storeFile = file(releaseKeystorePath!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = false
            // Релизный APK подписывается стабильным ключом проекта —
            // обновления новых релизов ставятся поверх без удаления
            // (без ключа в окружении — fallback на debug-подпись)
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("projectRelease")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true  // BuildConfig.VERSION_NAME — версия в заголовке приложения
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }

    testOptions {
        // JVM-тесты: android.util.Log и прочие стабы возвращают default
        // вместо RuntimeException("not mocked")
        unitTests.isReturnDefaultValues = true
    }
}

// Host-JNI dylib для unit-тестов (macOS; clang + JDK-заголовки gradle-JVM)
val buildHostJniLib = tasks.register<Exec>("buildHostJniLib") {
    group = "verification"
    description = "Host-JNI shared library для unit-тестов MeshC (macOS/Linux)"
    outputs.file(hostJniLib)
    // Инпуты: исходники ядра + JNI-мост. Без них Exec-таск считает себя
    // up-to-date и НЕ пересобирает dylib после правок C-кода — новые
    // native-методы падают с UnsatisfiedLinkError в unit-тестах.
    inputs.files(
        fileTree("${projectRoot.absolutePath}/Sources/MeshC/src"),
        fileTree("${projectRoot.absolutePath}/Sources/MeshC/include"),
        fileTree("${projectRoot.absolutePath}/Sources/MeshCEmulator/src"),
        fileTree("${projectRoot.absolutePath}/Sources/MeshCEmulator/include"),
        file("${projectRoot.absolutePath}/Sources/MeshC/JNI/mesh_jni.c"),
    )
    doFirst { hostJniLib.get().asFile.parentFile.mkdirs() }
    val isMac = System.getProperty("os.name").lowercase().contains("mac")
    val jniHome = System.getProperty("java.home")
    val arch = System.getProperty("os.arch").lowercase()
    val asmSources = if (arch == "aarch64" || arch == "arm64") {
        listOf("${projectRoot.absolutePath}/Sources/MeshC/src/mesh_varint_asm.S")
    } else {
        // Не-ARM64 (x86_64): C-фолбэк meshc_varint_encode/decode из mesh_proto.c
        emptyList()
    }
    commandLine(
        (if (isMac) listOf("xcrun", "clang", "-dynamiclib")
         else listOf("cc", "-shared", "-fPIC")) +
        listOf(
            "-std=c11", "-O1",
            "-I${projectRoot.absolutePath}/Sources/MeshC/include",
            "-I${projectRoot.absolutePath}/Sources/MeshCEmulator/include",
            "-I$jniHome/include",
            "-I${if (isMac) "$jniHome/include/darwin" else "$jniHome/include/linux"}",
            "${projectRoot.absolutePath}/Sources/MeshC/JNI/mesh_jni.c",
            "${projectRoot.absolutePath}/Sources/MeshC/src/mesh_proto.c",
            "${projectRoot.absolutePath}/Sources/MeshC/src/mesh_codec.c",
            "${projectRoot.absolutePath}/Sources/MeshCEmulator/src/mesh_emul.c",
            "${projectRoot.absolutePath}/Sources/MeshCEmulator/src/emul_json.c",
            // libm: llround в deg_to_i (Linux-хост CI; на macOS — no-op стаб)
            "-lm",
        ) + asmSources +
        listOf("-o", hostJniLib.get().asFile.absolutePath)
    )
}

tasks.withType<Test>().configureEach {
    dependsOn(buildHostJniLib)
    systemProperty(
        "meshc.jni.lib",
        hostJniLib.get().asFile.absolutePath,
    )
    testLogging {
        events("passed", "failed", "skipped")
        showStandardStreams = true
    }
}

dependencies {
    // Compose (BOM 2024.12 — совместим с compileSdk 35 / AGP 8.9)
    implementation(platform("androidx.compose:compose-bom:2024.12.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    // Анимация Compose (animateColorAsState — сегментированные вкладки
    // карточки ноды; версия из compose-bom)
    implementation("androidx.compose.animation:animation")
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")
    implementation("androidx.activity:activity-compose:1.9.3")
    // Карта: OSM-тайлы без API-ключа (как «На карте» в macOS-версии)
    implementation("org.osmdroid:osmdroid-android:6.1.20")

    testImplementation("junit:junit:4.13.2")
    // org.json на JVM (на Android — встроенный, тот же API)
    testImplementation("org.json:json:20240303")
    // SQLite для JVM-юнит-тестов ChatStore (Тир 3 / A3): android.database.sqlite
    // в JVM-тестах заглушён — настоящий SQLite через sqlite-jdbc (JNI, в APK не
    // попадает: testImplementation). Прод-Android — framework SQLite (SqlBackend).
    testImplementation("org.xerial:sqlite-jdbc:3.47.1.0")
}
