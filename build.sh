#!/bin/bash
# Собирает HeatWatch.app (универсальная сборка: Apple Silicon + Intel) рядом со скриптом.
set -e
cd "$(dirname "$0")"
APP=HeatWatch.app
VERSION=1.2
rm -rf "$APP" build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build

# Иконка: PNG 1024 → .icns
if [ ! -f icon/icon_1024.png ]; then swift icon/make_icon.swift icon/icon_1024.png; fi
ICONSET=build/AppIcon.iconset
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Код: две архитектуры и склейка в один файл
swiftc -O -parse-as-library -target arm64-apple-macos13.0  Sources/*.swift -o build/HeatWatch-arm64
swiftc -O -parse-as-library -target x86_64-apple-macos13.0 Sources/*.swift -o build/HeatWatch-x86_64
lipo -create build/HeatWatch-arm64 build/HeatWatch-x86_64 -output "$APP/Contents/MacOS/HeatWatch"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>HeatWatch</string>
<key>CFBundleDisplayName</key><string>HeatWatch</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleLocalizations</key><array><string>ru</string></array>
<key>CFBundleIdentifier</key><string>io.github.byvasilev.heatwatch</string>
<key>CFBundleExecutable</key><string>HeatWatch</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
rm -rf build
echo "Готово: $(pwd)/$APP"
