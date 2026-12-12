#!/bin/bash
#
# VirtDroid build script.
#
# Builds the Swift package and assembles a launchable VirtDroid.app bundle:
#   - compiles in release (default) or debug
#   - writes Contents/Info.plist
#   - bundles non-system (Homebrew) dylibs into Contents/Frameworks and
#     rewrites their install names to @rpath
#   - ad-hoc (or Developer ID) codesigns the bundle
#   - optionally creates a DMG
#
# Note: QEMU, dbus-daemon and the edk2 firmware are still resolved from
# Homebrew at runtime; bundling them is a separate (Phase 4) step.
#
# Usage:
#   ./build.sh                     release build + .app + ad-hoc sign
#   ./build.sh --debug             debug build
#   ./build.sh --sign "Developer ID Application: ..."   real signing
#   ./build.sh --no-bundle-dylibs  link against /opt/homebrew at runtime
#   ./build.sh --dmg               also produce build/VirtDroid-<ver>.dmg
#
set -euo pipefail

SELF="$0"
case "$SELF" in
    /*) ;;
    *) SELF="$PWD/$SELF" ;;
esac
ROOT="$(cd "$(dirname "$SELF")" && pwd)"
cd "$ROOT"

APP_NAME="VirtDroid"
BUNDLE_ID="com.virtdroid.VirtDroid"
VERSION="0.1.0"
BUILD_NO="1"

CONFIG="release"
BUNDLE_DYLIBS=1
CREATE_DMG=0
SIGN_ID="-"

usage() {
    sed -n '2,30p' "$SELF" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        -d|--debug)            CONFIG="debug" ;;
        -r|--release)          CONFIG="release" ;;
        --no-bundle-dylibs)    BUNDLE_DYLIBS=0 ;;
        --dmg)                 CREATE_DMG=1 ;;
        --sign)                shift; SIGN_ID="${1:--}" ;;
        -h|--help)             usage; exit 0 ;;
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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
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

abspath() { ( cd "$(dirname "$1")" >/dev/null 2>&1 && printf '%s/%s' "$(pwd -P)" "$(basename "$1")" ); }
is_external() { case "$1" in /opt/homebrew/*|/usr/local/*) return 0 ;; *) return 1 ;; esac; }

if [ "$BUNDLE_DYLIBS" = "1" ]; then
    echo "==> Bundling non-system dylibs"
    FW="$APP/Contents/Frameworks"
    MAIN="$APP/Contents/MacOS/$APP_NAME"

    # Walk the dependency graph breadth-first; copy external dylibs into
    # Frameworks, give each an @rpath id and local rpath, and rewrite every
    # reference (in the executable and in other dylibs) to @rpath/<name>.
    queue=("$MAIN")
    i=0
    while [ "$i" -lt "${#queue[@]}" ]; do
        cur="${queue[$i]}"
        i=$((i + 1))
        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            is_external "$dep" || continue
            name="$(basename "$dep")"
            dest="$FW/$name"
            if [ ! -f "$dest" ]; then
                cp -f "$(abspath "$dep")" "$dest"
                chmod u+w "$dest"
                install_name_tool -id "@rpath/$name" "$dest"
                install_name_tool -add_rpath "@loader_path" "$dest" 2>/dev/null || true
                queue+=("$dest")
            fi
            install_name_tool -change "$dep" "@rpath/$name" "$cur" 2>/dev/null || true
        done < <(otool -L "$cur" | tail -n +2 | awk '{print $1}')
    done

    install_name_tool -add_rpath "@executable_path/../Frameworks" "$MAIN" 2>/dev/null || true
    echo "    bundled: $(ls -1 "$FW" | tr '\n' ' ')"
fi

echo "==> Signing (identity: $SIGN_ID)"
if [ "$BUNDLE_DYLIBS" = "1" ]; then
    while IFS= read -r -d '' f; do
        codesign --force --sign "$SIGN_ID" "$f" >/dev/null 2>&1 \
            || echo "    warn: failed to sign $(basename "$f")"
    done < <(find "$APP/Contents/Frameworks" -name '*.dylib' -print0)
fi
codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/$APP_NAME" >/dev/null 2>&1 || true
codesign --force --sign "$SIGN_ID" "$APP" >/dev/null 2>&1 \
    || echo "    warn: app signing failed"
if codesign --verify --strict "$APP" >/dev/null 2>&1; then
    echo "    signature verified"
else
    echo "    warn: signature verification failed"
fi

if [ "$CREATE_DMG" = "1" ]; then
    DMG="$OUT/$APP_NAME-$VERSION.dmg"
    echo "==> Creating $DMG"
    rm -f "$DMG"
    hdiutil create -volname "$APP_NAME" -srcfolder "$APP" -ov -format UDZO "$DMG" >/dev/null
    echo "    $DMG"
fi

echo "==> Done: $APP"
