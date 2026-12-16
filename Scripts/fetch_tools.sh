#!/usr/bin/env bash
# Загрузка инструментов генерации protobuf — всё, что не лежит в репозитории:
#   tools/protoc/              — protoc (бинарник с GitHub Releases)
#   tools/swift-protobuf/      — клон apple/swift-protobuf (протокейс-плагин
#                                protoc-gen-swift + SwiftProtobuf для тестов)
#   third_party/meshtastic-protobufs/ — .proto-источники Meshtastic
#
# Идемпотентен: можно запускать повторно, уже загруженное пропускается.
#
# Варианты на Linux: protoc можно взять из пакетного менеджера
# (apt install protobuf-compiler / brew install protobuf) и положить
# бинарник+include в tools/protoc/, тогда скрипт его не тронет.
set -euo pipefail
cd "$(dirname "$0")/.."

PROTOC_VERSION="${PROTOC_VERSION:-37.0}"
SWIFT_PROTOBUF_VERSION="${SWIFT_PROTOBUF_VERSION:-1.43.0}"

mkdir -p tools third_party

# ---- 1. protoc ----
if [ -x tools/protoc/bin/protoc ]; then
    echo "protoc уже есть: $(tools/protoc/bin/protoc --version)"
else
    case "$(uname -s)-$(uname -m)" in
        Darwin-arm64)  ASSET="protoc-${PROTOC_VERSION}-osx-aarch_64.zip" ;;
        Darwin-x86_64) ASSET="protoc-${PROTOC_VERSION}-osx-x86_64.zip" ;;
        Linux-x86_64)  ASSET="protoc-${PROTOC_VERSION}-linux-x86_64.zip" ;;
        Linux-aarch64) ASSET="protoc-${PROTOC_VERSION}-linux-aarch_64.zip" ;;
        *) echo "ERROR: неизвестная платформа $(uname -s)-$(uname -m); поставьте protoc вручную в tools/protoc/" >&2; exit 1 ;;
    esac
    echo "==> скачиваю $ASSET"
    TMP_ZIP="$(mktemp -d)/$ASSET"
    curl -fsSL -o "$TMP_ZIP" \
        "https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VERSION}/${ASSET}"
    mkdir -p tools/protoc
    unzip -q "$TMP_ZIP" -d tools/protoc
    rm -f "$TMP_ZIP"
    echo "    готово: $(tools/protoc/bin/protoc --version)"
fi

# ---- 2. meshtastic-protobufs (.proto-источники) ----
if [ -d third_party/meshtastic-protobufs/.git ]; then
    echo "third_party/meshtastic-protobufs уже есть"
else
    echo "==> клонирую meshtastic/protobufs"
    git clone --depth 1 https://github.com/meshtastic/protobufs \
        third_party/meshtastic-protobufs
fi

# ---- 3. swift-protobuf (нужен для protoc-gen-swift и тестов кросс-валидации) ----
if [ -d tools/swift-protobuf/.git ]; then
    echo "tools/swift-protobuf уже есть"
else
    echo "==> клонирую apple/swift-protobuf ${SWIFT_PROTOBUF_VERSION}"
    git clone --depth 1 --branch "${SWIFT_PROTOBUF_VERSION}" \
        https://github.com/apple/swift-protobuf tools/swift-protobuf
fi

# ---- 4. protoc-gen-swift (плагин генерации Swift-кода) ----
if [ ! -x tools/swift-protobuf/.build/release/protoc-gen-swift ]; then
    echo "==> собираю protoc-gen-swift (это займёт пару минут)"
    (cd tools/swift-protobuf && swift build -c release)
else
    echo "protoc-gen-swift уже собран"
fi

echo
echo "Все инструменты на месте. Регенерация protobuf — см. раздел"
echo "«Регенерация protobuf» в README.md."