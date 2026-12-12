#!/bin/bash
#
# Sign, notarize, and staple a distributable vDroid DMG.
#
# Prerequisites:
#   1. A "Developer ID Application" certificate installed in your login keychain.
#   2. A notarytool keychain profile stored via:
#        xcrun notarytool store-credentials "vdroid-notary" \
#          --apple-id "you@example.com" --team-id "TEAMID" --password "app-specific-pw"
#
# Usage:
#   ./scripts/notarize.sh \
#     --sign "Developer ID Application: Your Name (TEAMID)" \
#     --profile "vdroid-notary"
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIGN_ID=""
NOTARY_PROFILE=""
VERSION="0.2.0"

while [ $# -gt 0 ]; do
    case "$1" in
        --sign)    shift; SIGN_ID="${1:-}" ;;
        --profile) shift; NOTARY_PROFILE="${1:-}" ;;
        --version) shift; VERSION="${1:-0.1.0}" ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

if [ -z "$SIGN_ID" ] || [ -z "$NOTARY_PROFILE" ]; then
    echo "usage: $0 --sign \"Developer ID Application: ...\" --profile \"<notarytool-profile>\"" >&2
    exit 2
fi

"$ROOT/build.sh" --release --sign "$SIGN_ID" --dmg

APP="$ROOT/build/vDroid.app"
DMG="$ROOT/build/vDroid-$VERSION.dmg"

echo "==> Signing DMG: $DMG"
codesign --force --sign "$SIGN_ID" --timestamp "$DMG"

echo "==> Submitting to Apple Notary Service (profile: $NOTARY_PROFILE)"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait

echo "==> Stapling notarization ticket"
xcrun stapler staple "$APP"
xcrun stapler staple "$DMG"

echo "==> Assessing Gatekeeper acceptance"
spctl --assess --type execute --verbose "$APP"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"

echo "==> Notarized release ready: $DMG"
