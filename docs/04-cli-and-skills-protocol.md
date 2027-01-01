# 04 · `piply` CLI 协议、JSON 信封与项目级 Skills

> 状态：`v1.0-approved`（2026-12-27）

---

## 1. CLI 定位与 Control Socket 帧协议

`piply` 与 `Piply.app` 共享同一套 `PiplyCore` 路由与能力引擎，确保 App、在线 CLI、离线 CLI 三者的权限判定、不支持原因与返回语义完全一致。

### 1.1 Control Socket（`piply.sock`）安全契约

1. **路径与权限**：位于 `<ConfigRoot>/piply.sock`；启动前校验路径不含嵌入式 NUL 且 UTF-8 字节数含终止符 `<= 104`（路径本体 `<= 103` 字节，超限返回退出码 `2` `SOCKET_PATH_TOO_LONG`）。
2. **清理陈旧 Socket**：必须在独占 `owner.lock` 下先核验父目录权限 `0700`、目标为 `S_IFSOCK`、属主为当前用户且 `ping` 探测失败后才 `unlink`，任何权限异常均 fail-closed。
3. **对端校验与并发限制**：服务端对接入连接执行 `LOCAL_PEERCRED` 校验 `uid == getuid()`，限制最大并发连接数并将阻塞套接字 I/O 隔离在专用非协作队列（绝不阻塞 Swift Cooperative Executor）。
4. **帧协议与请求幂等**：
   - 协议帧携带 `protocolVersion`、`requestId`、最大载荷上限、明确结束分隔符与总读写截止时间；
   - **同 `requestId` + 同负载**：返回正在执行的 `pending` 结果或缓存的已完成结果（幂等去重）；
   - **同 `requestId` + 不同负载**：直接拒绝（退出码 `2` `REQUEST_CONFLICT`）；
   - 暴露只读 `request.status(requestId)`：变更请求一旦可能已送达而连接中断且历史不可查，返回退出码 `1` `INDETERMINATE`，**严禁自动回退离线重放**；
   - `logs -f` 走独立有界取消流或授权本地日志增量 tail（带 inode 轮转检测），不占用单请求 RPC 连接。

---

## 2. 命令矩阵与统一退出码

### 2.1 全局标志

- `--json`：输出稳定 JSON 信封（禁止 ANSI 颜色与动画）；
- `--config-dir <path>`：覆盖配置根目录（优先级高于 `PIPLY_CONFIG_DIR`）；
- `--quiet` / `-q`：静默次要输出；
- `--version` / `--help` / `--skill`。

### 2.2 命令总览（名词统一使用 `exits`）

| 分组 | 命令 | 功能说明 |
| --- | --- | --- |
| **实例状态与生命周期** | `piply status [--json]` / `piply ls [--json]`<br>`piply inspect <id> [--raw] [--json]`<br>`piply start <id\|--all> [--json]`<br>`piply stop <id\|--all> [--timeout <sec>] [--json]`<br>`piply restart <id\|--all> [--timeout <sec>] [--wait-probe] [--json]` | `status`/`ls` 返回完整运维字段（`pid`、`observedState`、`health`、`latencyMs`、`uptimeSec`、`restartCount`、`consecutiveFailures`、`lastError`、`binaryOutdated`、`logSignal`）；`restart` 支持 `--all` 与 `--wait-probe` 重启后探活确认；`--raw` 仅输出白名单字段值与未知字段的安全 Schema 元数据 |
| **实例与探活配置** | `piply add --id <id> --plugin <plugin> --config-mode external\|template\|none ...`<br>`piply set <id> [--health-target host:port] [--health-http-path /path] [--health-interval 60] [--health-timeout 5000] [--health-failures 3] [--disable-health-check]`<br>`piply rm <id> [--yes]` | 注册、更新、移除受管实例与可选应用层健康检查参数；强制校验互斥 `configSource`、`bindPolicy` 与端口冲突 |
| **SOCKS5 与应用层探活** | `piply check <id\|--all> [--timeout <sec>] [--connect-target host:port] [--http-path /path] [--json]`<br>`piply probe <id\|--all> [--connect-target host:port] [--http-path /path] [--echo-target host:port] [--json]` | 输出 5 阶段独立结果：`listenerOwnership`、`greeting`、`auth`、`connect`、`roundTrip`；未显式覆盖目标时自动复用实例已启用的 `healthCheck` 配置并同步更新运行时健康态 |
| **日志** | `piply logs <id> [--tail 50 \| -n 100 \| --lines 100] [-f] [--json]` | 读取单一有界日志汇并应用脱敏正则与控制字符转义；`-f --json` 输出 NDJSON 事件帧 |
| **L2 能力操作** | `piply exits <id> [--json]`<br>`piply switch <id> <exit-name> [--yes] [--json]`<br>`piply flows <id> [--json]`<br>`piply cut-flows <id> --name <pattern> --yes [--json]`<br>`piply probe-targets <id> [--json]` | 完全由插件清单与连接级身份证明驱动；不支持返回退出码 `2` `CAPABILITY_UNSUPPORTED`；`probe-targets` 仅用户显式触发；`cut-flows` 显式按名称及 `.name` 后缀批量匹配并展示预估命中数 |
| **插件与契约诊断** | `piply plugin list\|show <id>\|validate <path>\|trust <id> [--yes]`<br>`piply plugin doctor <id> [--instance <inst>] [--json]` | `list`/`validate` 零外部执行；`doctor` 仅调用 `passiveRead` 端点，墙钟预算 `< 10s`，有界并发，明确区分 `timeout`、`unavailable`、`invalid` 与 `drift` |
| **配置与自检** | `piply config show\|get <k>\|set <k> <v>\|path`<br>`piply doctor [--json]`<br>`piply --skill` | 原子配置管理、环境/权限/Socket/软链诊断与内置 Agent 手册 |

