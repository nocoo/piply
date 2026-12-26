# 06 · `base-ci v2026.29` 集成、四层测试矩阵与演进路线

> 状态：`v1.0-approved`（2026-12-27）

---

## 1. `base-ci v2026.29` 原生质量槽位（`S1..Z1`）

严格对齐 `nocoo/base-ci` Pin **`38ddab065c72a86abb85ebf9d88404fc95e257aa # v2026.29`**，由 `.github/workflows/pipeline.yml` 调用本地 `.github/workflows/quality-slots.yml`（分支保护必选 `quality / Z1: Gate`）：

- **安全与固定引用**：顶层 `permissions: contents: read, actions: read`，全部 `actions/checkout` 关闭 `persist-credentials: false`，全部第三方 action Pin 完整提交 SHA。
- **Runner 与环境**：`S3`（`actionlint 1.7.12`）、`G1`（`gitleaks` 目录脱敏扫描）与 `Z1` 运行在 `ubuntu-latest`；7 个 macOS 作业按同仓 `["self-hosted","macOS","ARM64","mini-m4"]`、fork PR `macos-26` 路由，并校验 `arm64` 与 Swift/SDK 版本。缓存 key 包含 toolchain、SDK、arch、构建标志、源码、插件资源与测试文件。
- **9 个必选作业均输出 `outputs.tested-sha`**（末尾以 `if: always()` 写入检出 `HEAD`），`z1-gate` 配置 `if: always()`、11 个直接 `needs`、`toJSON(needs)`、`expected-sha: ${{ github.sha }}`、9 个 `required-jobs`（`S1/S2/S3/G1/B1/L1/L3/L4/P1`）+ 2 个 `skipped-jobs`（`G2`/`L2`，受 `vars.ENABLE_G2`/`vars.ENABLE_L2` 控制），并向 `workflow_call` 透传验证后的 `tested-sha`。

### 槽位验收明细

| 槽位 | 执行命令与核心检查 |
| --- | --- |
| **S1: Types** | `swift build --build-tests -Xswiftc -warnings-as-errors`（Swift 6 严格并发零警告） |
| **S2: Lint** | 便携版 SwiftLint **`0.65.1`**（SHA256 `c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0`）+ `swiftlint lint --strict` |
| **S3: Workflow** | `nocoo/base-ci/.github/actions/lint-workflows@38ddab065c72a86abb85ebf9d88404fc95e257aa` |
| **G1: Secrets** | `nocoo/base-ci/.github/actions/scan-secrets@38ddab065c72a86abb85ebf9d88404fc95e257aa` |
| **B1: Build** | 编译 stripped `arm64` `PiplyApp` + `piply` C-shim，精确暂存至 `b1-bins/` 并复制 `Resources/Plugins`，生成全清单 `SHA256SUMS` 上传 `b1-release-bins.tar` |
| **L1: Unit** | `PIPLY_TEST_MODE=1 swift test --enable-code-coverage --filter PiplyCoreTests` + `scripts/check-coverage.sh 90 90 85`（显式仅统计 `Sources/PiplyCore/`，排除 `EmbeddedSkill.swift`，核验非零分母与未四舍五入加权覆盖率） |
| **L3: Integration** | `PIPLY_TEST_MODE=1 swift test --filter PiplyIntegrationTests` |
| **L4: E2E** | `needs: [b1-build, s1-typecheck]`；核验 B1 归档与 SHA256 后执行 `PIPLY_TEST_MODE=1 PIPLY_BIN="$PWD/b1-bins/piply" swift test --filter PiplyE2ETests`（无插件根 override） |
| **P1: Package** | `needs: [b1-build]`；核验 B1 归档并运行 `scripts/build.sh --prebuilt-dir ... --no-sign`，验证双 Mach-O `arm64` + minOS `14.0`、`Info.plist`（`PiplyApp`/`ai.hexly.piply`/`VERSION`/`LSUIElement=true`/`AppIcon`）、`Resources/Plugins`、`bundle_bytes < 8,000,000` 及 `PIPLY_TEST_MODE=1` 下 `piply --version`/`--skill`/`plugin list --json` |

### B1 精确构建与暂存脚本标准

```bash
swift build -c release --arch arm64 --product PiplyApp \
  -Xswiftc -Osize -Xswiftc -gnone -Xswiftc -cross-module-optimization \
  -Xcc -Oz \
  -Xlinker -dead_strip -Xlinker -exported_symbol -Xlinker _main
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
rm -rf b1-bins && mkdir -p b1-bins/Resources
cp "$BIN_DIR/PiplyApp" b1-bins/PiplyApp
xcrun clang -arch arm64 -Oz -mmacosx-version-min=14.0 -Wl,-dead_strip \
  -o b1-bins/piply scripts/piply-shim.c
strip b1-bins/PiplyApp b1-bins/piply
chmod +x b1-bins/PiplyApp b1-bins/piply
cp -R Sources/PiplyCore/Resources/Plugins b1-bins/Resources/Plugins
```

