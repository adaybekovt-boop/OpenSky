#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "Building SkyDriveApp (release)..."
swift build -c release -j "${JOBS:-2}" --product SkyDriveApp

BIN_PATH="$ROOT_DIR/.build/release/SkyDriveApp"
OUTPUT_DIR="${SKYDRIVE_OUTPUT_DIR:-$ROOT_DIR/build}"
mkdir -p "$OUTPUT_DIR"
DESTINATION="$OUTPUT_DIR/SkyDrive.app"
STAGING="$(mktemp -d "$OUTPUT_DIR/.staging.XXXXXX")"
APP_DIR="$STAGING/SkyDrive.app"
cleanup_stage() {
    if [[ -d "$STAGING/previous.app" && ! -e "$DESTINATION" ]]; then
        mv "$STAGING/previous.app" "$DESTINATION" || return
    fi
    if [[ -d "$STAGING" && ! -e "$STAGING/previous.app" ]]; then
        rm -rf "$STAGING"
    fi
}
trap cleanup_stage EXIT
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/SkyDrive"

# The command library is data: it ships inside the bundle and is read from there at run time.
mkdir -p "$APP_DIR/Contents/Resources/commands"
cp "$ROOT_DIR"/Commands/*.json "$APP_DIR/Contents/Resources/commands/"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$ROOT_DIR/Resources/LogoMark.png" "$APP_DIR/Contents/Resources/LogoMark.png"
# ONNX Runtime for GigaAM speech recognition (scripts/fetch_onnxruntime.sh puts it in Vendor/).
[ -f "$ROOT_DIR/Vendor/onnxruntime/libonnxruntime.dylib" ] || "$ROOT_DIR/scripts/fetch_onnxruntime.sh"
mkdir -p "$APP_DIR/Contents/Frameworks"
cp "$ROOT_DIR/Vendor/onnxruntime/libonnxruntime.dylib" "$APP_DIR/Contents/Frameworks/libonnxruntime.dylib"
mkdir -p "$APP_DIR/Contents/Resources/Sounds"
cp "$ROOT_DIR"/Resources/Sounds/*.wav "$APP_DIR/Contents/Resources/Sounds/"

# One version for the app, the release tag and the updater: VERSION (e.g. 0.0.1-alpha).
VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
SHORT_VERSION="${VERSION%%-*}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || echo 1)}"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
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
    <string>$SHORT_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>SKYNTVersion</key>
    <string>$VERSION</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>SkyDrive использует AppleScript для быстрого управления Finder и системными приложениями без кликов.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>SkyDrive использует микрофон для локального распознавания голосовых команд (Silero VAD + Parakeet v3 на Neural Engine).</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

# macOS ties each granted permission (Accessibility, Microphone, Automation) to the signature's designated
# requirement. A permanent local identity keeps it the same across rebuilds, so permissions survive.
# It lives in its own keychain (password generated locally, readable only by this user); without it, ad-hoc.
# CI passes its own temporary keychain with the same identity (see .github/workflows/release.yml).
SIGN_KC="${SKYDRIVE_SIGN_KEYCHAIN:-$HOME/Library/Keychains/skydrive-signing.keychain-db}"
SIGN_PW="${SKYDRIVE_SIGN_PASSWORD_FILE:-$HOME/Library/Application Support/SkyDrive/signing/keychain-password}"
SIGN_ID=""
if [[ -f "$SIGN_KC" && -f "$SIGN_PW" ]] && security unlock-keychain -p "$(cat "$SIGN_PW")" "$SIGN_KC" 2>/dev/null; then
    SIGN_ID=$(security find-identity -p codesigning "$SIGN_KC" | awk '/"SkyDrive Local Signing"/ {print $2; exit}')
fi
if [[ -n "$SIGN_ID" ]]; then
    codesign --force --deep --keychain "$SIGN_KC" --sign "$SIGN_ID" "$APP_DIR"
    codesign --verify --deep --strict "$APP_DIR" || { echo "Signature check FAILED" >&2; exit 1; }
    echo "Signature OK (SkyDrive Local Signing)"
elif [[ "${SKYDRIVE_ADHOC:-0}" == "1" ]]; then
    codesign --force --deep --sign - "$APP_DIR"
    codesign --verify --deep --strict "$APP_DIR" || { echo "Signature check FAILED" >&2; exit 1; }
    echo "Signature OK (ad-hoc on request: permissions reset after each rebuild)"
else
    # Without the permanent identity macOS would drop every permission: fail loudly instead of a silent ad-hoc build.
    echo "No SkyDrive Local Signing identity in $SIGN_KC. Restore it, or build ad-hoc on purpose with SKYDRIVE_ADHOC=1." >&2
    exit 1
fi
# A failed build, signature or self-test leaves the working copy untouched.
if [[ "${SKYDRIVE_VERIFY_AGENT:-0}" == "1" ]]; then
    (cd / && "$APP_DIR/Contents/MacOS/SkyDrive" --selftest "фокус")
fi
if [[ -e "$DESTINATION" ]]; then mv "$DESTINATION" "$STAGING/previous.app"; fi
mv "$APP_DIR" "$DESTINATION"
APP_DIR="$DESTINATION"
if [[ -d "$STAGING/previous.app" ]]; then rm -rf "$STAGING/previous.app"; fi
echo "Built app bundle: $APP_DIR ($VERSION, build $BUILD_NUMBER)"

# A release archive for GitHub: SkyDrive-<version>.zip, the name the updater looks for.
if [[ "${SKYDRIVE_ZIP:-0}" == "1" ]]; then
    ZIP="$ROOT_DIR/build/SkyDrive-$VERSION.zip"
    rm -f "$ZIP"
    /usr/bin/ditto -c -k --keepParent "$APP_DIR" "$ZIP"
    echo "Release archive: $ZIP"
fi

# A disk image for people who download by hand: SkyDrive-<version>.dmg (the app and a link to Applications).
if [[ "${SKYDRIVE_ZIP:-0}" == "1" ]]; then
    DMG="$ROOT_DIR/build/SkyDrive-$VERSION.dmg"
    STAGE="$(mktemp -d)"
    cp -R "$APP_DIR" "$STAGE/"
    ln -s /Applications "$STAGE/Applications"
    rm -f "$DMG"
    /usr/bin/hdiutil create -volname "SkyDrive $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" > /dev/null
    rm -rf "$STAGE"
    echo "Disk image: $DMG"
fi
