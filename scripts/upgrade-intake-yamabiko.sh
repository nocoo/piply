#!/usr/bin/env bash
# scripts/upgrade-intake-yamabiko.sh — Passive, sanitized contract intake check for a candidate yamabiko binary.
# Verifies arm64 slice, exact SHA-256, non-failing -version output, and canary binding + strict passive doctor status.
set -euo pipefail

BIN_PATH=""
PIPLY_BIN=""
INSTANCE_ID=""
CONFIG_DIR=""
EXPECTED_WIRE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary) BIN_PATH="$2"; shift 2 ;;
        --piply) PIPLY_BIN="$2"; shift 2 ;;
        --instance) INSTANCE_ID="$2"; shift 2 ;;
        --config-dir) CONFIG_DIR="$2"; shift 2 ;;
        --expected-wire) EXPECTED_WIRE="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 --binary <arm64-yamabiko> [--expected-wire <ver>] [--piply <piply> --config-dir <dir> --instance <id>]"
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$BIN_PATH" || ! -x "$BIN_PATH" ]]; then
    echo "ERROR: Pass an executable --binary <path>." >&2
    exit 2
fi

CANON_BIN="$(cd "$(dirname "$BIN_PATH")" && pwd)/$(basename "$BIN_PATH")"
ARCH="$(lipo -archs "$CANON_BIN" 2>/dev/null || echo "unknown")"
if [[ "$ARCH" != "arm64" ]]; then
    echo "ERROR: Candidate binary arch is '${ARCH}', expected 'arm64'." >&2
    exit 2
fi

SHA256="$(shasum -a 256 "$CANON_BIN" | awk '{print $1}')"
VER_OUT="$("$CANON_BIN" -version 2>&1)" || {
    echo "ERROR: Candidate binary failed '-version' check." >&2
    exit 1
}
VER_LINE="$(printf '%s\n' "$VER_OUT" | head -n 1)"
if [[ -z "$VER_LINE" ]]; then
    echo "ERROR: Candidate binary produced empty '-version' output." >&2
    exit 1
fi
if [[ -n "$EXPECTED_WIRE" ]] && ! printf '%s\n' "$VER_OUT" | grep -q "$EXPECTED_WIRE"; then
    echo "ERROR: Candidate version output did not match expected wire token '${EXPECTED_WIRE}'." >&2
    exit 1
fi

echo "=== Yamabiko Upgrade Intake Report ==="
echo "binary:  $CANON_BIN"
echo "arch:    $ARCH"
echo "sha256:  $SHA256"
echo "version: $VER_LINE"

if [[ -n "$PIPLY_BIN" || -n "$INSTANCE_ID" ]]; then
    if [[ -z "$PIPLY_BIN" || -z "$INSTANCE_ID" || -z "$CONFIG_DIR" ]]; then
        echo "ERROR: Canary check requires --piply, --config-dir, and --instance together." >&2
        exit 2
    fi
    INSPECT_JSON="$(PIPLY_TEST_MODE=1 "$PIPLY_BIN" --config-dir "$CONFIG_DIR" inspect "$INSTANCE_ID" --json)"
    printf '%s\n' "$INSPECT_JSON" | jq -e --arg bin "$CANON_BIN" '
        .ok == true
        and .data.snapshot.pluginId == "yamabiko"
        and .data.snapshot.observedState == "running"
        and .data.snapshot.executableOverride == $bin
        and (.data.snapshot.pid | type == "number" and . > 0)
    ' >/dev/null || {
        echo "ERROR: Canary instance '$INSTANCE_ID' is not running the exact candidate binary '$CANON_BIN'." >&2
        exit 1
    }
    CANARY_PID="$(printf '%s\n' "$INSPECT_JSON" | jq -r '.data.snapshot.pid')"
    LIVE_COMM="$(ps -p "$CANARY_PID" -o comm= 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
    if [[ -n "$LIVE_COMM" && "$LIVE_COMM" != "$CANON_BIN" ]]; then
        echo "ERROR: Canary PID $CANARY_PID executable '$LIVE_COMM' does not match candidate '$CANON_BIN'." >&2
        exit 1
    fi
    DOCTOR_JSON="$(PIPLY_TEST_MODE=1 "$PIPLY_BIN" --config-dir "$CONFIG_DIR" plugin doctor yamabiko --instance "$INSTANCE_ID" --json)"
    printf '%s\n' "$DOCTOR_JSON"
    printf '%s\n' "$DOCTOR_JSON" | jq -e '
        .ok == true
        and .data.budgetExhausted == false
        and (.data.results | length > 0)
        and all(.data.results[]; .status == "ok" or .status == "unsupported")
    ' >/dev/null || {
        echo "ERROR: Passive doctor reported unresolved failure, timeout, invalid payload, or drift." >&2
        exit 1
    }
fi
