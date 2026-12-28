# 02 · 插件契约、能力模型与本地 HTTP 传输

> 状态：`v1.0-approved`（2026-12-27）

---

## 1. 设计核心：Plugin × Instance 解耦与零硬编码

- **Plugin（协议模板）**：定义某一传输客户端的可执行文件解析、参数模板、日志汇策略、SOCKS5 协议参数以及可选的 L2 观测/管理操作契约。
- **Instance（运行实例）**：绑定一个插件 ID、一份具体的配置源与本地端点，允许同一插件并发启动多个独立实例（多端口并行），也支持单实例配合 L2 控制面动态切换出口。
- **硬性隔离**：`PiplyCore` 与 `PiplyApp` 严禁按 `plugin.id` 硬编码协议逻辑；所有 L2 能力均由清单驱动，并通过非 `yamabiko` 命名的合成插件（含嵌套数组与 JSON POST Body）在 L1/L3 证明通用性。

---

## 2. 插件发现、路径遏制与显式信任锁

1. **发现与执行严格分离**：
   - 内置插件来自 `PluginResourceResolver`（默认受信任）；
   - 用户插件位于 `<ConfigRoot>/plugins/<plugin-id>/manifest.json`（仅在非 `PIPLY_TEST_MODE=1` 时自动扫描）。
   - 插件发现、`plugin list` 与 `plugin validate` **仅做纯 JSON 解析与静态校验，绝不执行任何外部二进制**（含 `-version`）。
2. **路径遏制（Containment）**：
   - 插件 ID 必须满足 `^[a-z0-9][a-z0-9-]*$`；
   - 模板文件与相对资源路径经 `resolvingSymlinksInPath` 规范化后必须严格位于该插件根目录内，禁止符号链接逃逸与 `..` 穿越；
   - 禁止通过 shell 拼接命令，所有参数均以 `[String]` 数组传给 `posix_spawn`。
3. **显式信任锁（Trust Pinning）**：
   - 用户目录新增插件或覆盖内置插件 ID 时，在首次启动前必须由用户显式执行 `piply plugin trust` 或 UI 确认批准；
   - 每次启动在运行记录中锁定 `(pluginSource, manifestSHA256, resolvedAbsoluteExecutablePath)`；清单哈希或目标二进制路径发生变更时，未重新信任前拒绝执行（退出码 `3`）。

---

## 3. 互斥配置源模型（`configSource`）

每个实例必须显式声明三种互斥变体之一（Tagged Union），消除外部文件与模板参数之间的源头歧义：

| 变体 | 适用场景 | 校验与端点事实源规则 |
| --- | --- | --- |
| **`externalConfig`** | 直接复用既有私密配置文件（如 `~/.config/yamabiko/us1.toml`） | 须提供绝对规范化路径，启动前强制验证：**普通文件、非 symlink、属主为当前用户、权限精确满足 `(st_mode & 0o7777) ∈ {0o400, 0o600}`**（显式拒绝 `0444` 等组/他可读权限）。须显式声明非敏感端点元数据（`socksEndpoint`、可选 `metricsEndpoint` / `controlEndpoint`）与 `bindPolicy`（`loopbackOnly` \| `reviewedCustom`）。若插件无安全语义校验器，标为 `configSemanticsUnverified`；文件变更后需重新校验；启动后经 `libproc` 强制审计实际监听地址。 |
| **`template`** | 由插件模板生成运行配置 | 插件随包提供 `templates/*.tmpl`；每个变量声明显式类型与上下文转义器（`tomlString` / `yamlString` / `int` / `hostPort`），拒绝未知占位符、空注入与危险换行/控制符。SOCKS/Metrics/Control 端点均由同一份已校验参数派生；按 generation 原子渲染到 `runtime/<id>/gen-<g>.rendered`（目录 `0700`、文件 `0600`），`detach` 期间保留、确认退出后清理。 |
| **`none`** | 纯命令行参数插件（如 `ssh-socks`） | 仅从校验后的参数构造 `argv`；严禁将任何凭证拼入 `argv`、URI 或剪贴板。 |

---

## 4. 版本化 Operation Contract 与 `effectClass` 安全白名单

所有 L2 操作在 `manifest.json`（含 `schemaVersion: 1`）中按统一结构声明：

