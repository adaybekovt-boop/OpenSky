#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "Building SkyDriveApp (release)..."
swift build -c release -j "${JOBS:-2}" --product SkyDriveApp

BIN_PATH="$ROOT_DIR/.build/release/SkyDriveApp"
APP_DIR="$ROOT_DIR/build/SkyDrive.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/SkyDrive"

# The command library is data: it ships inside the bundle and is read from there at run time.
mkdir -p "$APP_DIR/Contents/Resources/commands"
cp "$ROOT_DIR"/Commands/*.json "$APP_DIR/Contents/Resources/commands/"

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ru</string>
    <key>CFBundleExecutable</key>
    <string>SkyDrive</string>
    <key>CFBundleIdentifier</key>
    <string>com.skydrive.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SkyDrive</string>
    <key>CFBundleDisplayName</key>
    <string>SkyDrive</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>SkyDrive использует AppleScript для быстрого управления Finder и системными приложениями без кликов.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>SkyDrive использует микрофон для локального распознавания голосовых команд (Silero VAD + Parakeet v3 на Neural Engine).</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

# Ad-hoc signature (no developer identity on this Mac). macOS ties each granted permission to the signature,
# so after a rebuild the permissions have to be switched on again.
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR" && echo "Signature OK (ad-hoc)"
echo "Built app bundle: $APP_DIR"
