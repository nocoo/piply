#!/usr/bin/env bash
# scripts/upgrade-intake-yamabiko.sh — Passive, sanitized contract intake check for a candidate yamabiko binary.
# Default mode requires full isolated canary acceptance against scripts/contracts/yamabiko-v1.json.
# Pass --inspect-only to collect arm64/SHA-256/-version metadata without approving L2 writes.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONTRACT_PATH="${SCRIPT_DIR}/contracts/yamabiko-v1.json"

BIN_PATH=""
PIPLY_BIN=""
INSTANCE_ID=""
CONFIG_DIR=""
EXPECTED_WIRE=""
INSPECT_ONLY=0
ACCEPTANCE_OUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --binary) BIN_PATH="$2"; shift 2 ;;
        --piply) PIPLY_BIN="$2"; shift 2 ;;
        --instance) INSTANCE_ID="$2"; shift 2 ;;
        --config-dir) CONFIG_DIR="$2"; shift 2 ;;
        --expected-wire) EXPECTED_WIRE="$2"; shift 2 ;;
        --contract) CONTRACT_PATH="$2"; shift 2 ;;
        --acceptance-out) ACCEPTANCE_OUT="$2"; shift 2 ;;
        --inspect-only) INSPECT_ONLY=1; shift ;;
        -h|--help)
            echo "Usage: $0 --binary <arm64-yamabiko> --expected-wire <ver> --piply <piply> --config-dir <dir> --instance <id> [--contract <path>] [--acceptance-out <path>]"
            echo "       $0 --inspect-only --binary <arm64-yamabiko> [--expected-wire <ver>]"
            exit 0
            ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$BIN_PATH" || ! -x "$BIN_PATH" ]]; then
    echo "ERROR: Pass an executable --binary <path>." >&2
    exit 2
fi

CANON_BIN="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$BIN_PATH")"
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
VER_LINE="$(printf '%s\n' "$VER_OUT" | head -n 1 | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
if [[ -z "$VER_LINE" ]]; then
    echo "ERROR: Candidate binary produced empty '-version' output." >&2
    exit 1
fi

check_exact_wire() {
    local wire="$1"
    python3 - "$VER_LINE" "$wire" <<'PY'
import re, sys
line, expected = sys.argv[1], sys.argv[2]
tokens = [t.strip(",;:()[]{}") for t in re.split(r"\s+", line) if t]
matched = any(t == expected or t == f"v{expected}" or t.endswith(f"={expected}") for t in tokens)
sys.exit(0 if matched else 1)
PY
}

if [[ -n "$EXPECTED_WIRE" ]]; then
    if ! check_exact_wire "$EXPECTED_WIRE"; then
        echo "ERROR: Version header '${VER_LINE}' does not contain exact wire version token '${EXPECTED_WIRE}'." >&2
        exit 1
    fi
fi

echo "=== Yamabiko Upgrade Intake Report ==="
echo "binary:  $CANON_BIN"
echo "arch:    $ARCH"
echo "sha256:  $SHA256"
echo "version: $VER_LINE"

if [[ "$INSPECT_ONLY" -eq 1 ]]; then
    echo "status:  metadata_only_not_accepted (L2 writes remain unverified)"
    exit 0
fi

if [[ -z "$PIPLY_BIN" || -z "$INSTANCE_ID" || -z "$CONFIG_DIR" || -z "$EXPECTED_WIRE" ]]; then
    echo "ERROR: Acceptance mode requires --expected-wire, --piply, --config-dir, and --instance (or pass --inspect-only)." >&2
    exit 2
fi
if [[ ! -f "$CONTRACT_PATH" ]]; then
    echo "ERROR: Missing golden contract file at '$CONTRACT_PATH'." >&2
    exit 2
fi

INSPECT_JSON="$(PIPLY_TEST_MODE=1 "$PIPLY_BIN" --config-dir "$CONFIG_DIR" inspect "$INSTANCE_ID" --json)"
printf '%s\n' "$INSPECT_JSON" | jq -e --arg bin "$CANON_BIN" --arg raw "$BIN_PATH" '
    .ok == true
    and .data.snapshot.pluginId == "yamabiko"
    and .data.snapshot.observedState == "running"
    and (.data.snapshot.executableOverride == $bin or .data.snapshot.executableOverride == $raw)
    and (.data.snapshot.pid | type == "number" and . > 0)
