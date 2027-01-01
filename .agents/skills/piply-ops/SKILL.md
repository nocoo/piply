---
name: piply-ops
description: "Operate Piply via the piply CLI over its 0600 local Unix socket: check status/health/binary drift, start/stop/restart with post-restart probe confirmation, configure application-layer self-healing health checks, read redacted logs, and execute supported L2 actions."
---

# Piply Operations Skill (`piply-ops`)

Use this skill when inspecting, starting, stopping, restarting, health-checking, or diagnosing managed local/LAN SOCKS5 endpoints via `piply`.

## Prerequisites & Transport

- Confirm `piply` is installed (`command -v piply` or `/Applications/Piply.app/Contents/MacOS/piply`).
- Online `Piply.app` listens on `~/Library/Application Support/Piply/piply.sock` (mode `0600`, no TCP port, no token; Darwin `LOCAL_PEERCRED` verifies `uid == getuid()`).
- Always pass `--json` for structured parsing; run `piply --skill` anytime to print the built-in CLI reference offline.
- For isolated verification or dry runs, always pass `PIPLY_TEST_MODE=1` and a short private `--config-dir /tmp/piply-<slug>` (`chmod 700`, socket path UTF-8 bytes `<= 103`).

## Core Bot & Operator Commands

```sh
# 1. Status overview (pid, observedState, health, latencyMs, uptimeSec, restartCount, lastError, binaryOutdated)
piply status --json
# (alias: piply ls --json)

# 2. Graceful restart with automatic post-restart probe confirmation (single or all)
piply restart <id> --wait-probe --json
piply restart --all --wait-probe --json

# 3. Start / stop lifecycle control
piply start <id|--all> --json
piply stop <id|--all> [--timeout <sec>] --json

# 4. Immediate health check (uses configured healthCheck target + HTTP path automatically when enabled)
piply check <id|--all> --json
# Explicit overrides / 5-stage probe:
piply probe <id> --connect-target <host:port> --http-path /generate_204 --json
piply probe <id> --echo-target 127.0.0.1:<echo-port> --json

# 5. Read redacted bounded logs
piply logs <id> --tail 50 --json

# 6. Detailed inspection (capabilities + passive telemetry; --raw emits safe schema metadata only)
piply inspect <id> [--raw] --json
```

## Application-Layer Health Check & Self-Healing

Prevent silent tunnel stalls by configuring per-instance end-to-end SOCKS5 `CONNECT` (+ optional HTTP `2xx/3xx`) probing:

```sh
# Enable periodic health check (60s interval, 5s timeout, 3 consecutive failures -> self-heal restart)
piply set <id> \
  --health-target <host:port> \
  --health-http-path </path> \
  --health-interval 60 \
  --health-timeout 5000 \
  --health-failures 3 \
  --json

# Disable periodic health check
piply set <id> --disable-health-check --json
```

Runtime behavior while `Piply.app` is running:
- Exponential self-heal backoff: `15s -> 60s -> 300s -> 900s` (capped at 15 min); one healthy check resets failure and backoff counters.
- Network offline pauses periodic probes and heals automatically.
- macOS network path changes (`NWPathMonitor`) and sleep/wake (`didWakeNotification`) trigger a 3-second debounced immediate sweep.

## Idempotent Binary / Config Reload Workflow

When an external binary (e.g. `~/.local/bin/<transport>`) is atomically replaced on disk:
1. Check `piply status --json` — running instances using the old image automatically report `"binaryOutdated": true`.
2. Reload and verify in one step: `piply restart --all --wait-probe --json`.
3. Re-check `piply status --json` — confirm `"binaryOutdated": false` and `"health": "healthy"`.

## Optional L2 Actions & Diagnostics

```sh
# Only when capability is supported and peer-identity verified
piply exits <id> --json
piply switch <id> <exit-name> --yes --json
piply flows <id> --json
piply cut-flows <id> --name <host-or-suffix> --yes --json
piply probe-targets <id> --json

# Passive plugin & environment health checks
piply plugin doctor <plugin-id> --instance <id> --json
piply doctor --json
```

## JSON Envelope & Exit Codes

Every `--json` command returns:

```json
{
  "ok": true,
  "command": "status",
  "generatedAt": "2027-01-01T00:00:00Z",
  "data": {},
  "error": null
}
```

- `0`: Success.
- `1`: Runtime error, not found, probe failed, or `INDETERMINATE` (mutation response lost; **never blindly replay offline** — reconcile with `piply status --json` or `piply request-status <id>` first).
- `2`: Invalid arguments, schema mismatch, `CAPABILITY_UNSUPPORTED`, `REQUEST_CONFLICT`, or `SOCKET_PATH_TOO_LONG`.
- `3`: Security policy refusal (`UNTRUSTED_PLUGIN`, `FORBIDDEN_BIND`, `PERMISSION_DENIED`, `IDENTITY_UNVERIFIED`).
- `4`: Graceful shutdown timeout (`GRACEFUL_TIMEOUT`).
- `5`: Port conflict (`PORT_CONFLICT`); inspect the reported holder before changing ports.
- `127`: `piply` shim could not locate its companion `PiplyApp` executable.

## Safety & Handoff Rules

- Never print raw secrets or bypass `0400`/`0600` file mode checks.
- For `cut-flows`, always inform the user that matching covers both exact host name and `.name` subdomain suffixes, preview affected flows with `piply flows <id> --json`, and only pass `--yes` after explicit intent.
- If `piply plugin doctor` reports schema drift, hand the sanitized drift report (field paths and JSON types only — zero raw values) to `.agents/skills/piply-plugin-author/SKILL.md`.
