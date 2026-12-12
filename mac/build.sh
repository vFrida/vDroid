#!/bin/bash
#
# vDroid build script.
#
# Builds the Swift package and assembles a self-contained vDroid.app bundle:
#   - compiles in release (default) or debug
#   - writes Contents/Info.plist
#   - bundles QEMU (qemu-system-aarch64, qemu-img), dbus-daemon, edk2 firmware,
#     keymaps, and private dbus-session.conf (unless --no-bundle-runtime)
#   - bundles all non-system (Homebrew) dylibs into Contents/Frameworks and
#     rewrites their install names to @rpath
#   - signs all dylibs, helpers (with com.apple.security.hypervisor on QEMU),
#     and the app bundle (enabling Hardened Runtime for real identities)
#   - optionally creates a drag-to-Applications DMG
#
# Usage:
#   ./build.sh                                          self-contained release .app + ad-hoc sign
#   ./build.sh --debug                                  debug build
#   ./build.sh --no-bundle-runtime                      fast dev build using Homebrew QEMU/dbus at runtime
#   ./build.sh --no-bundle-dylibs                       link against /opt/homebrew at runtime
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
VERSION="0.1.0"
BUILD_NO="1"

CONFIG="release"
BUNDLE_DYLIBS=1
BUNDLE_RUNTIME=1
CREATE_DMG=0
SIGN_ID="-"

usage() {
    sed -n '2,23p' "$SELF" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        -d|--debug)              CONFIG="debug" ;;
        -r|--release)            CONFIG="release" ;;
        --no-bundle-dylibs)      BUNDLE_DYLIBS=0 ;;
        --no-bundle-runtime)     BUNDLE_RUNTIME=0 ;;
        --dmg)                   CREATE_DMG=1 ;;
        --sign)                  shift; SIGN_ID="${1:--}" ;;
        -h|--help)               usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

find_first() {
    for p in "$@"; do
        if [ -e "$p" ]; then
            printf '%s' "$p"
            return 0
        fi
    done
    return 1
}

echo "==> Building ($CONFIG)"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/$APP_NAME"
[ -x "$BIN" ] || { echo "error: build produced no executable at $BIN" >&2; exit 1; }

OUT="$ROOT/build"
APP="$OUT/$APP_NAME.app"
echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks" "$APP/Contents/Helpers"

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