- **必选元数据**：`id`、`endpointRef`（严格区分 `metrics` 根与 `control` 根）、**`effectClass`**、`prerequisites`、`method`、`pathTemplate`、`queryBindings` / `bodyBinding`（显式支持 `none` 及 URL/JSON 编码）、`acceptedStatuses`（区分 `applied` / `pendingRestart` / `unsupported` / `rejected`）、`responseContentType`（支持 `application/json` 与 `text/plain`）、`projection`（字段路径、类型、单位、备选别名数组、大整数转字符串、数组元素路径如 `hops[]`，严格区分 `0` / `absent` / `null` / `invalid`）、`timeoutMs`、`maxResponseBytes`、`reconcile`（写操作后重读被动状态确认结果；对可能改写外部引用文件的操作启用显式二次确认）。

### 4.1 四级 `effectClass`（默认排除 / Deny-by-Default）

| 级别 | 语义 | 允许调用场景 |
| --- | --- | --- |
| **`passiveRead`** | 纯本机内存态只读快照，零出站流量、零状态副作用、零私密配置泄露 | 自动诊断（`plugin doctor`、`inspect`）、菜单栏被动刷新、`upgrade-intake` |
| **`activeProbe`** | 触发主动网络解析/探测流量（如 `GET /nodes`） | **禁止自动调用**；仅允许用户显式执行（如 `piply probe-targets`） |
| **`mutation`** | 修改运行状态、切换出口、断开连接或退出进程 | **禁止自动调用**；须用户显式触发且先通过**连接级端点身份强证明** |
| **`sensitiveRead`** | 可能返回源文件原文、密钥或未脱敏敏感流（如 `GET /config`） | **默认禁用**，永不纳入自动诊断、缓存或检查器 |

### 4.2 容错演进与安全 Raw 诊断铁律

- 响应 JSON 解析为动态树 `JSONValue`，按 `projection` 容错提取已批准字段：缺失字段降级为 `nil` 并产出结构化 `ContractDrift` 记录，**永不因上游字段变更导致进程启停或 SOCKS5 核心功能中断**。
- `inspect --raw` 与 UI 契约检查器**严禁泄露未审查原始值**；仅展示白名单类型化字段值，其余未知字段只输出 **Schema 元数据（字段路径 + JSON 类型，动态 map key 与值一律抑制）**。该策略在数据进入 UI、IPC、stdout、错误消息、Fixture 与缓存前统一执行。

---

## 5. 内置插件能力映射

### 5.1 `yamabiko`（基准 `312.25`，wire protocol 2）

| 能力 ID | 端点与方法 | `effectClass` | 契约与安全细则 |
| --- | --- | --- | --- |
| `telemetry.metrics` | `metrics` 根 `GET /` | `passiveRead` | JSON 读取 `rtt_ms`、`min_rtt_ms`、`loss_pct`、`btlbw_mbps`、`bytes_up`、`bytes_down`、`secured`、`hops[]`；模式徽章（`Streams` / `Packet Mode`）仅从当前 generation 日志偏移提取 `the exit takes streams` / `PACKET MODE` |
| `telemetry.status` | `control` 根 `GET /status` | `passiveRead` | JSON 读取 `active`、`version`、`exits[]`、`stats`；作为出口候选列表与当前激活项权威来源；游标 `since`/`at_ms` 视作不透明字符串 |
| `exits.probeTargets` | `control` 根 `GET /nodes` | `activeProbe` | 仅用户显式触发；与 `exits.select` 解耦（`socks-listen` 模式下 `nodes` 受限） |
| `exits.select` | `control` 根 `POST /switch?exit=<encoded>` | `mutation` | 仅在 `status` 返回候选 `exits` 且连接级身份已证明时启用；区分 `200 applied`、`202 pendingRestart`（`text/plain`）、`400`、`502`；写后重读 `status` 校验，可能落盘外部配置时需显式确认 |
| `flows.list` | `control` 根 `GET /flows` | `passiveRead` | 仅在用户查看流表或执行 `piply flows` 时拉取；区分 `404`（未开启流追踪 = `unsupported`）与 `[]`（空）；大 ID 保持字符串 |
| `flows.cutById` | — | **`unsupported`** | `yamabiko 312.25` 无单流 ID 断开接口，UI 与 CLI 均不提供，绝不自动改写为按名称断开 |
| `flows.cutByName` | `control` 根 `POST /flows/cut?name=<encoded>` | `mutation` | 非空校验、显式标明精确名与 `.name` 后缀批量影响范围、展示预估命中流列表、要求组操作确认（`--yes`）、返回服务端 `closed` 计数并刷新 |
| `remoteConfig` | `control` 根 `GET /config` | **`disabled` (`sensitiveRead`)** | 返回源文件原文，无安全脱敏投影前明确禁用 |
| `remoteLogs` | `control` 根 `GET /logs` | `sensitiveRead`（仅按需显式查看） | 禁入自动诊断；快照不传 `wait`；限制行数与字节上限、处理游标重置与强制脱敏，与本地日志汇严格区分 |
| `lifecycle.gracefulQuit` | `control` 根 `POST /quit` | `mutation` | `text/plain` `stopping`；仅在连接级身份证明通过后尝试；处理 `405`/`501`/断连不确定态，始终以进程核验退出为准，超时回退 `SIGTERM` → `SIGKILL` |

