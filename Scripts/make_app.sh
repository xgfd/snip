#!/bin/bash
# Build Snip and wrap the executable in a macOS .app bundle.
#
# TCC (Screen Recording / Accessibility) grants are bound to the code signature.
# Ad-hoc signing ("-") produces a new identity on every build, so macOS will ask
# for permission again each time. To keep grants stable across rebuilds, create a
# self-signed code-signing certificate once in Keychain Access and export its name:
#
#   SNIP_SIGN_IDENTITY="Snip Dev" ./Scripts/make_app.sh
#
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd -P)"

CONFIG=${CONFIG:-release}
if [ -z "${SNIP_SIGN_IDENTITY:-}" ]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep '"Snip"' >/dev/null; then
        IDENTITY="Snip"
    else
        IDENTITY="-"
    fi
else
    IDENTITY="$SNIP_SIGN_IDENTITY"
fi

APP="dist/Snip.app"
BUILD_ARGS=(
    -c "$CONFIG"
    --product Snip
    -Xswiftc -file-prefix-map -Xswiftc "${REPO_ROOT}/Sources=Sources"
)

swift build "${BUILD_ARGS[@]}"
BIN="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)/Snip"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Snip"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [ "$CONFIG" = "release" ]; then
    strip "$APP/Contents/MacOS/Snip"
fi

codesign --force --deep --options runtime --entitlements Resources/Snip.entitlements --sign "$IDENTITY" "$APP"

echo "built $APP  (config: $CONFIG, signed with: $IDENTITY)"
echo "run: open $APP"
