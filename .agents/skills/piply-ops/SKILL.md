---
name: piply-ops
description: "Operate Piply via the piply CLI to inspect, start, stop, probe local SOCKS5 endpoints, read redacted logs, handle conflicts, and execute user-requested supported L2 actions."
---

# Piply Operations Skill (`piply-ops`)

Use this skill when inspecting, starting, stopping, probing, or diagnosing managed local/LAN SOCKS5 endpoints via `piply`.

## Prerequisites

- Confirm `piply` is installed (`command -v piply` or `/Applications/Piply.app/Contents/MacOS/piply`).
- Always pass `--json` for structured parsing.
- For isolated verification or dry runs, always pass `PIPLY_TEST_MODE=1` and a short private `--config-dir /tmp/piply-<slug>` (`chmod 700`, socket path UTF-8 bytes `<= 103`).

## Core Commands

```sh
# 1. List managed instances and resolved capabilities
piply ls --json

# 2. Inspect one instance (safe passive summary; --raw emits whitelisted fields + schema metadata only)
piply inspect <id> --json
piply inspect <id> --raw --json

# 3. Lifecycle control
piply start <id> --json
piply stop <id> --json
piply restart <id> --json

# 4. Five-stage SOCKS5 verification (ownership, greeting, auth, optional connect/echo round-trip)
piply probe <id> --json
piply probe <id> --echo-target 127.0.0.1:<echo-port> --json

# 5. Read redacted bounded logs
piply logs <id> -n 100 --json

# 6. User-requested L2 management actions (only when capability is supported & verified)
piply exits <id> --json
piply switch <id> <exit-name> --yes --json
piply flows <id> --json
piply cut-flows <id> --name <host-or-suffix> --yes --json
piply probe-targets <id> --json

# 7. Passive plugin & environment health checks
piply plugin doctor <plugin-id> --instance <id> --json
piply doctor --json
```

## JSON Envelope & Exit Codes

Every command returns:

```json
{
  "ok": true,
  "command": "ls",
  "generatedAt": "2026-12-27T00:00:00Z",
  "data": {},
  "error": null
}
```

- `0`: Success.
- `1`: Runtime error, not found, or `INDETERMINATE` (mutation response lost; **never blindly replay offline** — reconcile with `piply inspect <id> --json` first).
- `2`: Invalid arguments, schema mismatch, `CAPABILITY_UNSUPPORTED`, `REQUEST_CONFLICT`, or `SOCKET_PATH_TOO_LONG`.
- `3`: Security policy refusal (`UNTRUSTED_PLUGIN`, `FORBIDDEN_BIND`, `PERMISSION_DENIED`, `IDENTITY_UNVERIFIED`).
- `4`: Graceful shutdown timeout (`GRACEFUL_TIMEOUT`).
- `5`: Port conflict (`PORT_CONFLICT`); inspect the reported holder before changing ports.
- `127`: `piply` shim could not locate its companion `PiplyApp` executable.

## Safety & Handoff Rules

- Never print raw secrets or bypass `0400`/`0600` file mode checks.
- For `cut-flows`, always inform the user that matching covers both exact host name and `.name` subdomain suffixes, preview affected flows with `piply flows <id> --json`, and only pass `--yes` after explicit intent.
- If `piply plugin doctor` reports schema drift, hand the sanitized drift report (field paths and JSON types only — zero raw values) to `.agents/skills/piply-plugin-author/SKILL.md`.
