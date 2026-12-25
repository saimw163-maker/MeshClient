cmake_minimum_required(VERSION 3.22)
project(meshc LANGUAGES C ASM)

# Ядро протокола Meshtastic: чистый C11 + ARM64 asm (переносимо:
# macOS/iOS через SPM, Android через NDK, Linux — этой же конфигурацией).
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

# ARM64 asm-остров varint подключается только на ARM64-платформах
# (Apple Silicon, Android NDK arm64); на остальных архитектурах
# mesh_proto.c предоставляет C-фолбэк meshc_varint_encode/decode.
set(MESHC_SOURCES
    src/mesh_proto.c
    src/mesh_codec.c
)
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(arm64|aarch64|armv8|ARM64)")
    list(APPEND MESHC_SOURCES src/mesh_varint_asm.S)
endif()

add_library(meshc STATIC ${MESHC_SOURCES})
target_include_directories(meshc PUBLIC include)
target_compile_options(meshc PRIVATE -Wall -Wextra -O2)

# ---- Виртуальный radio-эмулятор (волна 1: паритет-харнесс без железа) ----
# Исходники живут в Sources/MeshCEmulator (тот же SPM-таргет); здесь —
# статическая библиотека для JNI-моста и хост-сборки.
add_library(meshc_emul STATIC
    ${CMAKE_CURRENT_SOURCE_DIR}/../MeshCEmulator/src/mesh_emul.c
    ${CMAKE_CURRENT_SOURCE_DIR}/../MeshCEmulator/src/emul_json.c
)
# libm: llround в deg_to_i (mesh_emul.c) — на macOS libm часть libSystem,
# на Linux явная линковка (link-ошибка CI 25.12: undefined reference llround)
target_link_libraries(meshc_emul PUBLIC meshc m)
target_include_directories(meshc_emul PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/../MeshCEmulator/include)
target_compile_options(meshc_emul PRIVATE -Wall -Wextra -O2)

# Pure-C тесты: собираются и на хосте, и на устройстве Android
option(MESHCT_BUILD_TESTS "Build pure-C MeshC tests" ON)
if(MESHCT_BUILD_TESTS)
    add_executable(meshc_ctests
        ${CMAKE_CURRENT_SOURCE_DIR}/../../Tests/MeshCCtests/main.c
    )
    target_link_libraries(meshc_ctests PRIVATE meshc)
    enable_testing()
    add_test(NAME meshc_ctests COMMAND meshc_ctests)

    # Контракт-тесты виртуального radio-эмулятора (волна 1: паритет без железа)
    add_executable(meshc_emul_ctests
        ${CMAKE_CURRENT_SOURCE_DIR}/../../Tests/MeshCEmulatorCTests/main.c
    )
    target_link_libraries(meshc_emul_ctests PRIVATE meshc_emul)
    add_test(NAME meshc_emul_ctests COMMAND meshc_emul_ctests)
endif()

# ---- JNI-мост (этап 3 Android-порта) ----
# Android: jni.h в sysroot NDK (на пути поиска по умолчанию).
# Хост: заголовки JDK через find_package(JNI) (JAVA_HOME).
option(MESHCT_BUILD_JNI "Build JNI bridge (JNI headers: NDK or JDK)" OFF)
if(MESHCT_BUILD_JNI)
    if(CMAKE_SYSTEM_NAME STREQUAL "Android")
        set(MESHCT_JNI_INCLUDES "")
    else()
        find_package(JNI REQUIRED)
        set(MESHCT_JNI_INCLUDES ${JNI_INCLUDE_DIRS})
    endif()
    add_library(meshc_jni SHARED JNI/mesh_jni.c)
    target_link_libraries(meshc_jni PRIVATE meshc meshc_emul)
    if(MESHCT_JNI_INCLUDES)
        target_include_directories(meshc_jni PRIVATE ${MESHCT_JNI_INCLUDES})
    endif()
endif()
