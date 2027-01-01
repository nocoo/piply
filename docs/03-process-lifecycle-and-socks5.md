# 03 · 进程托管、并发仲裁与 SOCKS5 分层验证

> 状态：`v1.0-approved`（2026-12-27）

---

## 1. 单一规范化根目录与严格锁序

配置根优先级：**`--config-dir <path>` > `PIPLY_CONFIG_DIR` > `~/Library/Application Support/Piply/`**。所有状态、锁与 Socket 统一归属于同一个规范化根（避免跨路径竞态）：

```text
<ConfigRoot>/                       # 0700
├── config.json                     # 0600，全局偏好（schemaVersion: 1）
├── instances.json                  # 0600，实例清册（仅非敏感元数据）
├── trust.json                      # 0600，用户插件信任指纹记录
├── piply.sock                      # 0600，App 在线控制 Socket（UTF-8 <= 103B）
├── plugins/                        # 用户自定义插件目录
├── locks/                          # 0700，POSIX flock 锁（FD_CLOEXEC）
│   ├── owner.lock                  # 在线 App 与离线写者的唯一所有权互斥锁
│   ├── registry.lock               # 串行化 config/instances/trust RMW
│   └── inst-<id>.lock              # 单实例生命周期锁
└── runtime/                        # 0700
    ├── <id>.pid.json               # 0600，运行态/占位记录
    ├── <id>.gen                    # 0600，单调递增 generation
    └── <id>/gen-<g>.rendered       # 0600，模板模式每代渲染产物

日志目录：
- 默认配置根下：~/Library/Logs/Piply/ (0700)
- 使用 --config-dir / PIPLY_CONFIG_DIR 覆盖时：<ConfigRoot>/logs/ (0700)
```

### 1.1 单向加锁顺序（杜绝死锁）

所有跨锁嵌套严格遵循固定顺序：**`owner.lock` → `registry.lock` → 按字典序排序的 `inst-<id>.lock`**。任何锁文件描述符打开时强制设置 `FD_CLOEXEC`，绝不泄漏给子进程。

### 1.2 在线 App 与离线 CLI 写入仲裁

1. **`PiplyApp` 所有权围栏**：App **在执行首个状态变更或启动对账操作（含残留 `starting` 恢复、认领、清理旧 `piply.sock`）之前即抢占独占 `owner.lock`**，并全程持有直至退出收尾完全结束。
2. **离线 CLI 独占租约**：当 CLI 无法连接 `piply.sock` 而需执行写操作时，必须获取同一把 `owner.lock` 并保留至状态落盘或回滚完成。若锁被 App 占用，说明 App 在线或正在启停，短重试走 Socket 或明确返回忙碌，绝不允许在线 App 与离线 CLI 并行变更状态。
3. **短锁预留 + CAS 提交**：慢 I/O（如等待子进程就绪或优雅关闭）期间释放 `registry.lock`，提交阶段通过 `revision` / `generation` 核对无漂移后再原子写盘（同目录临时文件 `0600` + `fsync` + `rename`）。

---

## 2. 单会话门控 `posix_spawn` 与双路径回收

### 2.1 零孤儿单会话门控协议（规避 `SETPGROUP` + `setsid()` 冲突）

`POSIX_SPAWN_SETPGROUP` 会使子进程出生即成进程组组长，导致随后 `setsid()` 必然返回 `EPERM`。本方案采用**单会话门控机制**：

1. 在 `inst-<id>.lock` 下先原子落盘 `state: "starting"` 占位记录（含 `operationId`、`generation`、`expectedExecutablePath`、`startedAt`）。
2. 创建两根私有管道：`readyPipe`（子→父）与 `goPipe`（父→子）。
3. 通过 `posix_spawn` 启动极短命门控进程（`PiplyApp --exec-gate` 内部模式）：**仅设 `POSIX_SPAWN_CLOEXEC_DEFAULT`（不设 `POSIX_SPAWN_SETPGROUP`）**，通过 `posix_spawn_file_actions` 显式映射目标标准 I/O 与两条管道子端 fd。
4. 门控子进程首先调用并强制校验 **`setsid() != -1`**（建立独立新会话与进程组，保证 `sid == pgid == childPID`，彻底脱离控制终端以支撑 `detach`），随后向 `readyPipe` 写入 1 字节就绪信号，再阻塞读取 `goPipe`。
5. 父进程收到 `readyPipe` 信号后，立即查询 Darwin `PROC_PIDTBSDINFO` 读取内核真实 `(uid, pid, pgid, sid, startTimeEpochUs)`，在同一锁内原子升级记录为 `pendingExec`（含真实 `pid` 与 `startTimeEpochUs`），落盘成功后再向 `goPipe` 写入 `GO` 字节放行子进程 `execve` 目标二进制；若父进程崩或写盘失败导致 `goPipe` EOF，门控子进程在 `execve` 前直接自退，彻底消灭 Spawn↔落盘孤儿窗口。
6. `execve` 完成后核验真实 `executablePath`、SOCKS5 监听归属与 `bindPolicy`，发布失败立即按已验证身份回滚终止子进程；启动对账（在 `owner.lock` 下）若遇超时 `starting` 占位直接隔离为 `ambiguous`，绝不盲目重复拉起。

