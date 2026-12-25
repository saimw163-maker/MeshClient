#!/bin/bash
# check_jni_parity.sh — защита от дрейфа JNI-моста (tech-debt C1, волна 0).
#
# Сравнивает имена native-методов трёх зеркал:
#   1. Sources/MeshC/JNI/mesh_jni.c            (реализация, JNI-символы)
#   2. Sources/MeshC/JNI/MeshCBridge.kt        (эталон для регенерации моста)
#   3. android/app/.../meshc/MeshCBridge.kt    (продакшен-копия приложения)
# Рассинхрон (метод есть в C, но потерян в Kotlin или наоборот) — exit 1.
# Инцидент C1: регенерация моста из эталона молча удалила canned-функции.
set -euo pipefail
cd "$(dirname "$0")/.."

JNI_C="Sources/MeshC/JNI/mesh_jni.c"
BRIDGE_REF="Sources/MeshC/JNI/MeshCBridge.kt"
BRIDGE_APP="android/app/src/main/java/org/meshtastic/meshc/MeshCBridge.kt"

# Имена методов из JNI-реализации: Java_org_meshtastic_meshc_MeshCBridge_<name>
c_methods=$(grep -o 'Java_org_meshtastic_meshc_MeshCBridge_[A-Za-z0-9_]*' "$JNI_C" \
    | sed 's/.*MeshCBridge_//' | sort -u)

# Имена external-методов из эталонного Kotlin-моста
ref_methods=$(grep -o 'external fun [A-Za-z0-9_]*' "$BRIDGE_REF" \
    | sed 's/external fun //' | sort -u)

# Имена external-методов из продакшен-копии приложения
app_methods=$(grep -o 'external fun [A-Za-z0-9_]*' "$BRIDGE_APP" \
    | sed 's/external fun //' | sort -u)

fail=0
if [ "$c_methods" != "$ref_methods" ]; then
    echo "ОШИБКА: рассинхрон mesh_jni.c ↔ MeshCBridge.kt (эталон):"
    diff <(echo "$c_methods") <(echo "$ref_methods") || true
    fail=1
fi
if [ "$c_methods" != "$app_methods" ]; then
    echo "ОШИБКА: рассинхрон mesh_jni.c ↔ MeshCBridge.kt (копия приложения):"
    diff <(echo "$c_methods") <(echo "$app_methods") || true
    fail=1
fi

if [ "$fail" -eq 0 ]; then
    n=$(echo "$c_methods" | wc -l | tr -d ' ')
    echo "OK: JNI-мост синхронен ($n методов во всех трёх зеркалах)"
fi
exit "$fail"