# Piply

Pure SwiftPM macOS 14.0+ (`arm64` only) local/LAN SOCKS5 endpoint manager (`Swift 6`, zero third-party SwiftPM deps, `PiplyApp` + `piply` CLI, Bundle ID `ai.hexly.piply`).
Docs: [Index](docs/README.md) · [Architecture](docs/01-overview-and-architecture.md) · [Plugins](docs/02-plugin-protocol-and-capabilities.md) · [Lifecycle](docs/03-process-lifecycle-and-socks5.md) · [CLI](docs/04-cli-and-skills-protocol.md) · [UI](docs/05-ui-and-footprint-design.md) · [CI & Roadmap](docs/06-ci-testing-and-roadmap.md) · [Retrospective](Retrospective.md)

## Commands & Pitfalls

- When `xcode-select -p` points to CLT, prefix `swift` commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
- Install hooks via `bash scripts/setup-hooks.sh` (`core.hooksPath=.githooks`); requires `swiftlint` (`0.65.1`), `gitleaks`, `actionlint`, and `jq`.
- Pre-commit runs `G1` staged + `S3` + `S2` + `S1` + `L1` (`PIPLY_TEST_MODE=1` `PiplyCoreTests` + `scripts/check-coverage.sh 90 90 85`).
- Pre-push runs `G1` + `B1` (`arm64` `-Osize` + `strip` + `piply` C-shim + plugin staging) + `L3` (`PiplyIntegrationTests`) + `L4` (`PiplyE2ETests` against B1 `piply`) + `P1` (`scripts/build.sh --prebuilt-dir` + `arm64`/minOS/plist/`< 8,000,000` bytes checks).
- Always run tests with `PIPLY_TEST_MODE=1` and isolated short `/tmp/piply-*` roots (`sun_path <= 103` UTF-8 bytes); never touch real user configs or running local services.
- Never hardcode protocol-specific branches in `PiplyCore` or `PiplyApp`; all transport telemetry and management actions must be declared in versioned JSON plugin manifests.

## Invariants

- APFS casing: GUI executable is `PiplyApp` (`Piply.app/Contents/MacOS/PiplyApp`), CLI executable is `piply` (`Piply.app/Contents/MacOS/piply`, C-shim returning `127` if companion is missing).
- Architecture: Apple Silicon `arm64` only (`x86_64` and universal binaries forbidden).
- Version source: root `VERSION` (`X.Y.Z`) drives `PiplyVersion.swift`, `Info.plist`, CLI `--version`, and `P1`.
- Security: private directories `0700`, created files `0600`, external secret configs strictly owner-only regular non-symlink files with `(st_mode & 0o7777) in {0o400, 0o600}`.
- Diagnostics: automatic sweeps (`plugin doctor`, `inspect`, passive UI refresh, upgrade intake) may only invoke `effectClass == passiveRead`; never emit unredacted raw values or secrets.
- Health monitoring & self-healing: opt-in per instance via `healthCheck` (`target`, optional `httpPath`, `intervalSec`, `timeoutMs`, `failureThreshold`); uses pure POSIX `SOCKS5Verifier` `CONNECT` + HTTP status probe, exponential heal backoff (`15s -> 60s -> 300s -> 900s`), offline pause, and 3s debounced `NWPathMonitor` / `didWakeNotification` sweeps. Zero background polling when disabled.
- Disk binary drift: running instances compare launch-time `executableSHA256` against the configured `expectedExecutablePath` via stat-cached POSIX SHA-256 and expose `binaryOutdated` in `piply status --json` and GUI badges.
- CLI automation: online app exposes `0600` Unix socket (`<ConfigRoot>/piply.sock`, `LOCAL_PEERCRED` auth, no TCP/token); `piply --skill` outputs the embedded bot/operator reference and must stay synced with CLI changes, `docs/`, and `.agents/skills/`.
- Mutations: control-plane writes require per-descriptor peer identity proof (Unix `LOCAL_PEERPID`/`LOCAL_PEERCRED`; TCP reversed `TSI_S_ESTABLISHED` 4-tuple matched via `libproc`), failing closed to identity-verified process signals.
- Scope neutrality: repository code, docs, README, UI, CLI, and skills strictly describe local/LAN standard SOCKS5 endpoint management.

## Project Skills

- `.agents/skills/piply-setup/SKILL.md`: first-time installation, CLI linking, directory hygiene, and registering initial local SOCKS5 endpoints.
- `.agents/skills/piply-ops/SKILL.md`: day-to-day CLI observation, lifecycle, SOCKS5 probing, and safe L2 operations.
- `.agents/skills/piply-yamabiko/SKILL.md`: adding `yamabiko` server configs/instances, upgrading `darwin-arm64` binaries safely, and handling upstream API drift.
- `.agents/skills/piply-plugin-author/SKILL.md`: authoring declarative plugins, capability schemas, synthetic fixtures, and contract drift fixes.

## Quality Exceptions

Follows `system1-quality` ([quality-slots.yml](.github/workflows/quality-slots.yml); `quality / Z1: Gate` required on `main`, pinned `nocoo/base-ci@v2026.29`).

- `G2 Dependencies`: `N/A` (zero third-party SwiftPM dependencies); `L2 Runtime`: `N/A` (not a Worker project).
- `L1 Unit`: 90/90/85 weighted coverage gate (`scripts/check-coverage.sh 90 90 85`) includes only `Sources/PiplyCore/` and excludes documented static constant `Sources/PiplyCore/Skill/EmbeddedSkill.swift`.
