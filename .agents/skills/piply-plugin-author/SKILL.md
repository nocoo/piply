---
name: piply-plugin-author
description: "Author declarative Piply transport plugins, update versioned manifest.json contracts for upstream drift, and verify changes with synthetic fixtures and L1/L3/L4 tests."
---

# Piply Plugin Authoring & Drift Repair Skill (`piply-plugin-author`)

Use this skill when adding a new local SOCKS5 transport plugin or updating an existing plugin manifest after upstream interface changes.

## Design Rules

1. **Zero protocol hardcoding**: Never add `if plugin.id == ...` branches in `PiplyCore` or `PiplyApp`. Express process arguments, log sink, SOCKS5 settings, telemetry projections, and control mutations declaratively in `manifest.json`.
2. **Strict `effectClass` classification** (deny-by-default):
   - `passiveRead`: zero outbound network traffic, zero state changes, zero private config exposure; allowed in `plugin doctor` and passive UI refresh.
   - `activeProbe`: triggers outbound probes; explicit user action only.
   - `mutation`: alters state or closes connections; requires per-descriptor peer identity proof and explicit user trigger.
   - `sensitiveRead`: raw config or sensitive text; disabled for diagnostics.
3. **Single bounded log sink**: Declare either `nativeRotatingFile` (with `discardStdio: true` so redundant stdout/stderr cannot grow unbounded during detach) or `hostManagedFile` with an explicit `detachedOutputPolicy`.
4. **Exclusive `configModes`**: Declare supported subset of `externalConfig`, `template`, and `none`. For `template`, package the `.tmpl` file under the plugin directory and declare typed `templateVariables` with explicit `escape` rules.

## Workflow · Author or Repair a Plugin

1. Create or update `<plugin-dir>/manifest.json` conforming to `Sources/PiplyCore/Resources/Plugins/manifest.schema.json`:
   - Built-in plugins live in `Sources/PiplyCore/Resources/Plugins/<id>/`.
   - User plugins live in `<ConfigRoot>/plugins/<id>/` (require explicit `piply plugin trust <id> --yes` before execution).
2. Validate statically without executing any external binary:
   ```sh
   PIPLY_TEST_MODE=1 piply --config-dir /tmp/piply-val plugin validate <plugin-dir>/manifest.json --json
   ```
3. Add or update sanitized versioned fixtures under `Tests/PiplyCoreTests/Fixtures/<plugin-id>/` (synthetic data only; zero real hosts, tokens, or private keys) and cover:
   - Missing optional fields, renamed aliases, unknown extra fields, and invalid types (`ContractDrift` assertions).
   - L3 fake server request-recording tests asserting `plugin doctor` and `inspect` never invoke `activeProbe`, `mutation`, or `sensitiveRead` endpoints.
4. Run full local verification:
   ```sh
   swiftlint lint --strict
   swift build --build-tests -Xswiftc -warnings-as-errors
   PIPLY_TEST_MODE=1 swift test --enable-code-coverage --filter PiplyCoreTests
   bash scripts/check-coverage.sh 90 90 85
   PIPLY_TEST_MODE=1 swift test --filter PiplyIntegrationTests
   ```
5. Hand the validated manifest and passing regression summary back to the operator (`piply-ops` or `piply-yamabiko`).
