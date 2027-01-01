---
name: piply-setup
description: "Guide new users through first-time Piply installation, CLI linking, directory hygiene, registering their first local SOCKS5 transport endpoint, and verifying health on Apple Silicon macOS."
---

# Piply First-Time Setup Skill (`piply-setup`)

Use this skill when setting up Piply on a fresh macOS 14+ (`arm64`) machine, onboarding a new user, or organizing local transport binaries and configurations cleanly.

Piply packages heterogeneous local transport CLI binaries behind a unified set of standard loopback/LAN SOCKS5 (`RFC 1928`) endpoints, managed from a lightweight menu bar app (`Piply.app`) and companion `piply` CLI.

## Recommended Directory Layout

Keep binaries, private transport configs, and Piply metadata separated and predictable:

| Purpose | Recommended Path | Mode |
| --- | --- | --- |
| App bundle | `/Applications/Piply.app` | standard |
| CLI symlink | `/opt/homebrew/bin/piply` or `~/.local/bin/piply` | symlink -> `/Applications/Piply.app/Contents/MacOS/piply` |
| Transport binaries | `~/.local/bin/<binary>` (or `/opt/homebrew/bin/<binary>`) | `0755`, `arm64` |
| Private transport configs | `~/.config/<plugin>/<id>.toml` (or `.json`) | dir `0700`, file `0600` (regular, non-symlink) |
| Piply state & logs | `~/Library/Application Support/Piply/` | dir `0700`, files `0600` |

## Step 1 · Build and Install `Piply.app`

Requires macOS 14.0+ on Apple Silicon (`arm64`) and Xcode / Swift 6 toolchain.

```sh
# From the repository root (prefix DEVELOPER_DIR if xcode-select points to CLT)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build.sh

# Install into /Applications and launch
rm -rf /Applications/Piply.app
cp -R build/release/Piply.app /Applications/Piply.app
open -a /Applications/Piply.app
```

## Step 2 · Link the `piply` CLI & Check Environment

Either open **Piply → Settings → Install CLI**, or create the symlink directly:

```sh
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/Piply.app/Contents/MacOS/piply "$HOME/.local/bin/piply"
```

Ensure `~/.local/bin` (or `/opt/homebrew/bin`) is on `PATH`, then verify:

```sh
piply --version
piply doctor --json
piply plugin list --json
```

Optional: enable **Launch at Login** in **Piply → Settings** (uses native `SMAppService.mainApp`, no manual LaunchAgent plist needed).

## Step 3 · Register Your First Local SOCKS5 Endpoint

Choose a built-in plugin depending on what transport you want to unify:

### Option A · Zero-Dependency OpenSSH Dynamic Forwarding (`ssh-socks`)

Uses macOS built-in `/usr/bin/ssh` with non-interactive key authentication (`BatchMode=yes`, `StrictHostKeyChecking=yes`):

```sh
piply add \
  --id lab-ssh \
  --name "Lab SSH (10801)" \
  --plugin ssh-socks \
  --config-mode none \
  --socks 127.0.0.1:10801 \
  --var ssh_target=user@host.example.internal \
  --bind-policy loopbackOnly \
  --auto-start \
  --json
```

### Option B · External-Config Transport Plugin (e.g. `yamabiko`)

1. Place the `darwin-arm64` transport binary in `~/.local/bin/<binary>` (`chmod 755`).
2. Store the external config file in `~/.config/<plugin>/<id>.toml` and lock permissions:
   ```sh
   chmod 700 "$HOME/.config/<plugin>"
   chmod 600 "$HOME/.config/<plugin>/<id>.toml"
   ```
3. Register the instance (for `yamabiko`-specific port alignment and upgrade workflows, see `.agents/skills/piply-yamabiko/SKILL.md`):
   ```sh
   piply add \
     --id node1 \
     --name "Node 1 (10808)" \
     --plugin yamabiko \
     --config-mode external \
     --config-file "$HOME/.config/yamabiko/node1.toml" \
     --executable "$HOME/.local/bin/yamabiko" \
     --socks 127.0.0.1:10808 \
     --metrics 127.0.0.1:19302 \
     --bind-policy loopbackOnly \
     --auto-start \
     --json
   ```

> You can also register and edit instances graphically from the menu bar panel (**`+`**) or **Workspace → Instances → Add Instance**.

## Step 4 · Start, Enable Health Check (Optional), and Verify

```sh
piply start <id> --json
piply status --json
piply check <id> --json
piply logs <id> --tail 40 --json
```

Optional: enable periodic end-to-end application-layer health checking and exponential-backoff self-healing:

```sh
piply set <id> \
  --health-target <host:port> \
  --health-http-path </path> \
  --health-interval 60 \
  --health-timeout 5000 \
  --health-failures 3 \
  --json
```

Healthy baseline:
- `observedState == "running"`, `health == "healthy"`, and `binaryOutdated == false` in `piply status --json`.
- `listenerOwnership.status == "ok"` and `greeting.status == "ok"` (plus `connect`/`roundTrip` when configured) in `piply check <id> --json`.
- Run `piply --skill` anytime for the full offline CLI reference.
- Click the **Piply** menu bar icon to confirm the endpoint appears with a green status dot, Copy button, and passive telemetry (when supported by the plugin).

## Common Setup Issues

| Symptom / Error Code | Cause & Fix |
| --- | --- |
| `PERMISSION_DENIED` (exit `3`) | External config file is a symlink, not owned by current user, or mode is not `0400`/`0600`. Run `chmod 600 <file>` and pass the canonical path. |
| `PORT_CONFLICT` (exit `5`) | Another process is listening on the chosen `--socks` or `--metrics` port. Pick a free loopback port (`10801–10899`). |
| Executable not found | Binary is not in standard `PATH` for GUI apps. Install to `/opt/homebrew/bin` or pass `--executable /abs/path/to/binary`. |
| `FORBIDDEN_BIND` (exit `3`) | The transport bound to `0.0.0.0` or `::` while `bindPolicy` is `loopbackOnly`. Bind the transport explicitly to `127.0.0.1` in its config. |
| `exit 127` from `piply` | Companion `PiplyApp` executable is missing next to the symlink target. Reinstall `/Applications/Piply.app` and re-link `piply`. |

## Next Steps

- Day-to-day operations (probe, logs, restart, L2 actions): `.agents/skills/piply-ops/SKILL.md`.
- Managing or upgrading `yamabiko` binaries: `.agents/skills/piply-yamabiko/SKILL.md`.
- Adding a new transport protocol via JSON manifest: `.agents/skills/piply-plugin-author/SKILL.md`.
