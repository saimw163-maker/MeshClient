#!/bin/bash
# Сборка и прогон pure-C тестов MeshC на хосте +
# компиляционная проверка всего ядра под Android (aarch64-linux-android24).
# Полный прогон на устройстве/эмуляторе — после установки NDK (этап 3+).
set -e
cd "$(dirname "$0")/.."
OUT=.build/ctests
mkdir -p "$OUT"

echo "=== Хост-сборка (clang, C11) ==="
xcrun clang -std=c11 -O1 -Wall -Wextra \
    -ISources/MeshC/include \
    Sources/MeshC/src/mesh_proto.c \
    Sources/MeshC/src/mesh_codec.c \
    Sources/MeshC/src/mesh_varint_asm.S \
    Tests/MeshCCtests/main.c \
    -o "$OUT/meshc_ctests_host"

echo "=== Прогон (host) ==="
"$OUT/meshc_ctests_host"

echo
echo "=== Кросс-компиляция под Android (compile-only, без NDK) ==="
xcrun clang -target aarch64-linux-android24 -c Sources/MeshC/src/mesh_varint_asm.S \
    -o "$OUT/mesh_varint_asm.android.o"
SYMS=$(xcrun nm "$OUT/mesh_varint_asm.android.o" | grep varint | awk '{print $3}' | tr '\n' ' ')
echo "  OK: mesh_varint_asm.S (ELF-символы: $SYMS)"

# C-источники: полный cross-check требует заголовков Bionic (NDK).
# Ядро — чистый C11 (только stdint/stdbool/stddef/string/math), поэтому
# здесь выполняется компиляционная проверка через NDK, если он установлен.
if [ -n "$ANDROID_NDK_HOME" ] && [ -x "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang" ]; then
    NDJ_CLANG="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang"
    for f in Sources/MeshC/src/mesh_proto.c Sources/MeshC/src/mesh_codec.c Tests/MeshCCtests/main.c; do
        "$NDJ_CLANG" --target=aarch64-linux-android24 -std=c11 -O2 -Wall -Wextra \
            -ISources/MeshC/include -c "$f" -o "$OUT/$(basename "$f" .c).android.o"
        echo "  OK (NDK): $f"
    done
else
    echo "  SKIP: C-кросс-компиляция — NDK не найден (ANDROID_NDK_HOME)."
    echo "        Ядро — чистый C11; asm-часть проверена ELF-сборкой выше."
    echo "        Полный прогон на устройстве — этап 3 (см. ANDROID_PORT_ANALYSIS.md)."
fi

echo
echo "Все проверки пройдены. Запуск на устройстве — после установки NDK:"
echo "  cmake -S Sources/MeshC -B build-android \\"
echo "    -DCMAKE_TOOLCHAIN_FILE=\$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake \\"
echo "    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-24"