### 2.2 亲生子进程 vs 认领（Adopted）进程双回收路径

| 进程来源 | 监听机制 | 退出收割规则 |
| --- | --- | --- |
| **亲生子进程（Direct Child）** | `DispatchSourceProcess(.exit)` | 回调中执行单次非阻塞 `waitpid(pid, &status, WNOHANG)`（处理早退、`EINTR`、返回值 0），获取真实退出码/信号后按 `(instanceId, generation, identity)` CAS 清理记录并决定是否进入退避重试。 |
| **认领进程（Adopted，来自上次 `detach` 或离线 CLI）** | `DispatchSourceProcess(.exit)` + 注册后立即内核身份复核 | **严禁调用 `waitpid` 判死**（非直系子进程必然返回 `ECHILD`）；退出事件到达后按 `(instanceId, generation, identity)` CAS 清理记录并标为 `exited (adopted, status unknown)`。 |

---

## 3. 期望态 / 观测态分离、退出、日志与退避规则

### 3.1 双态分离

- **期望态（`desiredState`）**：`running` \| `stopped`
- **观测态（`observedState`）**：`stopped` \| `starting` \| `stopping` \| `running` \| `portConflict` \| `ambiguous` \| `backoff`

### 3.2 App 退出策略（`stop` / `detach` / `ask`）

`AppDelegate.applicationShouldTerminate` 返回 `.terminateLater`，按以下确定顺序执行：

1. 冻结一切新写入与重试调度，有界等待在途 `starting` 收敛后拍下已验证受管实例快照；
2. 若策略为 `ask`：仅弹窗询问一次并支持取消（若属系统注销/关机触发，执行无弹窗有界默认策略）；
3. **`stop`（默认）**：覆盖全部已验证受管实例（含认领实例），取消全部退避计时器，持久化 `stopping`，按「已通过连接级身份证明的 `/quit`（可选）→ `SIGTERM` → 超时 `SIGKILL`」顺序优雅停止，每步信号前复核 `(pid, uid, startTimeEpochUs, executablePath)`，记录任何未退出残留；
4. **`detach`**：持久化认领记录，取消内部监控与退避，保持子进程独立会话（`sid == pgid == pid`）与独立日志汇；
5. 最后关闭 `piply.sock`、释放 `owner.lock` 并调用 `NSApp.reply(toApplicationShouldTerminate: true)`。

### 3.3 退避重启与单一有界日志汇

- **退避重启**：每 generation 最多维护 1 个可取消重试定时器，采用指数抖动退避 + 滑动时间窗上限 + 稳定运行满阈值后重置计数；配置错误、认证失败、端口占用或违禁绑定等确定性失败**永不重试**；离线与 `detach` 期间明确标为“无常驻看护（直至下次认领）”。
- **单一有界保留日志汇（`logSink`）**：
  - 支持原生滚动日志的插件（如 `yamabiko -log <path>`，1 MB 滚动 `.old`）：将该文件作为唯一保留日志汇，同时将冗余 `stdout`/`stderr` 重定向到 `/dev/null`，确保脱钩长跑也不会出现第二份无界增长文件；
  - 无原生轮转的插件（如 `ssh-socks`）：明确配置 `detachedOutputPolicy`（默认最小日志级别 + 宿主启动前 10 MB 轮转及保留字节上限）；
  - 读取端实施行数 + 字节双上限、控制字符转义与插件脱敏正则全链路过滤。

---

## 4. 5 阶段分层 SOCKS5 验证与 M1 Loopback 强执行

### 4.1 `SOCKS5Verifier` 五阶段独立结果

