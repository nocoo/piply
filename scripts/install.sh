#!/usr/bin/env bash
# scripts/install.sh — Build, validate, and atomically install Piply.app using Darwin RENAME_SWAP.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
NO_LAUNCH=0
DEST_DIR="/Applications"
BUILD_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-launch)
            NO_LAUNCH=1
            shift
            ;;
        --dest-dir)
            DEST_DIR="$2"
            shift 2
            ;;
        *)
            BUILD_ARGS+=("$1")
            shift
            ;;
    esac
done

bash "$SCRIPT_DIR/build.sh" "${BUILD_ARGS[@]}"

SOURCE_APP="$PROJECT_DIR/build/release/Piply.app"
TARGET_APP="${DEST_DIR%/}/Piply.app"
STAGING_APP="${DEST_DIR%/}/.Piply.app.staging.$$"

cleanup() {
    rm -rf "$STAGING_APP" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$DEST_DIR"
rm -rf "$STAGING_APP"
cp -R "$SOURCE_APP" "$STAGING_APP"

# Validate staged bundle completely before replacing any existing installation.
plutil -lint "$STAGING_APP/Contents/Info.plist" >/dev/null
test "$(lipo -archs "$STAGING_APP/Contents/MacOS/PiplyApp")" = "arm64"
test "$(lipo -archs "$STAGING_APP/Contents/MacOS/piply")" = "arm64"
grep -q "minos 14.0" <<< "$(otool -l "$STAGING_APP/Contents/MacOS/PiplyApp" | grep -A3 LC_BUILD_VERSION)"
grep -q "minos 14.0" <<< "$(otool -l "$STAGING_APP/Contents/MacOS/piply" | grep -A3 LC_BUILD_VERSION)"
test -f "$STAGING_APP/Contents/Resources/AppIcon.icns"
test -f "$STAGING_APP/Contents/Resources/Plugins/yamabiko/manifest.json"
test -f "$STAGING_APP/Contents/Resources/Plugins/ssh-socks/manifest.json"

if [[ -e "$TARGET_APP" ]]; then
    # Single-syscall Darwin RENAME_SWAP: TARGET_APP is never absent even on sudden interruption.
    swift - "$STAGING_APP" "$TARGET_APP" <<'SWIFT'
import Darwin
import Foundation

let staged = CommandLine.arguments[1]
let target = CommandLine.arguments[2]
let rc = renameatx_np(AT_FDCWD, staged, AT_FDCWD, target, UInt32(RENAME_SWAP))
if rc != 0 {
    let msg = String(cString: strerror(errno))
    fputs("ERROR: Atomic RENAME_SWAP failed: \(msg)\n", stderr)
    exit(1)
}
SWIFT
    rm -rf "$STAGING_APP"
else
    mv "$STAGING_APP" "$TARGET_APP"
fi

echo "Installed $TARGET_APP"

if [[ "$NO_LAUNCH" -eq 0 ]]; then
    open "$TARGET_APP"
fi
