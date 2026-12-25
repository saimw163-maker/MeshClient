#!/bin/bash
# run_parity.sh — локальный прогон паритет-харнесса обеих платформ (волна 1).
#
# macOS:  swift run MeshCEmulatorTests   (сценарии → MeshSession.swift →
#         снапшот vs Tests/Scenarios/expected/)
# Android: gradle :app:testDebugUnitTest --tests "*ParityScenarioTest*"
#         (те же сценарии → JNI-конвейер → MeshSession.kt → те же эталоны)
#
# Использование: ./Scripts/run_parity.sh [--update-golden]
#   --update-golden — перегенерировать эталоны на macOS (вручную проверить
#   diff expected/ и закоммитить; эталоны меняются только при намеренном
#   изменении контракта — обе платформы в одном коммите).
set -euo pipefail
cd "$(dirname "$0")/.."

UPDATE=""
if [ "${1:-}" = "--update-golden" ]; then
    UPDATE="--update-golden"
fi

echo "=== JNI-мост: проверка зеркал ==="
./Scripts/check_jni_parity.sh

echo "=== C-тесты ядра + эмулятора ==="
if [ ! -d build-meshc ]; then
    cmake -S Sources/MeshC -B build-meshc \
        -DMESHCT_BUILD_TESTS=ON -DMESHCT_BUILD_JNI=OFF \
        -DCMAKE_BUILD_TYPE=Release >/dev/null
fi
cmake --build build-meshc >/dev/null
ctest --test-dir build-meshc --output-on-failure

echo "=== Паритет macOS (MeshCEmulatorTests) ==="
swift run MeshCEmulatorTests $UPDATE

echo "=== Паритет Android (ParityScenarioTest) ==="
(cd android && ./gradlew :app:testDebugUnitTest --tests "*ParityScenarioTest*")

echo "=== Паритет: ОБЕ ПЛАТФОРМЫ ЗЕЛЁНЫЕ ==="