# Retrospective

Incident and pitfall log for Piply.

## 2026-12-27

- **Pre-implementation architecture review (4 rounds via `hc` / Codex)**:
  - Separated plugin operations by mandatory `effectClass` (`passiveRead` / `activeProbe` / `mutation` / `sensitiveRead`) after binary inspection revealed `yamabiko 312.25` `GET /nodes` executes active UDP target probes and `GET /config` returns raw `text/plain` source configuration.
  - Split flow termination into `flows.cutById` (marked `unsupported` for `yamabiko 312.25`) and `flows.cutByName` after confirming `POST /flows/cut` matches by `name` and dot-prefixed suffixes rather than single flow IDs.
  - Replaced listener-only TCP checks with per-descriptor connection attribution (`LOCAL_PEERPID`/`LOCAL_PEERCRED` on Unix sockets; reversed `TSI_S_ESTABLISHED` 4-tuple matching via `libproc` on loopback TCP) before sending any control mutation bytes.
  - Removed `POSIX_SPAWN_SETPGROUP` from the gated child spawn path to avoid `setsid()` returning `EPERM` when the child is already a process group leader; explicitly preserved gate pipe descriptors under `POSIX_SPAWN_CLOEXEC_DEFAULT`.
  - Corrected SwiftPM `.copy("Resources/Plugins")` lookup to `Bundle.module.resourceURL/Plugins` and unified B1 staging steps (`rm -rf b1-bins && mkdir -p b1-bins/Resources`, `cp "$BIN_DIR/PiplyApp"`).
  - Enforced exact `{0o400, 0o600}` permission checks for external private configs (rejecting `0444`), fail-closed termination on forbidden observed binds, and single bounded log sink per plugin.
- **Implementation pitfalls**:
  - `gitleaks` `generic-api-key` flags Swift struct properties named `auth:` / `authentication:` followed by high-entropy type names (`SOCKS5StageResult`); use RFC-accurate non-triggering identifiers (`subnegotiation`) instead.
  - macOS `/bin/sh` is a wrapper binary that asynchronously re-execs `/var/select/sh` (`/bin/bash`) inside the same PID, mutating `proc_pidpath(pid)` after `execve`; test fixture scripts must use `#!/bin/bash` directly so stable identity checks `(pid, uid, startTimeEpochUs, executablePath)` remain deterministic.
  - On macOS loopback TCP, `connect()` completes as soon as the kernel handshake queues the socket in the listener backlog, milliseconds before the peer's `accept()` installs an fd visible to `PROC_PIDLISTFDS`; `DarwinPeerIdentityProver` polls `hasEstablishedTCPPeer` briefly (up to 100ms, 2ms cadence) before writing any mutation bytes and still fails closed if the peer never owns the reversed 4-tuple.
  - `InstanceSupervisor.snapshot` must omit `record` when returning `.stopped` so a stale PID from a dead/mismatched `.pid.json` is never leaked to callers (like `SOCKS5Verifier`). Also, macOS `/usr/bin/python3` and `python3.9` are framework launcher stubs that re-exec `Python.app/Contents/MacOS/Python`, so E2E fixtures must resolve the leaf executable path directly.
  - On XNU, `execve()` closes `FD_CLOEXEC` descriptors slightly before `proc_pidpath(pid)` finishes transitioning from the pre-exec parent image to the target image; `verifyPostExecIdentity` briefly waits for `proc_pidpath` to leave the pre-exec image, and `rollbackPostExec` matches our own unreaped direct child by `(pid, uid, startTimeEpochUs)` (`matchExecutable: false`) so an in-flight `execve` path transition never causes rollback to skip `SIGTERM`/`SIGKILL`.
  - On Darwin, `proc_pidinfo(PROC_PIDTBSDINFO)` returns `0` AND `kill(pid, 0)` returns `0` for an unreaped zombie process; `DarwinProcessInspector.observeProcess` checks `sysctl(KERN_PROC_PID)` for `kp_proc.p_stat == SZOMB` and maps it to `.gone` so exited zombies are distinguished cleanly from genuinely unreadable `.unknown` targets.

## 2027-01-01

- **Hook invocation & binary drift comparison pitfalls**:
  - `scripts/pre-push.sh` reads git pre-push refspec tuples from `stdin` (`while read ...`); invoking it directly without piping `refs/heads/main <head> refs/heads/main <remote>` blocks indefinitely on `stdin`. Always pipe the refspec explicitly and set `NotificationTimeoutSeconds` when running hook scripts manually.
  - Disk binary drift detection (`binaryOutdated`) must hash `record.expectedExecutablePath` (the configured path on disk) rather than `record.executablePath` (`proc_pidpath`), otherwise symlink-swapped upgrades and shebang scripts hash the old resolved target or interpreter and miss disk updates.