---

## 2. 全链路测试隔离与四层验证矩阵

### 2.1 `PIPLY_TEST_MODE=1` 硬性隔离规则

- 所有 L1、L3、L4、P1 及本地 `.githooks/{pre-commit,pre-push}` 均启用 `PIPLY_TEST_MODE=1`；
- 要求每用例使用独立短路径私有根（`/tmp/piply-*`），规范化校验路径包含性，禁止扫描用户插件目录、禁止默认宿主机端点、禁用 `SMAppService` 与全局软链安装。

### 2.2 关键测试覆盖清单

- **L1（`PiplyCoreTests`）**：配置/清单 Schema 校验与高版本/损坏恢复、信任锁与路径遏制、精确权限集合 `{0400, 0600}`（拒绝 `0444`）、模板类型化转义、SOCKS5 编解码边界、容错动态 JSON 投影与契约漂移、脱敏正则与多行/切分秘钥防漏、`CLIRouter` 参数/退出码与 `EmbeddedSkill` 语法断言。
- **L3（`PiplyIntegrationTests`）**：
  - 单会话门控 `posix_spawn`（`sid == pgid == pid`、父退出前中止 `execve`、`detach` 后关闭终端存活）；
  - 亲生（`waitpid`）与认领（无 `waitpid` 超过 50ms/1s 不误清）双回收路径；
  - `owner.lock` 在线/离线并发竞态与 `requestId` 去重/冲突；
  - `LocalHTTPTransport`（TCP + Unix 分片、chunked、超限、畸形、挂起超时、禁止重定向）；
  - 连接级控制端点身份强证明（双监听进程：B 已 `accept` 连接跨监听转移给 A、以及探测到连接间替换监听者，均断言 0 mutation 字节与 0 信号打到 B）；
  - 5 阶段 `SOCKS5Verifier`（含握手成功但无转发、三种地址格式、合成凭据 RFC 1929）；
  - 违禁通配监听 fail-closed 停机与禁止重试；
  - 高噪脱钩进程单日志汇总字节上限验证；
  - Fake Server 全请求录制审计（验证 `doctor` / `inspect` / `smoke` 零越权请求、零合成秘钥泄漏）；
  - 非 `yamabiko` 命名合成插件通用性验证。
- **L4（`PiplyE2ETests`）**：基于 B1 归档 `piply` 在无插件根 override、外部工作目录与 symlink 下运行，含无头 App Owner 在线路径、离线路径、真实 loopback SOCKS5 转发、`plugin doctor` 与 `.agents/skills/` 示例命令验收。
- **上游升级验收（`scripts/upgrade-intake-yamabiko.sh`，M1b 独立交付）**：针对一次性隔离沙箱实例仅调用 `passiveRead` 白名单，产出 SHA256、版本、wire protocol、状态码/MIME/脱敏 Schema 树并与 Golden 契约比对，未验收版本默认标记 L2 写操作未验证。

---

## 3. 分阶段实施路线图

1. **Phase 0 · 契约冻结与 CI 骨架**：落盘中文系列文档 `docs/01–06`、`AGENTS.md`、`README.md`、`Retrospective.md`、`VERSION`、`.swiftlint.yml`、`Package.swift`、内置插件清单与 Schema、`base-ci v2026.29` 流水线、本地 hooks 与打包脚本。
2. **Phase 1 · M1 分段交付**：
   - **M1a**：`PiplyCore` 底座 + L1 双插件（`yamabiko` / `ssh-socks`）+ 门控 Spawn 与双回收 + 5 阶段 SOCKS5 验证 + Loopback 强门禁 + IPC/CLI + 最小菜单栏宿主与 C-shim；通过 L1/L3/L4/P1 与 **M1a 早期 `ri_phys_footprint` 门禁**。
   - **M1b**：`LocalHTTPTransport` + 被动 `telemetry` + `plugin doctor` + 安全 `--raw` 检查器 + `scripts/upgrade-intake-yamabiko.sh` + 3 个项目级 `.agents/skills/`（纳入 L4 验收）。
   - **M1c**：连接级身份证明护航下逐项启用 L2 管理动作（`exits.select` / `flows.list` / `flows.cutByName` / 显式 `exits.probeTargets` / `lifecycle.gracefulQuit`）+ 完整 4-Tab 懒加载工作台；通过 **M1c 全 4 场景物理内存终检** 与全量 90/90/85 门禁。
3. **Phase 2（M2）· 网络自愈与扩展**：全局单实例 `NWPathMonitor` + 休眠唤醒防抖自愈、端口池自动分配与占用者详情、显式局域网共享门控与外部配置登记向导。
4. **Phase 3（M3）· 插件生态与发布**：更多声明式传输插件清单模板与签名发布流水线。
