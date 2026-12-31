#!/usr/bin/env bash
# scripts/build.sh — Assemble arm64 Piply.app bundle from stripped SPM release binaries.
# Usage:
#   ./scripts/build.sh [--prebuilt-dir <dir>] [--sign "<identity>"] [--no-sign]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

PREBUILT_DIR=""
SIGN_IDENTITY=""
NO_SIGN=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prebuilt-dir)
            PREBUILT_DIR="$2"
            shift 2
            ;;
        --sign)
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        --no-sign)
            NO_SIGN=1
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

BUILD_DIR="$PROJECT_DIR/build"
RELEASE_DIR="$BUILD_DIR/release"
APP_BUNDLE="$RELEASE_DIR/Piply.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

if [[ -n "$PREBUILT_DIR" ]]; then
    APP_BIN="$PREBUILT_DIR/PiplyApp"
    CLI_BIN="$PREBUILT_DIR/piply"
    PLUGINS_DIR="$PREBUILT_DIR/Resources/Plugins"
    test -f "$APP_BIN" || { echo "ERROR: Missing PiplyApp at $APP_BIN" >&2; exit 1; }
    test -f "$CLI_BIN" || { echo "ERROR: Missing piply at $CLI_BIN" >&2; exit 1; }
    test -d "$PLUGINS_DIR" || { echo "ERROR: Missing Plugins at $PLUGINS_DIR" >&2; exit 1; }
    cp "$APP_BIN" "$MACOS_DIR/PiplyApp"
    cp "$CLI_BIN" "$MACOS_DIR/piply"
    cp -R "$PLUGINS_DIR" "$RESOURCES_DIR/Plugins"
else
    swift build -c release --arch arm64 --product PiplyApp \
        -Xswiftc -Osize -Xswiftc -gnone -Xswiftc -cross-module-optimization \
        -Xcc -Oz \
        -Xlinker -dead_strip -Xlinker -exported_symbol -Xlinker _main \
        --package-path "$PROJECT_DIR"
    BIN_DIR="$(swift build -c release --arch arm64 --package-path "$PROJECT_DIR" --show-bin-path)"
    test -f "$BIN_DIR/PiplyApp" || { echo "ERROR: Missing PiplyApp at $BIN_DIR/PiplyApp" >&2; exit 1; }
    cp "$BIN_DIR/PiplyApp" "$MACOS_DIR/PiplyApp"
    xcrun clang -arch arm64 -Oz -mmacosx-version-min=14.0 -Wl,-dead_strip \
        -o "$MACOS_DIR/piply" "$SCRIPT_DIR/piply-shim.c"
    strip "$MACOS_DIR/PiplyApp" "$MACOS_DIR/piply"
    cp -R "$PROJECT_DIR/Sources/PiplyCore/Resources/Plugins" "$RESOURCES_DIR/Plugins"
fi

cp "$PROJECT_DIR/Sources/PiplyApp/Resources/Logo.png" "$RESOURCES_DIR/Logo.png"
cmp "$PROJECT_DIR/logo.png" "$RESOURCES_DIR/Logo.png"
chmod +x "$MACOS_DIR/PiplyApp" "$MACOS_DIR/piply"

for bin_check in "$MACOS_DIR/PiplyApp" "$MACOS_DIR/piply"; do
    arch_out="$(lipo -archs "$bin_check")"
    if [[ "$arch_out" != "arm64" ]]; then
        echo "ERROR: Expected arm64-only binary at $bin_check, got '$arch_out'" >&2
        exit 1
    fi
    minos_info="$(otool -l "$bin_check" | grep -A3 LC_BUILD_VERSION || true)"
    if ! grep -q "minos 14.0" <<< "$minos_info"; then
        echo "ERROR: Expected minos 14.0 at $bin_check" >&2
        exit 1
    fi
done

