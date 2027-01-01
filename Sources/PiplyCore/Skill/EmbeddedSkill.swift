import Foundation

public enum EmbeddedSkill {
    public static let markdown = #"""
    # Piply CLI Skill

    Piply unifies local/LAN transport CLI binaries behind standard loopback/LAN SOCKS5 (RFC 1928) endpoints
    on Apple Silicon macOS 14+ using declarative JSON plugins.

    ## Control Plane Architecture (Zero-Token Local Unix Socket)
    - Online app socket: `~/Library/Application Support/Piply/piply.sock` (mode `0600`, no TCP port, no token).
    - Peer authentication: Darwin `LOCAL_PEERCRED` (`uid == getuid()`). Any local process owned by the same
      macOS user can safely automate lifecycle, health checks, and log reads via `piply`.
    - Machine-readable output: always pass `--json` for structured 5-key envelopes:
      `{ "ok": bool, "command": string, "generatedAt": string, "data": ..., "error": { "code", "message" } | null }`.

    ## Core Operations Commands
    - Status overview (health, latency, uptime, restarts, binary drift):
      `piply status --json` (alias: `piply ls --json`)
      Key fields per instance: `id`, `name`, `pid`, `observedState`, `health` (`healthy|degraded|dead|unknown`),
      `latencyMs`, `uptimeSec`, `restartCount`, `consecutiveFailures`, `lastError`, `binaryOutdated`, `logSignal`.
    - Detailed inspection (capabilities + passive telemetry; `--raw` adds safe schema metadata only):
      `piply inspect <id> [--raw] --json`
    - Start / stop:
      `piply start <id|--all> --json`
      `piply stop <id|--all> [--timeout <sec>] --json`
    - Graceful restart (single or all, with optional post-restart probe verification):
      `piply restart <id|--all> [--timeout <sec>] [--wait-probe] --json`
    - Immediate application-layer / SOCKS5 health probe (uses configured `healthCheck` automatically if set):
      `piply check <id|--all> [--timeout <sec>] [--connect-target host:port] [--http-path /path] --json`
      (alias: `piply probe <id|--all> [--echo-target host:port] --json`)
    - Read redacted bounded logs:
      `piply logs <id> --tail 50 --json` (aliases: `-n 50`, `--lines 50`; stream with `-f`)

    ## Configuring Application-Layer Health Check & Self-Healing
    Enable periodic end-to-end SOCKS5 `CONNECT` (+ optional HTTP `2xx/3xx`) probing to detect stalled tunnels:
    - Configure on existing instance:
      `piply set <id> --health-target <host:port> --health-http-path </path> \`
      `  --health-interval 60 --health-timeout 5000 --health-failures 3 --json`
    - Disable health check:
      `piply set <id> --disable-health-check --json`
    - Self-healing behavior (when `Piply.app` is running):
      - Periodic check runs every `intervalSec` (paused automatically when macOS reports network offline).
      - After `failureThreshold` consecutive failures, `Piply.app` gracefully restarts the instance with
        exponential backoff (`15s -> 60s -> 300s -> 900s` cap); one healthy check resets failure and backoff counters.
      - macOS network path changes (`NWPathMonitor`) and sleep/wake (`didWakeNotification`) trigger a 3-second
        debounced immediate health sweep for fast recovery.

    ## Binary Upgrade & Zero-Guessing Reload Workflow
    - Each running instance records its launch-time `executableSHA256`.
    - When a binary on disk (e.g. `~/.local/bin/<transport>`) is atomically replaced, `piply status --json`
      automatically sets `"binaryOutdated": true` (and the menu bar shows an amber `Update` badge).
    - Recommended idempotent automation loop after replacing a binary or config:
      1. Inspect drift: `piply status --json` (check `binaryOutdated == true`)
      2. Reload + verify in one step: `piply restart --all --wait-probe --json`
      3. Confirm clean state: `piply status --json` (`binaryOutdated == false`, `health == "healthy"`)

    ## Instance & Plugin Management
    - Add instance:
      `piply add --id <id> --plugin <p> --config-mode external|template|none \`
      `  --socks 127.0.0.1:<port> [--config-file <0600-path>] [--executable <abs-path>] \`
      `  [--metrics 127.0.0.1:<port>] [--control <endpoint>] [--auto-start] --json`
    - Update / remove:
      `piply set <id> [--name <name>] [--socks <hp>] [--executable <path>] [--auto-start] --json`
      `piply rm <id> --yes --json`
    - Optional L2 plugin actions (only when supported and peer-identity verified):
      `piply exits <id> --json`
      `piply switch <id> <exit-name> [--yes] --json`
      `piply flows <id> --json`
      `piply cut-flows <id> --name <host-or-suffix> --yes --json`
      `piply probe-targets <id> --json`
    - Plugins & diagnostics:
      `piply plugin list|show <id>|validate <path>|trust <id> --yes|doctor <id> --instance <inst> --json`
      `piply config show|get <key>|set <key> <val>|path --json`
      `piply doctor --json`

    ## Core Safety Rules & Exit Codes
    - Never bypass private file permissions (`0400` or `0600` regular non-symlink files for `externalConfig`).
    - Automatic inspection (`status`, `ls`, `inspect`, `plugin doctor`) invokes only `passiveRead` operations.
    - Control mutations (`switch`, `cut-flows`, `stop`) require per-descriptor peer identity proof
      and `--yes` where destructive.
    - On exit code `1` (`INDETERMINATE`), run `piply request-status <id>` or `piply status --json` before retrying.
    - Exit codes:
      - `0`: Success
      - `1`: Runtime error, not found, probe failed, or indeterminate remote write
      - `2`: Invalid arguments, schema mismatch, unsupported capability, or request conflict
      - `3`: Security policy violation (untrusted plugin, forbidden bind, permission denied, unverified peer)
      - `4`: Graceful shutdown timeout
      - `5`: Port conflict
      - `127`: CLI companion app missing
    """#
}