| 阶段 | 验证内容 | 独立语义 |
| --- | --- | --- |
| **1. `listenerOwnership`** | Darwin `libproc` 核验目标监听套接字属于本受管实例（或其已验证子进程） | 杜绝无关本地进程冒充通过握手 |
| **2. `greeting`** | RFC 1928 `VER=5` 协商、校验服务端返回方法与 `0xFF` 拒绝、记录耗时 | 返回 `0x02` 时独立标为 `authRequired`（不误报宕机） |
| **3. `auth`** | 如启用 RFC 1929 账密验证，校验版本 `0x01`、长度边界与状态字节 | 测试仅使用隔离合成凭据，严禁硬编码或回显真实密码 |
| **4. `connect`** | 发送 RFC 1928 `CONNECT`（域名透传服务端解析），严格校验 `VER`、`REP`、`RSV == 0` 及 IPv4 / Domain / IPv6 三种变长 `BND.ADDR` + `BND.PORT` | 仅证明目标隧道建立成功 |
| **5. `roundTrip`** | 支持可控回显目标（`--echo-target`）随机 nonce 双向收发，或通过 `CONNECT` 复用同一套接字发送最小原始 HTTP/1.1 `GET` 校验 `2xx/3xx` 状态行（`--http-path` / `healthCheck.httpPath`） | 证明真实应用数据转发畅通，捕获“进程存活但隧道黑洞”假活故障 |

### 4.2 M1 Loopback 绑定强执行（Fail Closed）

1. 模板默认显式绑定 `127.0.0.1`（或 `[::1]`）；外部配置无已校验或显式审阅的当前 `bindPolicy` 拒绝无人值守启动；已知配置违反策略在 `spawn` 前直接拒绝。
2. 启动完成后，通过 `libproc` 扫描该受管进程全部实际监听套接字（含 IPv4 / IPv6 / `0.0.0.0` / `::` 通配重叠）：**一旦观测到违禁绑定（如声明 `loopbackOnly` 但实际监听通配地址，或 `metrics`/`control` 暴露至非本机地址），立即判就绪失败、终止该已验证 generation 并禁止自动重试**，同时输出实际监听地址与同端口附带协议明细。
3. 任何认证凭据严禁拼入 `socks5://` URI、命令行参数或系统剪贴板。

---

## 5. 按需应用层健康检查、假活自愈与磁盘二进制变更感知

### 5.1 应用层假活自愈（`HealthMonitor`）

1. **按实例显式开启（默认关闭，零后台轮询）**：每个实例可在 `InstanceDefinition.healthCheck` 中声明 `target`（`host:port`）、可选 `httpPath`（如 `/generate_204`）、`intervalSec`（默认 `60`）、`timeoutMs`（默认 `5000`）与 `failureThreshold`（默认 `3`）。
2. **纯 POSIX 低开销探测**：复用 `SOCKS5Verifier` 建立 `CONNECT` 隧道后在同一 fd 上执行应用层 HTTP 探活（不引入 `URLSession`），探测结果实时写回 `InstanceSupervisor` 健康态（`healthy | degraded | dead | unknown`、`latencyMs`、`consecutiveFailures`、`lastError`）。
3. **指数退避自愈重启**：连续失败达到阈值后，走现有 `InstanceSupervisor.restart` 事务锁优雅重启，并按 **`15s → 60s → 300s → 900s`** 阶梯指数退避（15 分钟封顶）；任意一次探测成功即清零失败计数与退避阶梯。
4. **切网与唤醒快速恢复**：`AppDelegate` 监听 macOS `NWPathMonitor` 与 `NSWorkspace.didWakeNotification`：彻底断网时暂停探测与自愈（省电免刷日志）；切网恢复或系统唤醒后经 **3 秒防抖** 触发即时探活，连续两次确认假活后秒级触发受退避保护的自愈重启。

### 5.2 磁盘二进制变更感知（`binaryOutdated`）

- 实例启动前 `ExecutableFileStat.capturePreExec` 持久化 `executableSHA256`；运行期快照通过 `UpgradeAcceptanceStore.fileSHA256Hex` 的 `(dev, ino, size, mtime)` stat 缓存比对配置路径 `expectedExecutablePath` 的当前磁盘摘要（同时兼容原子文件替换与符号链接切换）。
- 磁盘摘要不一致时自动在 `piply status --json` 输出 `"binaryOutdated": true`，并在菜单栏与工作台展示可一键重启的 `Update` 徽章；重启生效后自动清零。
