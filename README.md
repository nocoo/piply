# Piply

Lightweight, zero-privilege, Apple Silicon (`arm64`) macOS 14+ menu bar and CLI manager that unifies heterogeneous local transport protocols behind standard loopback/LAN SOCKS5 (`RFC 1928`) endpoints.

- **Native & Ultra-Light**: Pure Swift 6 / SwiftPM, zero third-party Swift dependencies, zero Xcode project files, single `arm64` release bundle (`< 8 MB`) targeting `< 25 MiB` idle `phys_footprint` and zero background polling when hidden.
- **Declarative Transport Plugins**: Wrap local CLI transports via versioned JSON manifests — `L1` process supervision, loopback bind enforcement, and 5-stage `RFC 1928` SOCKS5 verification, plus optional `L2` passive telemetry and peer-authenticated local control actions.
- **Unified App + CLI**: `Piply.app` (`PiplyApp`) menu bar app paired with a companion `piply` CLI shim sharing `PiplyCore` over an authenticated local Unix domain socket.

## Setup (New Users)

### 1. Build & Install `Piply.app`

```sh
# macOS 14+ Apple Silicon (arm64), Swift 6 toolchain
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build.sh

rm -rf /Applications/Piply.app
cp -R build/release/Piply.app /Applications/Piply.app
open -a /Applications/Piply.app
```

### 2. Link the `piply` CLI

Open **Piply → Settings → Install CLI**, or symlink directly:

```sh
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/Piply.app/Contents/MacOS/piply "$HOME/.local/bin/piply"
piply --version && piply doctor --json
```

### 3. Organize Local Binaries & Configs

- Place transport CLI binaries in `~/.local/bin/` (or `/opt/homebrew/bin/`).
- Place private external configs in `~/.config/<plugin>/` with strict owner-only permissions (`chmod 700` directory, `chmod 600` regular non-symlink file).
- Piply stores only non-secret instance metadata and bounded logs under `~/Library/Application Support/Piply/`.

### 4. Register & Verify Your First Endpoint

Use the menu bar **`+`** button or `piply add`. For example, using the built-in `ssh-socks` plugin (zero extra binaries required):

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
piply probe lab-ssh --json
```

To wrap additional local transport binaries via declarative JSON manifests, inspect bundled plugins with `piply plugin list --json` or follow the project skills below.

## Project Skills

AI agents and operators can use the repository skills under `.agents/skills/`:

- [piply-setup](.agents/skills/piply-setup/SKILL.md) — First-time install, CLI linking, directory layout, and onboarding checks.
- [piply-ops](.agents/skills/piply-ops/SKILL.md) — Day-to-day lifecycle, 5-stage SOCKS5 probing, redacted logs, and safe L2 actions.
- [piply-plugin-author](.agents/skills/piply-plugin-author/SKILL.md) — Authoring declarative JSON transport plugins and validating schema contracts.

## Documentation

Detailed design documentation (Chinese): [docs/README.md](docs/README.md)

- [01 · Overview & Architecture](docs/01-overview-and-architecture.md)
- [02 · Plugin Protocol & Capabilities](docs/02-plugin-protocol-and-capabilities.md)
- [03 · Process Lifecycle & SOCKS5 Verification](docs/03-process-lifecycle-and-socks5.md)
- [04 · CLI & Project Skills Protocol](docs/04-cli-and-skills-protocol.md)
- [05 · Native UI & Footprint Budget](docs/05-ui-and-footprint-design.md)
- [06 · CI Gates, Testing & Roadmap](docs/06-ci-testing-and-roadmap.md)

## Development

```sh
# Install local git hooks
bash scripts/setup-hooks.sh

# Run isolated unit tests
PIPLY_TEST_MODE=1 swift test --filter PiplyCoreTests
```

## License

MIT — see [LICENSE](LICENSE).
