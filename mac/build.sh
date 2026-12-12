#!/bin/bash
#
# vDroid build script (Apple Virtualization.framework — pure Swift, zero external deps).
#
# Builds the Swift package and assembles a native macOS vDroid.app bundle:
#   - compiles in release (default) or debug
#   - writes Contents/Info.plist and copies AppIcon.icns
#   - signs with com.apple.security.virtualization entitlement
#     (enabling Hardened Runtime automatically for real Developer ID identities)
#   - verifies signature with codesign --verify --deep --strict
#   - optionally creates a drag-to-Applications DMG
#
# Usage:
#   ./build.sh                                          release .app + ad-hoc sign
#   ./build.sh --debug                                  debug build
#   ./build.sh --sign "Developer ID Application: ..."   Developer ID signing (Hardened Runtime)
#   ./build.sh --dmg                                    also produce build/vDroid-<ver>.dmg
#
set -euo pipefail

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="$PWD/$SELF" ;;
esac
ROOT="$(cd "$(dirname "$SELF")" && pwd)"
cd "$ROOT"

APP_NAME="vDroid"
BUNDLE_ID="com.vdroid.vDroid"
VERSION="0.2.0"
BUILD_NO="2"

CONFIG="release"
CREATE_DMG=0
SIGN_ID="-"

usage() {
    sed -n '2,20p' "$SELF" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        -d|--debug)     CONFIG="debug" ;;
        -r|--release)   CONFIG="release" ;;
        --dmg)          CREATE_DMG=1 ;;
        --sign)         shift; SIGN_ID="${1:--}" ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

echo "==> Building ($CONFIG)"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/$APP_NAME"
[ -x "$BIN" ] || { echo "error: build produced no executable at $BIN" >&2; exit 1; }

OUT="$ROOT/build"
APP="$OUT/$APP_NAME.app"
echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NO</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

install -m 0755 "$BIN" "$APP/Contents/MacOS/$APP_NAME"
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
    cp -f "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

SIGN_ARGS=(--force --sign "$SIGN_ID" --entitlements "$ROOT/scripts/vdroid.entitlements")
if [ "$SIGN_ID" != "-" ]; then
    SIGN_ARGS+=(--options runtime --timestamp)
fi

echo "==> Signing (identity: $SIGN_ID)"
codesign "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/$APP_NAME" >/dev/null
codesign "${SIGN_ARGS[@]}" "$APP" >/dev/null

if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    echo "    signature verified (--deep --strict)"
else
    echo "    error: signature verification failed" >&2
    codesign --verify --deep --strict --verbose=2 "$APP" || true
    exit 1
fi

if [ "$CREATE_DMG" = "1" ]; then
    DMG="$OUT/$APP_NAME-$VERSION.dmg"
    STAGE="$OUT/.dmg-stage"
    echo "==> Creating $DMG"
    rm -rf "$STAGE" "$DMG"
    mkdir -p "$STAGE"
    cp -R "$APP" "$STAGE/"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
    rm -rf "$STAGE"
    echo "    $DMG ($(du -h "$DMG" | awk '{print $1}'))"
fi

echo "==> Done: $APP ($(du -sh "$APP" | awk '{print $1}'))"
