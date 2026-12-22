#!/bin/bash
# Сборка MeshClient.app: swift build + упаковка в бандл с Info.plist + подпись.
# Бандл нужен, чтобы macOS показала запрос разрешения на Bluetooth (TCC).
# Подпись — стабильная self-signed идентичностью (Scripts/sign_app.sh);
# ad-hoc подпись блокирует уведомления macOS (план 0.10.0, п. 3.1).
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$(cat VERSION 2>/dev/null || echo 0.0.0)"
BUILD_NUMBER="$(cat BUILD_NUMBER 2>/dev/null || echo 1)"

echo "==> swift build (release)"
# Если активны Command Line Tools (без прин.acceptlicense Xcode), подключаем
# плагин SwiftUI-макросов из платформенного каталога Xcode вручную.
PLUG="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
CLT_PLUGIN="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
BUILD_ARGS=()
if [ ! -f "$CLT_PLUGIN" ] && [ -d "$PLUG" ]; then
    BUILD_ARGS+=(-Xswiftc -plugin-path -Xswiftc "$PLUG")
fi

# UI-таргету (SwiftUI) нужен плагин макросов @State/@StateObject
# (libSwiftUIMacros.dylib) — он поставляется только вместе с Xcode.
# Без него ядро и тесты собираются, а таргет MeshClient падает невнятной
# ошибкой frontend («plugin for module 'SwiftUIMacros' not found») спустя
# минуты сборки. Проверяем сразу и говорим, что делать.
if [ ! -f "$CLT_PLUGIN" ] && [ ! -d "$PLUG" ]; then
    echo "==> Проверка окружения" >&2
    echo "Ошибка: для сборки UI-таргета (SwiftUI) нужен Xcode — в одних" >&2
    echo "Command Line Tools нет плагина макросов SwiftUI (libSwiftUIMacros.dylib)." >&2
    echo "" >&2
    echo "Варианты:" >&2
    echo "  1. Установите Xcode (App Store) и выполните:" >&2
    echo "     sudo xcodebuild -license accept" >&2
    echo "  2. Xcode в нестандартном месте — укажите путь к его" >&2
    echo "     host/plugins в переменной PLUG (верх этого скрипта)." >&2
    echo "" >&2
    echo "Без UI-таргета можно собрать и протестировать ядро:" >&2
    echo "  swift build --target MeshClientCore && swift run MeshCTests" >&2
    exit 1
fi

swift build -c release "${BUILD_ARGS[@]}"

BIN=".build/release/MeshClient"
APP="build/MeshClient.app"

echo "==> упаковка в $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MeshClient"

# Иконка приложения (генерируется при первой сборке)
if [ ! -f build/AppIcon.icns ]; then
    echo "==> генерация иконки"
    swift Scripts/make_icon.swift build/MeshClient.iconset >/dev/null
    iconutil -c icns build/MeshClient.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>MeshClient</string>
    <key>CFBundleDisplayName</key>       <string>MeshClient</string>
    <key>CFBundleIdentifier</key>        <string>local.meshclient.MeshClient</string>
    <key>CFBundleExecutable</key>        <string>MeshClient</string>
    <key>CFBundleIconFile</key>          <string>AppIcon</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key>           <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>MeshClient использует Bluetooth для подключения к LoRa-рации Meshtastic и обмена сообщениями в mesh-сети.</string>
    <key>NSHumanReadableCopyright</key>  <string>Copyright © 2026 Andy Skachkov. Licensed under GPL-3.0.</string>
</dict>
</plist>
EOF

echo "==> подпись"
Scripts/sign_app.sh "$APP"

echo "==> Готово: $APP"
echo "    Запуск: open $APP"
