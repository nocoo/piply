<p align="center"><img src="../logo.png" width="128" alt="Piply logo" /></p>
<h1 align="center">Piply</h1>
<p align="center">Native macOS menu-bar and CLI manager for local and LAN SOCKS5 transport endpoints.</p>
<p align="center"><a href="../README.md">简体中文</a></p>

## What it does

Piply unifies different local transport programs behind standard SOCKS5 (RFC 1928) endpoints. It is for people managing local or LAN transports on macOS; it does not provide a public relay, a system-wide VPN, or route hijacking. `Piply.app` and the `piply` CLI share a core; the CLI reaches the app through a `0600` peer-authenticated local Unix domain socket (`piply.sock`, no TCP port, no token).

## Features

- Native Swift 6 / SwiftPM with zero third-party Swift dependencies; macOS 14+, Apple Silicon (`arm64`).
- Unified management for declarative JSON transport plugins; bundles `ssh-socks` and `yamabiko`.
- Process supervision, automatic startup, redacted logs, five-stage SOCKS5 verification, opt-in application-layer health checking with exponential-backoff self-healing (plus macOS network-change and wake recovery), and on-disk binary drift detection (`binaryOutdated`).
- `Piply.app` menu bar (green/yellow/red status states) and `piply` CLI (`status`, `restart --all --wait-probe`, `check`, `logs --tail`, `--skill`). The release bundle targets under 8 MB and idle `phys_footprint` under 25 MiB.

## Usage

### Installation and CLI

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build.sh --no-sign
mkdir -p /Applications
cp -R build/release/Piply.app /Applications/Piply.app
open -a /Applications/Piply.app
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/Piply.app/Contents/MacOS/piply "$HOME/.local/bin/piply"
piply --version && piply doctor --json
```

Add `~/.local/bin` to `PATH`. You can also select **Piply → Settings → Install CLI** in the menu bar; replace `--no-sign` with an actual signing identity for a signed build. Install full Xcode before building. Place external binaries in `~/.local/bin/` or `/opt/homebrew/bin/`; place private configurations in `~/.config/<plugin>/`, with directory mode `700` and regular, non-symlink config files at `600` or `400`. Piply stores only non-secret instance metadata and bounded logs in `~/Library/Application Support/Piply/`.

### Register and verify an endpoint

Use the menu-bar **`+`** or CLI to register an endpoint. This example uses bundled `ssh-socks`; it requires a reachable SSH host and system `ssh`:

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
piply start lab-ssh --json
piply status --json
piply check lab-ssh --json
```

Use `piply plugin list --json` to inspect plugins, `piply --help` for the complete command list, and `piply --skill` to print the detailed embedded CLI operational skill.

## Development

```sh
bash scripts/setup-hooks.sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build.sh --no-sign
```

| Path | Purpose |
| --- | --- |
| `Sources/PiplyApp/` | Native menu bar and workspace; `Resources/` holds application metadata |
| `Sources/PiplyCLI/` | `piply` CLI entry |
| `Sources/PiplyCore/` | Plugins, processes, SOCKS5, IPC, configuration and CLI core |
| `Sources/PiplySpawnBridge/` | Darwin process bridge |
| `Tests/` | Unit, integration and end-to-end tests |
| `scripts/` | Build, icon, coverage and quality gates |

`scripts/make-icon.swift` generates the application icon from the transparent root `logo.png`; no separate binary icon needs to be maintained.

## Tests

```sh
PIPLY_TEST_MODE=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

The full suite includes `PiplyCoreTests`, `PiplyIntegrationTests`, and `PiplyE2ETests`. The end-to-end suite uses the built `build/release/Piply.app`; run the build command above first if it is missing. Tests use isolated, short `/tmp/piply-*` paths and never operate on user configuration. The repository also defines `bash scripts/check-coverage.sh 90 90 85` as a gate.

## Stack

Swift 6, SwiftPM, AppKit / SwiftUI, Foundation, and Darwin process and IPC APIs; no third-party Swift packages. Standard SOCKS5 and versioned JSON plugin contracts provide transport-neutral boundaries.

## Documentation

- [Chinese design index](README.md) · [Overview and architecture](01-overview-and-architecture.md)
- [Plugin protocol](02-plugin-protocol-and-capabilities.md) · [Processes and SOCKS5](03-process-lifecycle-and-socks5.md)
- [CLI and skills protocol](04-cli-and-skills-protocol.md) · [Native UI](05-ui-and-footprint-design.md) · [CI and tests](06-ci-testing-and-roadmap.md)
- [Installation skill](../.agents/skills/piply-setup/SKILL.md) · [Operations skill](../.agents/skills/piply-ops/SKILL.md) · [Plugin development skill](../.agents/skills/piply-plugin-author/SKILL.md)

## License

[MIT](../LICENSE).
