#!/bin/bash
# Builds a universal (arm64 + x86_64), signed ShellGuard.dmg.
#
# To notarize, store the credentials once (prompts for an app-specific password):
#   xcrun notarytool store-credentials shellguard --apple-id <id> --team-id <team>
# and run:
#   NOTARY_PROFILE=shellguard scripts/build-dmg.sh
#
# The CLI is built from source and bundled into the app. By default it is
# expected next to this repo; set CLI_DIR to use another checkout:
#   git clone https://github.com/s4e-io/shellguard ../shellguard
#
# OUT_DIR overrides the output folder (default: dist/).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLI_DIR="${CLI_DIR:-$ROOT_DIR/../shellguard}"
if [ ! -d "$CLI_DIR/cmd/shellguard" ]; then
    echo "ERROR: ShellGuard CLI source not found at $CLI_DIR." >&2
    echo "  Clone https://github.com/s4e-io/shellguard next to this repo, or set CLI_DIR." >&2
    exit 1
fi

PRODUCT_NAME="ShellGuard"
APP_NAME="${PRODUCT_NAME}.app"
DMG_NAME="${PRODUCT_NAME}.dmg"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/dist}"
WORK_DIR="$(mktemp -d)"
STAGING_DIR="$WORK_DIR/staging"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "→ Building Go CLI..."
cd "$CLI_DIR"
for arch in arm64 amd64; do
    CGO_ENABLED=0 GOOS=darwin GOARCH=$arch go build -o "$WORK_DIR/shellguard-$arch" ./cmd/shellguard/
done
lipo -create -output "$WORK_DIR/shellguard" "$WORK_DIR/shellguard-arm64" "$WORK_DIR/shellguard-amd64"

echo "→ Building Swift UI..."
cd "$ROOT_DIR"
# From the macOS 27 SDK on, SwiftUI's @State is a macro whose plugin ships only
# with Xcode. With just the Command Line Tools, build against the macOS 26 SDK.
SDK_ARGS=()
DEV_DIR="$(xcode-select -p)"
if [[ "$DEV_DIR" == */CommandLineTools ]]; then
    SDK="$DEV_DIR/SDKs/MacOSX26.sdk"
    if [ ! -d "$SDK" ]; then
        echo "ERROR: install Xcode, or Command Line Tools that include the macOS 26 SDK." >&2
        exit 1
    fi
    SDK_ARGS=(--sdk "$(cd "$SDK" && pwd -P)")
    echo "  Xcode not selected, using ${SDK_ARGS[1]}"
fi

# Separate scratch paths let both architectures build at the same time.
build_ui() {
    swift build -c release --triple "$1-apple-macosx14.0" --scratch-path ".build/dmg-$1" ${SDK_ARGS[@]+"${SDK_ARGS[@]}"} "${@:2}"
}
build_ui arm64 > "$WORK_DIR/ui-arm64.log" 2>&1 & ARM_PID=$!
build_ui x86_64 > "$WORK_DIR/ui-x86_64.log" 2>&1 & X86_PID=$!
wait $ARM_PID || { cat "$WORK_DIR/ui-arm64.log"; wait $X86_PID || true; exit 1; }
wait $X86_PID || { cat "$WORK_DIR/ui-x86_64.log"; exit 1; }
UI_BINARIES=()
for arch in arm64 x86_64; do
    UI_BINARIES+=("$(build_ui $arch --show-bin-path)/ShellGuardUIApp")
done
lipo -create -output "$WORK_DIR/ShellGuardUIApp" "${UI_BINARIES[@]}"

echo "→ Assembling app bundle..."
mkdir -p "$STAGING_DIR/$APP_NAME/Contents/MacOS"
mkdir -p "$STAGING_DIR/$APP_NAME/Contents/Resources"

