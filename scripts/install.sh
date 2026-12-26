#!/usr/bin/env bash
# scripts/install.sh — Build and install Piply.app to /Applications (optional launch).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
NO_LAUNCH=0
BUILD_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-launch)
            NO_LAUNCH=1
            shift
            ;;
        *)
            BUILD_ARGS+=("$1")
            shift
            ;;
    esac
done

bash "$SCRIPT_DIR/build.sh" "${BUILD_ARGS[@]}"
rm -rf /Applications/Piply.app
cp -R "$PROJECT_DIR/build/release/Piply.app" /Applications/Piply.app
echo "Installed /Applications/Piply.app"

if [[ "$NO_LAUNCH" -eq 0 ]]; then
    open /Applications/Piply.app
fi
