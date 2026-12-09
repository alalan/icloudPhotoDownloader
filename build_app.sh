#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

APP_DIR="$SCRIPT_DIR/iCloudPhotoSync.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
mkdir -p "$MACOS_DIR"

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>iCloudPhotoSync</string>
    <key>CFBundleDisplayName</key>
    <string>iCloud 照片同步</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.icloud-photo-sync-ui</string>
    <key>CFBundleVersion</key>
    <string>1.0.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleExecutable</key>
    <string>iCloudPhotoSync</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "正在编译原生 macOS 应用 iCloudPhotoSync.app ..."
clang -O2 -fobjc-arc app_src/main.m -o "$MACOS_DIR/iCloudPhotoSync" -framework Cocoa -framework Security

chmod +x "$MACOS_DIR/iCloudPhotoSync"
echo "编译完成: $APP_DIR"