### 5.2 `ssh-socks`（纯 L1 非交互前台 OpenSSH）

- 强制 `argv`：`-N -T -o BatchMode=yes -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=yes -o ForkAfterAuthentication=no -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -D 127.0.0.1:{{socks_port}} -- {{ssh_target}}`。
- 版本检测同时捕获 `stdout + stderr`（OpenSSH `ssh -V` 输出至 `stderr`）；就绪检查采用「监听就绪 vs 进程早退」竞态模型（有界截止时间）；认证失败、主机密钥未信任与端口冲突均归为确定性错误不重试。

---

## 6. 独立 `LocalHTTPTransport` 与连接级端点身份强证明

### 6.1 独立本地 HTTP/1.1 传输层（`LocalHTTPTransport`）

由于 Foundation `URLSession` 在 macOS 上不原生支持 HTTP over Unix Domain Socket，且项目坚守零第三方依赖，在 `PiplyCore` 实现与 IPC 帧完全独立的 `LocalHTTPTransport`：

- 支持两种仅限本机的端点：`loopbackTCP(host, port)`（`AF_INET` / `AF_INET6`，拒绝非 loopback 地址）与 `unixSocket(canonicalAbsolutePath)`（`AF_UNIX`，固定发送 `Host: localhost`）。
- 完整支持非阻塞/部分读写、HTTP/1.1 状态行与大小写不敏感 Header 解析、`Content-Length` / `Transfer-Encoding: chunked` / EOF 完结、最大响应字节上限（防 OOM）、总请求截止时间、Swift Task 取消与确定性关闭。
- **硬性安全限制**：禁用环境 HTTP 转发、**严禁跟随重定向（3xx 视为非成功并直接返回）**、禁用 Cookie/缓存/默认凭据。

### 6.2 连接级（Per-Descriptor）端点身份强证明

每个控制面操作绑定当前 `(instanceId, generation, resolvedEndpoint)`，且**身份证明严格限定在本次已建立的连接描述符上，在写入任何 mutation 字节之前完成；断线重连必须重新证明**：

1. **Unix Domain Socket**：连接建立后在已连接 fd 上读取 Darwin `LOCAL_PEERPID` 与 `LOCAL_PEERCRED`，校验 `peerUID == getuid()`，并核验 `peerPID` 的内核三元组 `(pid, startTimeEpochUs, executablePath)` 与该实例当前已验证受管运行记录完全一致。
2. **Loopback TCP**：连接建立后、**发送任何字节前**，通过 `getsockname` / `getpeername` 取得客户端已连接 fd 的本地/远端四元组与地址族 `(clientAddr, clientPort, peerAddr, peerPort, family)`；随后通过 Darwin `libproc`（`PROC_PIDLISTFDS` + `PROC_PIDFDSOCKETINFO`，校验 **`tcpsi_state == TSI_S_ESTABLISHED`**）在当前受管进程（及其已验证子进程）的文件描述符表中精确匹配**反序已建立四元组** `(local == peerAddr:peerPort, foreign == clientAddr:clientPort, family)`，并紧接着再次复核该进程 `(pid, startTimeEpochUs, executablePath)` 与 `generation` 均未变化。
3. **Fail Closed**：若上述连接级归属证明不可得或出现歧义，立即禁用该传输上的全部控制面写操作（如 TCP 无法证明，仅保留经验证的 Unix 写入或禁用全部控制写入）；停止流程直接走经独立 `(pid, uid, startTimeEpochUs, executablePath)` 核验的进程信号关闭。
