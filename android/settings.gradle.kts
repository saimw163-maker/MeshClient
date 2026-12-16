pluginManagement {
    repositories {
        google()
        mavenCentral()
        // Резервное зеркало Maven Central: GitHub-раннеры периодически
        // получают 429 от repo.maven.apache.org (транзитивные зависимости)
        maven { url = uri("https://maven-central.storage-download.googleapis.com/maven2/") }
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
        maven { url = uri("https://maven-central.storage-download.googleapis.com/maven2/") }
    }
}
rootProject.name = "MeshClient"
include(":app")