swift "$SCRIPT_DIR/make-icon.swift" "$RESOURCES_DIR/AppIcon.icns"
swift - "$RESOURCES_DIR/AppIcon.icns" <<'SWIFT'
import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
    fputs("ERROR: Failed to open AppIcon.icns\n", stderr)
    exit(1)
}
let count = CGImageSourceGetCount(src)
let validAlpha: Set<CGImageAlphaInfo> = [.first, .last, .premultipliedFirst, .premultipliedLast]
var sizes = Set<Int>()
for idx in 0..<count {
    guard let img = CGImageSourceCreateImageAtIndex(src, idx, nil),
          img.width > 0, img.width == img.height,
          validAlpha.contains(img.alphaInfo),
          img.colorSpace?.model == .rgb else {
        fputs("ERROR: Failed to decode valid RGBA ICNS frame \(idx)\n", stderr)
        exit(1)
    }
    sizes.insert(img.width)
}
let required: Set<Int> = [16, 32, 64, 128, 256, 512, 1024]
guard required.isSubset(of: sizes) else {
    fputs("ERROR: Missing required ICNS sizes (got \(sizes.sorted()))\n", stderr)
    exit(1)
}
SWIFT

VERSION_STR="$(tr -d '[:space:]' < "$PROJECT_DIR/VERSION")"
TMP_CFG="$(mktemp -d /tmp/piply-bld-XXXXXX)"
trap 'rm -rf "$TMP_CFG"' EXIT
chmod 700 "$TMP_CFG"
CLI_BANNER="$(PIPLY_TEST_MODE=1 "$MACOS_DIR/piply" --config-dir "$TMP_CFG" --version | tr -d '\r\n')"
if [[ "$CLI_BANNER" != "piply ${VERSION_STR}" ]]; then
    echo "ERROR: CLI version '${CLI_BANNER}' does not match VERSION '${VERSION_STR}'" >&2
    exit 1
fi

cp "$PROJECT_DIR/Sources/PiplyApp/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION_STR}" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${VERSION_STR}" "$CONTENTS_DIR/Info.plist"
plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null

if [[ "$NO_SIGN" -eq 0 ]]; then
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        echo "ERROR: ad-hoc '-' signing is forbidden; pass a valid certificate or --no-sign." >&2
        exit 1
    fi
    if [[ -z "$SIGN_IDENTITY" ]]; then
        MATCHES="$(security find-identity -v -p codesigning | grep -E '"Apple Development:' || true)"
        MATCH_COUNT="$(printf '%s\n' "$MATCHES" | sed '/^$/d' | wc -l | tr -d ' ')"
        if [[ "$MATCH_COUNT" -ne 1 ]]; then
            echo "ERROR: Specify --sign \"<identity>\" or --no-sign (found ${MATCH_COUNT} candidate identities)" >&2
            exit 1
        fi
        SIGN_IDENTITY="$(printf '%s\n' "$MATCHES" | sed -E 's/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}).*/\1/')"
    fi
    ENTITLEMENTS="$PROJECT_DIR/Sources/PiplyApp/Resources/PiplyApp.entitlements"
    TIMESTAMP_FLAG="--timestamp"
    if ! codesign --force --options runtime \
        --sign "$SIGN_IDENTITY" \
        --identifier "ai.hexly.piply.cli" \
        "$TIMESTAMP_FLAG" \
        "$MACOS_DIR/piply" 2>/dev/null; then
        TIMESTAMP_FLAG="--timestamp=none"
        codesign --force --options runtime \
            --sign "$SIGN_IDENTITY" \
            --identifier "ai.hexly.piply.cli" \
            "$TIMESTAMP_FLAG" \
            "$MACOS_DIR/piply"
    fi
    codesign --force --options runtime \
        --sign "$SIGN_IDENTITY" \
        --identifier "ai.hexly.piply" \
        --entitlements "$ENTITLEMENTS" \
        "$TIMESTAMP_FLAG" \
        "$APP_BUNDLE"
    codesign --verify --deep --strict "$APP_BUNDLE"
    test "$(codesign -dvv "$MACOS_DIR/piply" 2>&1 | awk -F= '/^Identifier=/{print $2}')" = "ai.hexly.piply.cli"
    test "$(codesign -dvv "$APP_BUNDLE" 2>&1 | awk -F= '/^Identifier=/{print $2}')" = "ai.hexly.piply"
fi

echo "Built $APP_BUNDLE (PiplyApp + piply, v${VERSION_STR})"
