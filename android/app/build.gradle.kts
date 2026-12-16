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

android {
    namespace = "org.meshtastic.meshclient"
    compileSdk = 35

    defaultConfig {
        applicationId = "org.meshtastic.meshclient"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "0.4-stage4"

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

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    buildFeatures {
        compose = true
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
    description = "Host-JNI dylib для unit-тестов MeshC"
    onlyIf {
        System.getProperty("os.name").lowercase().contains("mac")
    }
    outputs.file(hostJniLib)
    doFirst { hostJniLib.get().asFile.parentFile.mkdirs() }
    val jniHome = System.getProperty("java.home")
    commandLine(
        "xcrun", "clang", "-dynamiclib", "-std=c11", "-O1",
        "-I${projectRoot.absolutePath}/Sources/MeshC/include",
        "-I$jniHome/include", "-I$jniHome/include/darwin",
        "${projectRoot.absolutePath}/Sources/MeshC/JNI/mesh_jni.c",
        "${projectRoot.absolutePath}/Sources/MeshC/src/mesh_proto.c",
        "${projectRoot.absolutePath}/Sources/MeshC/src/mesh_codec.c",
        "${projectRoot.absolutePath}/Sources/MeshC/src/mesh_varint_asm.S",
        "-o", hostJniLib.get().asFile.absolutePath,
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
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")
    implementation("androidx.activity:activity-compose:1.9.3")
    // Карта: OSM-тайлы без API-ключа (как «На карте» в macOS-версии)
    implementation("org.osmdroid:osmdroid-android:6.1.20")

    testImplementation("junit:junit:4.13.2")
    // org.json на JVM (на Android — встроенный, тот же API)
    testImplementation("org.json:json:20240303")
}
