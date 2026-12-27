#!/bin/bash
# Pre-push gate: B1 Build + L3 Integration + L4 E2E + P1 Package + G1 Secrets on target OIDs.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:${PATH:-}"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

ZERO_OID="0000000000000000000000000000000000000000"
repo="$(git rev-parse --show-toplevel)"

oids=()
seen_commits=" "
while read -r _local_ref local_oid _remote_ref _remote_oid; do
    if [ -z "${local_oid:-}" ] || [ "$local_oid" = "$ZERO_OID" ]; then
        continue
    fi
    commit_oid="$(git -C "$repo" rev-parse "${local_oid}^{commit}")"
    case "$seen_commits" in
        *" $commit_oid "*)
            echo "Pre-push: skipping duplicate commit $commit_oid."
            continue
            ;;
    esac
    seen_commits="${seen_commits}${commit_oid} "
    oids+=("$commit_oid")
done

if [ ${#oids[@]} -eq 0 ]; then
    echo "Pre-push: delete-only push, skipping."
    exit 0
fi

snapshot=""
cleanup() {
    if [ -n "${snapshot:-}" ]; then
        rm -rf "$snapshot"
        snapshot=""
    fi
}
trap cleanup EXIT

for oid in "${oids[@]}"; do
    echo "=== Pre-push: commit $oid ==="
    snapshot="$(mktemp -d /tmp/piply-push-XXXXXX)"
    git -C "$repo" archive "$oid" | tar -x -C "$snapshot"

    pushd "$snapshot" >/dev/null
    echo "[G1] gitleaks dir scan"
    gitleaks dir . --no-banner --redact

    echo "[B1] release build + strip + staging + size check"
    swift build -c release --arch arm64 --product PiplyApp \
        -Xswiftc -Osize -Xswiftc -gnone -Xswiftc -cross-module-optimization \
        -Xcc -Oz \
        -Xlinker -dead_strip -Xlinker -exported_symbol -Xlinker _main
    BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
    rm -rf b1-bins && mkdir -p b1-bins/Resources
    cp "${BIN_DIR}/PiplyApp" b1-bins/PiplyApp
    xcrun clang -arch arm64 -Oz -mmacosx-version-min=14.0 -Wl,-dead_strip \
        -o b1-bins/piply scripts/piply-shim.c
    strip b1-bins/PiplyApp b1-bins/piply
    chmod +x b1-bins/PiplyApp b1-bins/piply
    cp -R Sources/PiplyCore/Resources/Plugins b1-bins/Resources/Plugins
    app_size="$(stat -f%z b1-bins/PiplyApp)"
    test "$app_size" -lt 8000000

    echo "[L3] integration tests"
    PIPLY_TEST_MODE=1 swift test --filter PiplyIntegrationTests

    echo "[L4] black-box E2E against B1 binary"
    PIPLY_TEST_MODE=1 PIPLY_BIN="${snapshot}/b1-bins/piply" swift test --filter PiplyE2ETests

    echo "[P1] package Piply.app + plist + arch + size check"
    bash "$snapshot/scripts/build.sh" --prebuilt-dir "${snapshot}/b1-bins" --no-sign
    APP="build/release/Piply.app"
    PLIST="${APP}/Contents/Info.plist"
    VERSION_STR="$(tr -d '[:space:]' < VERSION)"
    plutil -lint "$PLIST"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")" = "PiplyApp"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")" = "ai.hexly.piply"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")" = "$VERSION_STR"
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")" = "14.0"
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$PLIST")" = "true"
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSArchitecturePriority:0' "$PLIST")" = "arm64"
    test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$PLIST")" = "AppIcon"
    test -f "${APP}/Contents/Resources/AppIcon.icns"
    test -f "${APP}/Contents/Resources/Plugins/yamabiko/manifest.json"
    test -f "${APP}/Contents/Resources/Plugins/ssh-socks/manifest.json"
    test "$(lipo -archs "${APP}/Contents/MacOS/PiplyApp")" = "arm64"
    test "$(lipo -archs "${APP}/Contents/MacOS/piply")" = "arm64"
    bundle_bytes="$(find "$APP" -type f -exec stat -f%z {} + | awk '{sum+=$1} END {print sum+0}')"
    test "$bundle_bytes" -lt 8000000
    tmp_cfg="$(mktemp -d /tmp/piply-p1-XXXXXX)"
    chmod 700 "$tmp_cfg"
    app_abs="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
    test "$(cd /tmp && env -u PIPLY_TEST_PLUGINS_DIR PIPLY_TEST_MODE=1 "${app_abs}/Contents/MacOS/piply" --config-dir "$tmp_cfg" --version | tr -d '\r\n')" = "piply ${VERSION_STR}"
    (cd /tmp && env -u PIPLY_TEST_PLUGINS_DIR PIPLY_TEST_MODE=1 "${app_abs}/Contents/MacOS/piply" --config-dir "$tmp_cfg" --skill >/dev/null)
    (cd /tmp && env -u PIPLY_TEST_PLUGINS_DIR PIPLY_TEST_MODE=1 "${app_abs}/Contents/MacOS/piply" --config-dir "$tmp_cfg" plugin list --json) | jq -e '.ok == true and (.data | map(.id) | index("yamabiko") != null and index("ssh-socks") != null)' >/dev/null
    rm -rf "$tmp_cfg"
    popd >/dev/null
    cleanup
done

echo "Pre-push passed: B1 L3 L4 P1 G1"
