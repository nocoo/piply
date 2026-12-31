#!/usr/bin/env bash
# scripts/verify-bundle-smoke.sh — Shared P1/pre-push packaged bundle smoke verification.
# Resolves the .app bundle to an absolute path before switching to a foreign working directory
# with PIPLY_TEST_PLUGINS_DIR explicitly cleared.
# Usage: bash scripts/verify-bundle-smoke.sh <path-to-Piply.app> <expected-version>
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <path-to-Piply.app> <expected-version>" >&2
    exit 2
fi

APP_ARG="$1"
VERSION_STR="$2"
APP_ABS="$(cd "$(dirname "$APP_ARG")" && pwd)/$(basename "$APP_ARG")"
PLIST="${APP_ABS}/Contents/Info.plist"
APP_BIN="${APP_ABS}/Contents/MacOS/PiplyApp"
CLI_BIN="${APP_ABS}/Contents/MacOS/piply"

test -x "$APP_BIN"
test -x "$CLI_BIN"
plutil -lint "$PLIST"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")" = "PiplyApp"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")" = "ai.hexly.piply"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")" = "$VERSION_STR"
test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")" = "14.0"
test "$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$PLIST")" = "true"
test "$(/usr/libexec/PlistBuddy -c 'Print :LSArchitecturePriority:0' "$PLIST")" = "arm64"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$PLIST")" = "AppIcon"
test -f "${APP_ABS}/Contents/Resources/AppIcon.icns"
test -f "${APP_ABS}/Contents/Resources/Logo.png"
cmp "$(dirname "${BASH_SOURCE[0]}")/../logo.png" "${APP_ABS}/Contents/Resources/Logo.png"
test -f "${APP_ABS}/Contents/Resources/Plugins/yamabiko/manifest.json"
test -f "${APP_ABS}/Contents/Resources/Plugins/ssh-socks/manifest.json"
test "$(lipo -archs "$APP_BIN")" = "arm64"
test "$(lipo -archs "$CLI_BIN")" = "arm64"
grep -q "minos 14.0" <<< "$(otool -l "$APP_BIN" | grep -A3 LC_BUILD_VERSION)"
grep -q "minos 14.0" <<< "$(otool -l "$CLI_BIN" | grep -A3 LC_BUILD_VERSION)"

bundle_bytes="$(find "$APP_ABS" -type f -exec stat -f%z {} + | awk '{sum+=$1} END {print sum+0}')"
test "$bundle_bytes" -lt 8000000

TMP_CFG="$(mktemp -d /tmp/piply-p1-XXXXXX)"
FOREIGN_CWD="$(mktemp -d /tmp/piply-cwd-XXXXXX)"
trap 'rm -rf "$TMP_CFG" "$FOREIGN_CWD"' EXIT
chmod 700 "$TMP_CFG"

ver_out="$(cd "$FOREIGN_CWD" && env -u PIPLY_TEST_PLUGINS_DIR PIPLY_TEST_MODE=1 "$CLI_BIN" --config-dir "$TMP_CFG" --version | tr -d '\r\n')"
test "$ver_out" = "piply ${VERSION_STR}"
(cd "$FOREIGN_CWD" && env -u PIPLY_TEST_PLUGINS_DIR PIPLY_TEST_MODE=1 "$CLI_BIN" --config-dir "$TMP_CFG" --skill >/dev/null)
(cd "$FOREIGN_CWD" && env -u PIPLY_TEST_PLUGINS_DIR PIPLY_TEST_MODE=1 "$CLI_BIN" --config-dir "$TMP_CFG" plugin list --json) \
    | jq -e '.ok == true and (.data | map(.id) | index("yamabiko") != null and index("ssh-socks") != null)' >/dev/null