abspath() { ( cd "$(dirname "$1")" >/dev/null 2>&1 && printf '%s/%s' "$(pwd -P)" "$(basename "$1")" ); }
is_external() { case "$1" in /opt/homebrew/*|/usr/local/*) return 0 ;; *) return 1 ;; esac; }

HELPERS="$APP/Contents/Helpers"
RES="$APP/Contents/Resources"
MAIN="$APP/Contents/MacOS/$APP_NAME"
SEEDS=("$MAIN")

if [ "$BUNDLE_RUNTIME" = "1" ]; then
    echo "==> Bundling runtime (QEMU, qemu-img, dbus-daemon, edk2)"
    QEMU_BIN="$(find_first /opt/homebrew/bin/qemu-system-aarch64 /usr/local/bin/qemu-system-aarch64)" \
        || { echo "error: qemu-system-aarch64 not found" >&2; exit 1; }
    QEMU_IMG="$(find_first /opt/homebrew/bin/qemu-img /usr/local/bin/qemu-img)" \
        || { echo "error: qemu-img not found" >&2; exit 1; }
    DBUS_BIN="$(find_first /opt/homebrew/bin/dbus-daemon /usr/local/bin/dbus-daemon)" \
        || { echo "error: dbus-daemon not found" >&2; exit 1; }
    QEMU_SHARE="$(find_first /opt/homebrew/share/qemu /usr/local/share/qemu)" \
        || { echo "error: share/qemu not found" >&2; exit 1; }

    install -m 0755 "$(abspath "$QEMU_BIN")" "$HELPERS/qemu-system-aarch64"
    install -m 0755 "$(abspath "$QEMU_IMG")" "$HELPERS/qemu-img"
    install -m 0755 "$(abspath "$DBUS_BIN")" "$HELPERS/dbus-daemon"
    SEEDS+=("$HELPERS/qemu-system-aarch64" "$HELPERS/qemu-img" "$HELPERS/dbus-daemon")

    mkdir -p "$RES/qemu"
    cp -f "$QEMU_SHARE/edk2-aarch64-code.fd" "$RES/qemu/"
    [ -f "$QEMU_SHARE/efi-virtio.rom" ] && cp -f "$QEMU_SHARE/efi-virtio.rom" "$RES/qemu/"
    [ -d "$QEMU_SHARE/keymaps" ] && cp -R "$QEMU_SHARE/keymaps" "$RES/qemu/"
    cp -f "$ROOT/scripts/dbus-session.conf" "$RES/dbus-session.conf"
fi

if [ "$BUNDLE_DYLIBS" = "1" ]; then
    echo "==> Bundling non-system dylibs"
    FW="$APP/Contents/Frameworks"

    # Parallel arrays mapping each queued Mach-O path to its original directory
    # (used if a Homebrew dylib references a sibling via @loader_path).
    queue=("${SEEDS[@]}")
    orig_dirs=()
    for s in "${SEEDS[@]}"; do
        orig_dirs+=("$(dirname "$s")")
    done

    i=0
    while [ "$i" -lt "${#queue[@]}" ]; do
        cur="${queue[$i]}"
        cur_orig_dir="${orig_dirs[$i]}"
        i=$((i + 1))

        while IFS= read -r dep; do
            [ -n "$dep" ] || continue
            resolved=""
            if is_external "$dep"; then
                resolved="$(abspath "$dep")"
            elif [[ "$dep" == @loader_path/* ]]; then
                rel="${dep#@loader_path/}"
                if [ -f "$cur_orig_dir/$rel" ]; then
                    resolved="$(abspath "$cur_orig_dir/$rel")"
                fi
            else
                continue
            fi

            [ -n "$resolved" ] && [ -f "$resolved" ] || continue
            name="$(basename "$dep")"
            dest="$FW/$name"
            if [ ! -f "$dest" ]; then
                cp -f "$resolved" "$dest"
                chmod u+w "$dest"
                install_name_tool -id "@rpath/$name" "$dest" 2>/dev/null || true
                install_name_tool -add_rpath "@loader_path" "$dest" 2>/dev/null || true
                queue+=("$dest")
                orig_dirs+=("$(dirname "$resolved")")
            fi
            install_name_tool -change "$dep" "@rpath/$name" "$cur" 2>/dev/null || true
        done < <(otool -L "$cur" | tail -n +2 | awk '{print $1}')
    done

    for s in "${SEEDS[@]}"; do
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$s" 2>/dev/null || true
    done

    DYLIB_COUNT="$(find "$FW" -name '*.dylib' | wc -l | tr -d ' ')"
    echo "    bundled $DYLIB_COUNT dylibs into Contents/Frameworks"

    # Verify no external Homebrew/usr/local references leaked through.
    LEAKS=0
    for target in "${SEEDS[@]}" "$FW"/*.dylib; do
        [ -f "$target" ] || continue
        bad="$(otool -L "$target" | tail -n +2 | awk '{print $1}' | grep -E '^(/opt/homebrew/|/usr/local/)' || true)"
        if [ -n "$bad" ]; then
            echo "    warn: external dylib ref in $(basename "$target"): $bad" >&2
            LEAKS=1
        fi
    done
    if [ "$LEAKS" = "0" ]; then
        echo "    verified: 0 external /opt/homebrew or /usr/local dylib references"
    fi
fi

SIGN_ARGS=(--force --sign "$SIGN_ID")
if [ "$SIGN_ID" != "-" ]; then
    SIGN_ARGS+=(--options runtime --timestamp)
fi

echo "==> Signing (identity: $SIGN_ID)"
if [ "$BUNDLE_DYLIBS" = "1" ]; then
    while IFS= read -r -d '' f; do
        codesign "${SIGN_ARGS[@]}" "$f" >/dev/null 2>&1 \
            || { echo "    error: failed to sign $(basename "$f")" >&2; exit 1; }
    done < <(find "$APP/Contents/Frameworks" -name '*.dylib' -print0)
fi

if [ "$BUNDLE_RUNTIME" = "1" ]; then
    codesign "${SIGN_ARGS[@]}" --entitlements "$ROOT/scripts/qemu.entitlements" \
        "$HELPERS/qemu-system-aarch64" >/dev/null
    codesign "${SIGN_ARGS[@]}" "$HELPERS/qemu-img" >/dev/null
    codesign "${SIGN_ARGS[@]}" "$HELPERS/dbus-daemon" >/dev/null
fi

codesign "${SIGN_ARGS[@]}" "$MAIN" >/dev/null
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
