import Foundation

public enum EmbeddedSkill {
    public static let markdown = """
    # Piply CLI Skill

    Piply manages local/LAN standard SOCKS5 transport instances on macOS (arm64) using declarative JSON plugins.

    ## Core Rules
    - Prefer `--json` for machine-readable output. Every JSON reply uses `{ ok, command, generatedAt, data, error }`.
    - Never bypass private file permissions (`0400` or `0600` regular non-symlink files for `externalConfig`).
    - Automatic inspection (`ls`, `inspect`, `plugin doctor`) invokes only `passiveRead` operations.
    - Control mutations (`switch`, `cut-flows`, `stop`) require per-descriptor peer identity proof
      and explicit flags (`--yes` for destructive or external-config-persisting actions).
    - On exit code `1` (`INDETERMINATE`), run `piply request-status <id>` or `piply inspect <id>`
      before retrying; never blindly replay mutations.

    ## Common Commands
    - List instances: `piply ls --json`
    - Inspect (safe schema metadata with `--raw`): `piply inspect <id> [--raw] --json`
    - Start / stop / restart: `piply start <id|--all> --json`, `piply stop <id|--all> --json`
    - Add instance: `piply add --id <id> --plugin <p> --config-mode template --socks 127.0.0.1:<port>`
    - Update / remove: `piply set <id> --socks 127.0.0.1:<port>`, `piply rm <id> --yes`
    - 5-stage SOCKS5 probe: `piply probe <id|--all> [--connect-target host:port] [--echo-target host:port] --json`
    - Read redacted logs: `piply logs <id> -n 100 --json`
    - Exits & switch: `piply exits <id> --json`, `piply switch <id> <exit-name> [--yes] --json`
    - Flows & group cut: `piply flows <id> --json`, `piply cut-flows <id> --name <host-or-suffix> --yes --json`
    - Explicit active target probe: `piply probe-targets <id> --json`
    - Plugins: `piply plugin list|show <id>|validate <path>|trust <id> --yes|doctor <id> --instance <inst> --json`
    - Config & diagnostics: `piply config show|get <key>|set <key> <val>|path`, `piply doctor --json`

    ## Exit Codes
    - `0`: Success
    - `1`: Runtime error, not found, or indeterminate remote write
    - `2`: Invalid arguments, schema mismatch, unsupported capability, or request conflict
    - `3`: Security policy violation (untrusted plugin, forbidden bind, permission denied, unverified peer)
    - `4`: Graceful shutdown timeout
    - `5`: Port conflict
    - `127`: CLI companion app missing
    """
}