' >/dev/null || {
    echo "ERROR: Canary instance '$INSTANCE_ID' is not running the exact candidate binary '$CANON_BIN'." >&2
    exit 1
}

CANARY_PID="$(printf '%s\n' "$INSPECT_JSON" | jq -r '.data.snapshot.pid')"
LIVE_COMM="$(ps -p "$CANARY_PID" -o comm= 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
if [[ -z "$LIVE_COMM" ]]; then
    echo "ERROR: Unable to observe live executable for canary PID $CANARY_PID." >&2
    exit 1
fi
LIVE_CANON="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$LIVE_COMM")"
if [[ "$LIVE_CANON" != "$CANON_BIN" ]]; then
    echo "ERROR: Canary PID $CANARY_PID live executable '$LIVE_CANON' does not match candidate '$CANON_BIN'." >&2
    exit 1
fi

DOCTOR_JSON="$(PIPLY_TEST_MODE=1 "$PIPLY_BIN" --config-dir "$CONFIG_DIR" plugin doctor yamabiko --instance "$INSTANCE_ID" --json)"
printf '%s\n' "$DOCTOR_JSON"

# Validate passive doctor & inspect telemetry against versioned golden contract (no all-unsupported pass).
jq -n \
    --argjson contract "$(cat "$CONTRACT_PATH")" \
    --argjson doctor "$DOCTOR_JSON" \
    --argjson inspect "$INSPECT_JSON" '
    ($doctor.ok == true)
    and ($doctor.data.budgetExhausted == false)
    and (($doctor.data.results | length) > 0)
    and (all($doctor.data.results[]; .status == "ok" or .status == "unsupported"))
    and (all($contract.requiredPassiveOperations[];
        . as $req
        | ($doctor.data.results | map(select(.operationId == $req.operationId)) | first) as $res
        | ($res != null)
        and ($res.status == "ok")
        and ($res.statusCode == $req.expectedHttpStatus)
        and (($res.contentType // "" | split(";")[0] | ascii_downcase) == $req.expectedContentType)
        and (($res.drifts | length) <= $contract.forbiddenUnresolvedDriftCount)
        and (all($req.requiredProjectedKeys[];
            . as $k
            | ($inspect.data.telemetry[$req.operationId].projected[$k] != null)
        ))
    ))
' | grep -qx "true" || {
    echo "ERROR: Canary failed golden contract validation against '$CONTRACT_PATH'." >&2
    exit 1
}

MANIFEST_SHA="$(PIPLY_TEST_MODE=1 "$PIPLY_BIN" --config-dir "$CONFIG_DIR" plugin list --json \
    | jq -r '.data | map(select(.id == "yamabiko")) | first | .manifestSHA256 // ""')"
if [[ -z "$MANIFEST_SHA" ]]; then
    echo "ERROR: Unable to read yamabiko manifestSHA256 from plugin list." >&2
    exit 1
fi

OUT_PATH="${ACCEPTANCE_OUT:-${CONFIG_DIR%/}/accepted-upgrades.json}"
GENERATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
TMP_OUT="${OUT_PATH}.tmp.$$"
jq -n \
    --arg bin "$CANON_BIN" \
    --arg sha "$SHA256" \
    --arg msha "$MANIFEST_SHA" \
    --arg wire "$EXPECTED_WIRE" \
    --arg ver "$VER_LINE" \
    --arg ts "$GENERATED_AT" '
    {
        schemaVersion: 1,
        pluginId: "yamabiko",
        candidatePath: $bin,
        candidateSHA256: $sha,
        manifestSHA256: $msha,
        wireVersion: $wire,
        versionHeader: $ver,
        l2WritesVerified: true,
        verifiedAt: $ts
    }
' > "$TMP_OUT"
chmod 600 "$TMP_OUT"
mv "$TMP_OUT" "$OUT_PATH"
echo "status:  accepted (receipt written to $OUT_PATH)"
