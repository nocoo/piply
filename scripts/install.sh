#!/usr/bin/env bash
# scripts/install.sh — Build, validate, and atomically install Piply.app to destination directory.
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
BACKUP_APP="${DEST_DIR%/}/.Piply.app.backup.$$"

cleanup() {
    rm -rf "$STAGING_APP" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$DEST_DIR"
rm -rf "$STAGING_APP" "$BACKUP_APP"
cp -R "$SOURCE_APP" "$STAGING_APP"

# Validate staged bundle completely before touching existing install.
plutil -lint "$STAGING_APP/Contents/Info.plist" >/dev/null
test "$(lipo -archs "$STAGING_APP/Contents/MacOS/PiplyApp")" = "arm64"
test "$(lipo -archs "$STAGING_APP/Contents/MacOS/piply")" = "arm64"
test -f "$STAGING_APP/Contents/Resources/AppIcon.icns"
test -f "$STAGING_APP/Contents/Resources/Plugins/yamabiko/manifest.json"
test -f "$STAGING_APP/Contents/Resources/Plugins/ssh-socks/manifest.json"

if [[ -e "$TARGET_APP" ]]; then
    mv "$TARGET_APP" "$BACKUP_APP"
fi

if mv "$STAGING_APP" "$TARGET_APP"; then
    rm -rf "$BACKUP_APP" 2>/dev/null || true
else
    if [[ -e "$BACKUP_APP" ]]; then
        mv "$BACKUP_APP" "$TARGET_APP" || true
    fi
    echo "ERROR: Atomic install failed; restored previous bundle." >&2
    exit 1
fi

echo "Installed $TARGET_APP"

if [[ "$NO_LAUNCH" -eq 0 ]]; then
    open "$TARGET_APP"
fi