# Binaries
cp "$WORK_DIR/ShellGuardUIApp" "$STAGING_DIR/$APP_NAME/Contents/MacOS/ShellGuardUIApp"
cp "$WORK_DIR/shellguard"            "$STAGING_DIR/$APP_NAME/Contents/MacOS/shellguard"
chmod +x "$STAGING_DIR/$APP_NAME/Contents/MacOS/ShellGuardUIApp"
chmod +x "$STAGING_DIR/$APP_NAME/Contents/MacOS/shellguard"

# Info.plist
cp "$ROOT_DIR/Info.plist" "$STAGING_DIR/$APP_NAME/Contents/Info.plist"

# App icon (AppIcon.icns → Contents/Resources/)
ICON_SRC="$ROOT_DIR/Resources/AppIcon.icns"
if [ -f "$ICON_SRC" ]; then
    cp "$ICON_SRC" "$STAGING_DIR/$APP_NAME/Contents/Resources/AppIcon.icns"
    echo "  Icon copied ✓"
else
    echo "  WARNING: AppIcon.icns not found at $ICON_SRC"
fi

# /Applications symlink for DMG drag-install
ln -sf /Applications "$STAGING_DIR/Applications"

echo "→ Signing app bundle..."
ENTITLEMENTS="$ROOT_DIR/ShellGuardUIApp-dmg.entitlements"

# Use Developer ID if available, otherwise fall back to ad-hoc
# Select by hash: two certificates with the same name make the name ambiguous.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ && !id {id=$2} END {print id}')

if [ -n "$IDENTITY" ]; then
    echo "  Using Developer ID: $IDENTITY"
    # Sign the Go CLI binary first (no entitlements needed)
    codesign --force --timestamp --options runtime \
        --sign "$IDENTITY" \
        "$STAGING_DIR/$APP_NAME/Contents/MacOS/shellguard"
    echo "  CLI binary signed ✓"
    # Sign the full app bundle with entitlements
    codesign --force --timestamp \
        --sign "$IDENTITY" \
        --entitlements "$ENTITLEMENTS" \
        --options runtime \
        "$STAGING_DIR/$APP_NAME"
    echo "  App bundle signed ✓"
else
    echo "  No Developer ID found — using ad-hoc signing"
    codesign --deep --force --sign - "$STAGING_DIR/$APP_NAME"
    echo "  Signed (ad-hoc)"
fi

echo "→ Creating DMG..."
mkdir -p "$OUT_DIR"
rm -f "$OUT_DIR/$DMG_NAME"

# Strip quarantine/provenance extended attributes that codesign adds to binaries
# in /tmp: these cause hdiutil to fail with "Operation not permitted" when it
# tries to read the app bundle via a temporary volume mount. The code signature
# itself is embedded in the binary and is not affected by stripping xattrs.
xattr -cr "$STAGING_DIR/$APP_NAME"

hdiutil create \
    -volname "$PRODUCT_NAME" \
    -srcfolder "$STAGING_DIR" \
    -ov -format UDZO \
    -o "$OUT_DIR/$DMG_NAME"

NOTARIZED=no
if [ -n "$IDENTITY" ]; then
    echo "→ Signing DMG..."
    codesign --timestamp --sign "$IDENTITY" "$OUT_DIR/$DMG_NAME"

    if [ -n "${NOTARY_PROFILE:-}" ]; then
        echo "→ Notarizing DMG (this takes a few minutes)..."
        xcrun notarytool submit "$OUT_DIR/$DMG_NAME" --keychain-profile "$NOTARY_PROFILE" --wait
        # Fails when Apple rejected the submission: no ticket exists to staple.
        xcrun stapler staple "$OUT_DIR/$DMG_NAME"
        spctl -a -t open --context context:primary-signature -v "$OUT_DIR/$DMG_NAME"
        NOTARIZED=yes
    fi
fi

echo ""
echo "✓ Done: $OUT_DIR/$DMG_NAME"
if [ "$NOTARIZED" = no ]; then
    echo "⚠ NOT NOTARIZED: macOS blocks this DMG on other Macs. Do not distribute it." >&2
    echo "  See the top of this script for how to notarize." >&2
fi
