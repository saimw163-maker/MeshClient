cmake_minimum_required(VERSION 3.22)
project(meshc LANGUAGES C ASM)

# Ядро протокола Meshtastic: чистый C11 + ARM64 asm (переносимо:
# macOS/iOS через SPM, Android через NDK, Linux — этой же конфигурацией).
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

add_library(meshc STATIC
    src/mesh_proto.c
    src/mesh_codec.c
    src/mesh_varint_asm.S
)
target_include_directories(meshc PUBLIC include)
target_compile_options(meshc PRIVATE -Wall -Wextra -O2)

# Pure-C тесты: собираются и на хосте, и на устройстве Android
option(MESHCT_BUILD_TESTS "Build pure-C MeshC tests" ON)
if(MESHCT_BUILD_TESTS)
    add_executable(meshc_ctests
        ${CMAKE_CURRENT_SOURCE_DIR}/../../Tests/MeshCCtests/main.c
    )
    target_link_libraries(meshc_ctests PRIVATE meshc)
    enable_testing()
    add_test(NAME meshc_ctests COMMAND meshc_ctests)
endif()