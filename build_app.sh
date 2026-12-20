#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"
swift build -c release --disable-sandbox --product VividStudio

# Build AppIcon.icns from Resources/AppIcon_1024.png if present
if [[ -f "Resources/AppIcon_1024.png" ]]; then
    ICONSET="Resources/AppIcon.iconset"
    rm -rf "$ICONSET"
    mkdir -p "$ICONSET"
    sips -z 16 16     Resources/AppIcon_1024.png --out "$ICONSET/icon_16x16.png" >/dev/null
    sips -z 32 32     Resources/AppIcon_1024.png --out "$ICONSET/icon_16x16@2x.png" >/dev/null
    sips -z 32 32     Resources/AppIcon_1024.png --out "$ICONSET/icon_32x32.png" >/dev/null
    sips -z 64 64     Resources/AppIcon_1024.png --out "$ICONSET/icon_32x32@2x.png" >/dev/null
    sips -z 128 128   Resources/AppIcon_1024.png --out "$ICONSET/icon_128x128.png" >/dev/null
    sips -z 256 256   Resources/AppIcon_1024.png --out "$ICONSET/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   Resources/AppIcon_1024.png --out "$ICONSET/icon_256x256.png" >/dev/null
    sips -z 512 512   Resources/AppIcon_1024.png --out "$ICONSET/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   Resources/AppIcon_1024.png --out "$ICONSET/icon_512x512.png" >/dev/null
    cp Resources/AppIcon_1024.png "$ICONSET/icon_512x512@2x.png"
    iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
    rm -rf "$ICONSET"
fi

APP_DIR="VividStudio.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"
mkdir -p "$APP_DIR/Contents/Resources/zh-Hant.lproj"
mkdir -p "$APP_DIR/Contents/Resources/en.lproj"

cp ".build/release/VividStudio" "$APP_DIR/Contents/MacOS/VividStudio"
if [[ -f "Resources/AppIcon.icns" ]]; then
    cp "Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hant</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hant</string>
        <string>en</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>VividStudio</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.r5studio.app</string>
    <key>CFBundleName</key>
    <string>VividStudio</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.8.2</string>
    <key>CFBundleVersion</key>
    <string>2026.12.20.1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

ln -sfn "$(pwd)/$APP_DIR" "$HOME/Desktop/$APP_DIR"
echo "Built $APP_DIR successfully. Run with: open $APP_DIR"
