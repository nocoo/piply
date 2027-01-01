---
name: piply-yamabiko
description: "Maintain yamabiko server configurations, register/update Piply yamabiko instances, and safely upgrade arm64 yamabiko binaries with checksum verification, canary intake, and rollback."
---

# Piply Yamabiko Maintenance & Upgrade Skill (`piply-yamabiko`)

Use this skill whenever adding a new `yamabiko` server configuration, registering a `yamabiko` instance in Piply, or upgrading the `yamabiko` `darwin-arm64` binary.

## Strict Separation of Concerns & Directory Hygiene

1. **Upstream transport configuration** (private `0600` files outside the Piply repo, recommended `~/.config/yamabiko/<id>.toml`) holds connection parameters and credentials. Never commit, print, or copy secret values into Piply JSON files, transcripts, or test fixtures.
2. **Transport binary** (recommended `~/.local/bin/yamabiko` or `/opt/homebrew/bin/yamabiko`, mode `0755`, `arm64` only) stays outside temporary research directories so Piply instances never depend on ephemeral folders.
3. **Piply instance registry** (`~/Library/Application Support/Piply/instances.json`) stores only nonsecret metadata: `id`, `plugin: "yamabiko"`, `configSource: externalConfig` (absolute canonical path), `executableOverride` (optional), `socksEndpoint`, optional `metricsEndpoint` / `controlEndpoint`, and `bindPolicy`.

### Port Alignment Checklist

Ensure the loopback addresses in `<id>.toml` match the flags passed to `piply add` / `piply set`:

| TOML Field | Piply CLI Flag | Example | Notes |
| --- | --- | --- | --- |
| `socks` (or local listen) | `--socks` | `127.0.0.1:10808` | Required; must stay on loopback for `loopbackOnly` |
| `metrics` | `--metrics` | `127.0.0.1:19302` | Optional; enables passive RTT/loss/speed telemetry |
| `control` | `--control` | `127.0.0.1:19402` or `unix:/path.sock` | Optional; enables L2 status/exits/flows/graceful quit |

## Workflow A · Add a New Yamabiko Instance (External Config)

1. Verify the external TOML file is a regular, non-symlink file owned by the current user with strict permissions (`chmod 600 ~/.config/yamabiko/<id>.toml` — Piply enforces `(st_mode & 0o7777) in {0o400, 0o600}`).
2. Pick unused loopback ports for `socks` (e.g. `127.0.0.1:10811`) and optional `metrics` / `control` (`127.0.0.1:<port>` or private `0700` Unix socket path `<= 103` bytes). Confirm no conflict via `piply ls --json`.
3. Register the instance in Piply:
   ```sh
   piply add \
     --id <instance-id> \
     --name "<Display Name>" \
     --plugin yamabiko \
     --config-mode external \
     --config-file "$HOME/.config/yamabiko/<instance-id>.toml" \
     --executable "$HOME/.local/bin/yamabiko" \
     --socks 127.0.0.1:<socks-port> \
     --metrics 127.0.0.1:<metrics-port> \
     --bind-policy loopbackOnly \
     --auto-start \
     --json
   ```
   *(Add `--control 127.0.0.1:<control-port>` or `--control unix:<abs-sock-path>` only when enabled in the TOML.)*
4. Start and verify:
   ```sh
   piply start <instance-id> --json
   piply probe <instance-id> --json
   piply plugin doctor yamabiko --instance <instance-id> --json
   ```
   - Confirm `listenerOwnership == ok`, `greeting == ok`, and check logs (`piply logs <instance-id> -n 40 --json`) for `Streams` badge (warn if `Packet Mode`).
   - Note: `piply switch` changes active exit via control API; verify whether the target version persists changes to the referenced file before confirming persistence-capable writes.

## Workflow B · Safe Upgrade of `yamabiko` (`darwin-arm64` Only)

1. **Confirm an authorized change window** and record the current binary path, SHA-256, and `-version` output for instant rollback.
2. **Download & verify candidate** into a versioned staging directory (never overwrite the live binary in place):
   - Require `darwin-arm64` archive and verify exact `SHA256SUMS` match (`shasum -a 256 -c`).
   - Verify `lipo -archs <candidate>` equals `arm64`.
   - Inspect `"<candidate>" -version` and confirm wire protocol compatibility.
3. **Run isolated canary intake** against a disposable temporary config directory (`PIPLY_TEST_MODE=1`), writing the verified receipt to the exact deployment root (`ConfigPaths` precedence: explicit `--config-dir` -> `PIPLY_CONFIG_DIR` -> `~/Library/Application Support/Piply`):
   ```sh
   DEPLOY_ROOT="${PIPLY_CONFIG_DIR:-$HOME/Library/Application Support/Piply}"
   bash scripts/upgrade-intake-yamabiko.sh \
     --binary <candidate-yamabiko-path> \
     --expected-wire <wire-version> \
     --piply <piply-bin> \
     --config-dir /tmp/piply-canary-<tag> \
     --instance <canary-id> \
     --acceptance-out "$DEPLOY_ROOT/accepted-upgrades.json"
   ```
   - Intake runs **passiveRead** checks only (`telemetry.metrics`, `telemetry.status`), verifies exact wire version and unchanged canary launch identity/digests (`manifestSHA256` and `executableSHA256`), compares against `scripts/contracts/yamabiko-v1.json`, and writes `accepted-upgrades.json` while retaining prior verified receipts in `retained.yamabiko` so running fleet instances stay manageable during rolling updates and rollback.
4. **Gate decision & promotion**:
   - **Pass**: atomically swap the versioned symlink / binary path (`~/.local/bin/yamabiko`), confirm `piply status --json` reports `"binaryOutdated": true` on running instances, restart one target instance first with post-restart probe verification:
     ```sh
     piply restart <id> --wait-probe --json
     piply plugin doctor yamabiko --instance <id> --json
     ```
     Then roll remaining instances (`piply restart --all --wait-probe --json`) and confirm `piply status --json` shows `"binaryOutdated": false` and `"health": "healthy"`.
   - **Drift or failure**: immediately roll back to the preserved previous binary and compatible config (its prior receipt remains preserved in `retained.yamabiko` inside `$DEPLOY_ROOT/accepted-upgrades.json`). Hand sanitized drift paths (never raw configs or secrets) to `.agents/skills/piply-plugin-author/SKILL.md` to update `manifest.json` and golden fixtures before re-attempting the upgrade.
