// Корневой build.gradle — этап 4 Android-порта MeshClient.
// Плагины версий: AGP 8.9.0 + Gradle 8.13 + Kotlin 2.1.0 + JDK 17.
plugins {
    id("com.android.application") version "8.9.0" apply false
    id("org.jetbrains.kotlin.android") version "2.1.0" apply false
    // Compose compiler (Kotlin 2.x: отдельный плагин из Kotlin-дистрибутива)
    id("org.jetbrains.kotlin.plugin.compose") version "2.1.0" apply false
}