### 2.3 统一 JSON 信封与退出码契约

```json
{
  "ok": true,
  "command": "ls",
  "generatedAt": "2026-12-27T00:00:00Z",
  "data": {},
  "error": null
}
```

| 退出码 | 语义 | 典型 `error.code` |
| --- | --- | --- |
| `0` | 成功 | `null` |
| `1` | 运行时错误 / 目标未找到 / 结果不确定 | `NOT_FOUND`、`RUNTIME_ERROR`、`INDETERMINATE` |
| `2` | 参数/Schema/歧义/能力不支持/版本不兼容 | `INVALID_ARGS`、`CAPABILITY_UNSUPPORTED`、`SOCKET_PATH_TOO_LONG`、`REQUEST_CONFLICT`、`UNSUPPORTED_SCHEMA_VERSION` |
| `3` | 安全保护、权限不合规、未信任插件或违禁绑定拒绝 | `UNTRUSTED_PLUGIN`、`FORBIDDEN_BIND`、`PERMISSION_DENIED`、`IDENTITY_UNVERIFIED` |
| `4` | 优雅关闭超时（仍有验证节点存活） | `GRACEFUL_TIMEOUT` |
| `5` | 端口冲突 | `PORT_CONFLICT` |
| `127` | C-shim 找不到伴生 `PiplyApp`（保留码） | stderr 诊断文本 |

---

## 3. 内置 `--skill` 与项目级 `.agents/skills/` 维护体系

- **内置 `piply --skill`**：编译期静态常量嵌入 `Sources/PiplyCore/Skill/EmbeddedSkill.swift`，在任何目录离线输出面向自动化 Bot 与运维人员的完整 CLI 契约（含 Unix Socket 鉴权、5 核心运维命令、健康检查配置、`binaryOutdated` 升级重载闭环与退出码），所有示例命令均受测试校验。
- **项目级 Skills（`.agents/skills/`）**：

| Skill | 职责边界与核心交付 |
| --- | --- |
| **`.agents/skills/piply-setup/SKILL.md`** | 新用户首装引导手册：构建与安装 `Piply.app`、软链 `piply` CLI、推荐目录与 `0600` 私密文件布局、首个 `ssh-socks` 或外部配置传输实例注册与连通验证、常见初始化排障。 |
| **`.agents/skills/piply-ops/SKILL.md`** | 日常运维 Agent 手册：观测实例、启停、SOCKS5 5 阶段探活、端口冲突处置、`INDETERMINATE` 状态下禁止盲重试的对账流程、以及用户显式发起的 L2 操作。 |
| **`.agents/skills/piply-yamabiko/SKILL.md`** | `yamabiko` 维护与升级手册：<br>1. 严格区分「编辑远端配置」与「登记/修改 Piply 实例」，要求 `{0400, 0600}` 私密文件隔离、显式端点元数据与 `bindPolicy`；<br>2. **上游 `darwin-arm64` 二进制升级 Runbook**：授权变更窗口 → 版本化压缩包与精确 `SHA256SUMS` 校验 → `-version` / wire protocol 核验 → 隔离金丝雀运行 + `scripts/upgrade-intake-yamabiko.sh` 被动契约比对 → 失败一键回滚至上一版本二进制与兼容配置；严禁把真实配置、生成的密钥或原始响应写进对话或 Fixture。 |
| **`.agents/skills/piply-plugin-author/SKILL.md`** | 插件开发与漂移修复手册：编写版本化 `manifest.json`、配置 `effectClass` 与 `projection`、构造合成 Fixture 与 L3 Fake Server 回归测试；承接 `piply-ops`/`piply-yamabiko` 递交的脱敏漂移报告并交付通过 `plugin validate` 与测试的更新清单。 |
