# Piply

Lightweight, zero-privilege, Apple Silicon (`arm64`) macOS 14+ menu bar and CLI manager for local and LAN SOCKS5 proxy endpoints.

- **Native & Ultra-Light**: Pure Swift 6 / SwiftPM, zero third-party Swift dependencies, zero Xcode project files, single `arm64` release bundle (`< 8 MB`) targeting `< 25 MiB` idle `phys_footprint` and near-zero background CPU.
- **Declarative Plugin Capabilities**: Manage any local SOCKS5 CLI transport through versioned JSON manifests (`L1` process supervision & 5-stage SOCKS5 verification, plus optional `L2` passive telemetry and connection-authenticated local management actions).
- **Twin App + CLI**: `Piply.app` (`PiplyApp`) menu bar app paired with a companion `piply` CLI shim sharing `PiplyCore` over an authenticated local Unix domain socket.

## Documentation

Detailed design documentation (Chinese): [docs/README.md](docs/README.md)

- [01 · Overview & Architecture](docs/01-overview-and-architecture.md)
- [02 · Plugin Protocol & Capabilities](docs/02-plugin-protocol-and-capabilities.md)
- [03 · Process Lifecycle & SOCKS5 Verification](docs/03-process-lifecycle-and-socks5.md)
- [04 · CLI & Project Skills Protocol](docs/04-cli-and-skills-protocol.md)
- [05 · Native UI & Footprint Budget](docs/05-ui-and-footprint-design.md)
- [06 · CI Gates, Testing & Roadmap](docs/06-ci-testing-and-roadmap.md)

## Quick Start (Development)

```sh
# Install local git hooks
bash scripts/setup-hooks.sh

# Build & run unit tests (isolated)
PIPLY_TEST_MODE=1 swift test --filter PiplyCoreTests

# Package arm64 Piply.app (unsigned for local testing)
bash scripts/build.sh --no-sign
```

## License

MIT — see [LICENSE](LICENSE).
