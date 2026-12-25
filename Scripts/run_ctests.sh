#!/bin/bash
# Тесты ядра MeshC:
#   1. Host-прогон pure-C тестов (clang, C11)
#   2. Host-тест JNI-моста (JDK + dylib, если найден JDK с jni.h)
#   3. Кросс-сборка под Android (NDN toolchain + cmake: libmeshc.a + libmeshc_jni.so)
#      или compile-only проверка asm, если NDK не установлен.
#   4. x86_64 compile-only (регресс P-S3): asm-guard + C-фолбэк (находка P2.5 —
#      локальный аналог CI-шага, который раньше ловился только на macOS-раннере).
set -e
cd "$(dirname "$0")/.."
OUT=.build/ctests
mkdir -p "$OUT"

echo "=== 1. Хост-сборка pure-C тестов (clang, C11) ==="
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
echo "=== 2. JNI-мост: host-тест (JDK) ==="
JAVA_HOME_DETECTED="${JAVA_HOME:-}"
if [ -z "$JAVA_HOME_DETECTED" ]; then
    JAVA_HOME_DETECTED="$(/usr/libexec/java_home 2>/dev/null || true)"
fi
if [ -n "$JAVA_HOME_DETECTED" ] && [ -f "$JAVA_HOME_DETECTED/include/jni.h" ]; then
    echo "  JDK: $JAVA_HOME_DETECTED"
    xcrun clang -dynamiclib -std=c11 -O1 -Wall -Wextra \
        -ISources/MeshC/include \
        -ISources/MeshCEmulator/include \
        -I"$JAVA_HOME_DETECTED/include" -I"$JAVA_HOME_DETECTED/include/darwin" \
        Sources/MeshC/JNI/mesh_jni.c \
        Sources/MeshC/src/mesh_proto.c \
        Sources/MeshC/src/mesh_codec.c \
        Sources/MeshC/src/mesh_varint_asm.S \
        Sources/MeshCEmulator/src/mesh_emul.c \
        Sources/MeshCEmulator/src/emul_json.c \
        -o "$OUT/libmeshc_jni.dylib"
    mkdir -p "$OUT/jnitest"
    "$JAVA_HOME_DETECTED/bin/javac" -d "$OUT/jnitest" \
        Tests/MeshCJniTest/org/meshtastic/meshc/MeshCBridge.java
    "$JAVA_HOME_DETECTED/bin/java" \
        -Dmeshc.jni.lib="$PWD/$OUT/libmeshc_jni.dylib" \
        -cp "$OUT/jnitest" org.meshtastic.meshc.MeshCBridge
else
    echo "  SKIP: JDK с jni.h не найден (JAVA_HOME)"
fi

echo
echo "=== 3. Кросс-сборка под Android ==="
NDK_HOME="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/27.2.12479018}"
if [ -d "$NDK_HOME" ] && [ -f "$NDK_HOME/build/cmake/android.toolchain.cmake" ]; then
    echo "  NDK: $NDK_HOME"
    cmake -S Sources/MeshC -B "$OUT/android" \
        -DCMAKE_TOOLCHAIN_FILE="$NDK_HOME/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI=arm64-v8a \
        -DANDROID_PLATFORM=android-24 \
        -DMESHCT_BUILD_TESTS=ON \
        -DMESHCT_BUILD_JNI=ON > /dev/null
    cmake --build "$OUT/android" 2>&1 | grep -E 'error|warning: |Built target' | head -8
    for f in libmeshc.a libmeshc_jni.so meshc_ctests; do
        if [ -f "$OUT/android/$f" ]; then
            echo "  артефакт: $f ($(stat -f%z "$OUT/android/$f") байт, $(file -b "$OUT/android/$f" | cut -d, -f1-2))"
        fi
    done
else
    echo "  NDK не найден — compile-only проверка asm (Apple clang, ELF-цель):"
    xcrun clang -target aarch64-linux-android24 -c Sources/MeshC/src/mesh_varint_asm.S \
        -o "$OUT/mesh_varint_asm.android.o"
    SYMS=$(xcrun nm "$OUT/mesh_varint_asm.android.o" | grep varint | awk '{print $3}' | tr '\n' ' ')
    echo "  OK: mesh_varint_asm.S (ELF-символы: $SYMS)"
    echo "  Установка NDK: ~/Library/Android/sdk/ndk/27.2.12479018 (или ANDROID_NDK_HOME)"
fi

echo
echo "=== 4. x86_64 compile-only (регресс P-S3, находка P2.5) ==="
# На x86_64 asm-остров исключается препроцессором (пустой объект — varint-
# символов быть НЕ должно), а символы предоставляет C-фолбэк в mesh_proto.c
# (#if !defined(__aarch64__) && !defined(__arm64__)).
xcrun clang -target x86_64-apple-macosx14.0 -c Sources/MeshC/src/mesh_varint_asm.S \
    -o "$OUT/mesh_varint_asm.x86_64.o"
X86_SYMS=$(xcrun nm "$OUT/mesh_varint_asm.x86_64.o" | grep varint | awk '{print $3}' | tr '\n' ' ')
if [ -n "$X86_SYMS" ]; then
    echo "!! ПРОВАЛ: varint-символы в x86_64-объекте — arch-guard не сработал: $X86_SYMS" >&2
    exit 1
fi
echo "  OK: mesh_varint_asm.S пуст на x86_64 (guard сработал)"
xcrun clang -target x86_64-apple-macosx14.0 -c Sources/MeshC/src/mesh_proto.c \
    -ISources/MeshC/include -o "$OUT/mesh_proto.x86_64.o"
FB_SYMS=$(xcrun nm "$OUT/mesh_proto.x86_64.o" | grep varint | awk '{print $3}' | tr '\n' ' ')
if [ -z "$FB_SYMS" ]; then
    echo "!! ПРОВАЛ: C-фолбэк не предоставил varint-символы на x86_64" >&2
    exit 1
fi
echo "  OK: C-фолбэк предоставляет: $FB_SYMS"

echo
echo "=== 5. Санитайзеры (ASan+UBSan) — прогон C-тестов (локальный аналог CI-шага core-c) ==="
# CI-шаг (Linux) использует detect_leaks=1: LSan есть только на Linux.
# На macOS detect_leaks=1 роняет бинарник («not supported on this
# platform») — локально detect_leaks=0; UAF/overflow/UB ловятся обеими.
# Зачем: 25.12 этот CI-шаг падал с момента добавления JSON-тестов (7301dfb)
# — stack-use-after-return в telemetry-тестах (нарушение zero-copy-
# контракта G14/B5); красный CI двух релизов (v0.10.2, v0.11.0) не был
# замечен — локальный прогон раньше этот класс ошибок не ловил.
xcrun clang -std=c11 -O1 -g -fsanitize=address,undefined \
    -fno-sanitize-recover=all -fno-omit-frame-pointer \
    -ISources/MeshC/include \
    Sources/MeshC/src/mesh_proto.c \
    Sources/MeshC/src/mesh_codec.c \
    Sources/MeshC/src/mesh_varint_asm.S \
    Tests/MeshCCtests/main.c \
    -o "$OUT/meshc_ctests_asan"
ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 \
UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 \
    "$OUT/meshc_ctests_asan" >/dev/null
echo "  OK: ASan+UBSan зелёные (LSan — в CI на Linux)"

echo
echo "Все проверки пройдены."
