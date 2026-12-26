#!/usr/bin/env bash
# scripts/upgrade-intake-yamabiko.sh — Passive, sanitized contract intake check for a candidate yamabiko binary.
# Never emits raw payloads or private config values; only inspects binary digest, version, and passiveRead endpoints.
set -euo pipefail

BIN_PATH=""
PIPLY_BIN=""
INSTANCE_ID=""
CONFIG_DIR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary) BIN_PATH="$2"; shift 2 ;;
        --piply) PIPLY_BIN="$2"; shift 2 ;;
        --instance) INSTANCE_ID="$2"; shift 2 ;;
        --config-dir) CONFIG_DIR="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 --binary <arm64-yamabiko-path> [--piply <piply-bin>] [--config-dir <dir>] [--instance <id>]"
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$BIN_PATH" || ! -x "$BIN_PATH" ]]; then
    echo "ERROR: Pass an executable --binary <path>." >&2
    exit 2
fi

ARCH="$(lipo -archs "$BIN_PATH" 2>/dev/null || echo "unknown")"
if [[ "$ARCH" != "arm64" ]]; then
    echo "ERROR: Candidate binary arch is '${ARCH}', expected 'arm64'." >&2
    exit 2
fi

SHA256="$(shasum -a 256 "$BIN_PATH" | awk '{print $1}')"
VER_LINE="$("$BIN_PATH" -version 2>&1 | head -n 1 || true)"

echo "=== Yamabiko Upgrade Intake Report ==="
echo "binary:  $BIN_PATH"
echo "arch:    $ARCH"
echo "sha256:  $SHA256"
echo "version: $VER_LINE"

if [[ -n "$PIPLY_BIN" && -n "$INSTANCE_ID" ]]; then
    ARGS=(plugin doctor yamabiko --instance "$INSTANCE_ID" --json)
    if [[ -n "$CONFIG_DIR" ]]; then
        ARGS=(--config-dir "$CONFIG_DIR" "${ARGS[@]}")
    fi
    "$PIPLY_BIN" "${ARGS[@]}"
fi
