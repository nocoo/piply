# 01 · 项目概述、架构不变量与总体分层

> 状态：`v1.0-approved`（2026-12-27）

---

## 1. 产品定位与职责边界

**Piply** 是一款面向 macOS 14+（Apple Silicon `arm64`）的极简、极低资源占用、插件化 **本地 / 局域网多协议统一 SOCKS5 端点管理器**，将不同底层传输协议统一封装为本机标准 `RFC 1928` SOCKS5 入口，由共享同一 `PiplyCore` 内核的双生原生产物构成：

- **`Piply.app`**（可执行体 `PiplyApp`）：无特权、零沙盒、纯原生 AppKit + SwiftUI 菜单栏应用（`LSUIElement = true`、`NSStatusItem` + 无边框毛玻璃悬浮面板 + 按需懒加载管理工作台）。
- **`piply`**（可执行体 `piply`）：位于 `Piply.app/Contents/MacOS/piply` 的轻量 C-shim 分发器，通过 `execv` 复用 `PiplyApp` 主体二进制并自动进入 CLI 模式，避免重复链接 Swift 运行时，支持人类可读输出、`--json` 机器信封与 `--skill` 内置 Agent 手册。

### 明确的非目标（Out of Scope）

- **零系统接管与零特权**：不请求 root，不创建虚拟网卡（`utun`），不修改 macOS 系统网络设置，不引入 System Extension。
- **下游协议中立**：仅提供标准本地/局域网 SOCKS5（及被管传输插件自带的本地 HTTP）端点管理、生命周期守护、SOCKS5 协议验证与可插拔观测控制；不耦合或改写任何外部客户端配置。
- **零协议硬编码**：`PiplyCore` 与 `PiplyApp` 不含任何针对特定传输客户端（如 `yamabiko`）的硬编码分支，全部遥测展示与运行期管理均由声明式插件清单驱动。
- **仅 Apple Silicon `arm64`**：不构建 `x86_64` 或 universal 二进制。

---

## 2. 架构不变量

| 维度 | 强制规范 | 自动化门禁 |
| --- | --- | --- |
| **Bundle 与签名标识** | Bundle ID **`ai.hexly.piply`**；CLI 签名 ID **`ai.hexly.piply.cli`** | `P1` 校验 `Info.plist`；发布签名先签 CLI 再签 App |
| **APFS 大小写安全** | GUI 可执行体 `PiplyApp`，CLI 可执行体 `piply` | 杜绝大小写不敏感 APFS 覆盖冲突；伴生程序缺失返回保留码 `127` |
| **构建与依赖** | **Swift 6（Strict Concurrency）+ 纯 SwiftPM**，零 Xcode（禁止 `.xcodeproj`），**零第三方 SwiftPM 依赖** | `S1` `-warnings-as-errors`；`G2` 标记 N/A |
| **架构与版本** | `arm64` only，最低 `macOS 14.0` | `P1` 校验双 Mach-O `arm64` 与 minOS `14.0` |
| **包体积上限** | 最终 `Piply.app` **总字节数 `< 8,000,000` 字节**（唯一权威阈值） | `P1` 统计全包所有文件总字节数 |
| **宿主配置格式** | **纯 JSON**（`config.json`、`instances.json`、`manifest.json`）+ `schemaVersion` 保护 + 损坏隔离 | 未来版本拒绝覆写；损坏归档 `.corrupt-<ts>` |
| **文件与环境安全** | 私有目录 `0700`、宿主新建私密文件首次打开即 `0600`；外部私密配置须本用户所有、非 symlink 且 **`(st_mode & 0o7777) ∈ {0o400, 0o600}`**；子进程仅传最小化白名单环境 | `L1` / `L3` 覆盖 `0444`、symlink 与环境过滤测试 |
| **空闲资源预算** | Stripped `arm64` Release `Piply.app` 静置 60s 后 5 分钟采样（Darwin `ri_phys_footprint`，`1 MiB = 1,048,576 B`） | App PID **`p95 < 25 MiB`**、均值 CPU **`< 0.1%`** 单核、后台定时探活 **`= 0`** |

---

## 3. 总体分层架构

```mermaid
flowchart TB
    subgraph Entry["Entrypoints (Apple Silicon arm64)"]
        APP["PiplyApp (AppKit NSStatusItem + MenuPanel + 懒加载工作台)"]
        SHIM["piply (C-shim -> 规范化路径 -> PIPLY_CLI_DISPATCH=1 execv PiplyApp)"]
    end

    subgraph Core["PiplyCore (Pure Swift 6 · Foundation + Darwin · Zero AppKit)"]
        RES["PluginResourceResolver (测试注入 -> App Resources -> B1 同级 -> Bundle.module/Plugins)"]
        CFG["Config & InstanceStore (JSON + schemaVersion + 严格锁序 flock + 原子写盘)"]
        PLG["PluginEngine (版本化 Schema 校验 + 信任锁 + 类型化模板渲染)"]
        PROC["ProcessSupervisor (单会话门控 Spawn + 亲生/认领双回收 + 退避状态机)"]
        SOCKS["SOCKS5Verifier (5 阶段分层验证: 归属/握手/认证/CONNECT/回环收发)"]
        HTTP["LocalHTTPTransport (Darwin AF_UNIX + Loopback HTTP/1.1 · 零重定向/直连)"]
        CAPS["CapabilityEngine (effectClass 隔离 + 连接级端点强证明 + 契约漂移诊断)"]
        IPC["ControlSocket (piply.sock 0600 · PEERCRED · 有界帧 · requestId 去重)"]
        CLI["CLIRouter & EmbeddedSkill (唯一 CLI 入口 · 退出码 0..5)"]
    end

    subgraph Builtins["Built-in Plugins"]
        P1["yamabiko (L1 + passiveRead metrics/status + 独立门控 L2 管理)"]
        P2["ssh-socks (Pure L1 非交互前台 OpenSSH -D)"]
    end

    APP --> CLI
    SHIM --> APP
    APP --> RES & CFG & PLG & PROC & SOCKS & CAPS & IPC
    CLI --> IPC
    CLI -. "持 owner.lock 离线直连" .-> RES & CFG & PLG & PROC & SOCKS & CAPS
    CAPS --> HTTP
    PLG --> RES --> P1 & P2
```

### SwiftPM 模块划分

- **`PiplyCore`**（库目标）：纯 `Foundation` + `Darwin`，严禁 `import AppKit` / `SwiftUI`，承载全部业务逻辑、文件锁、进程守护、SOCKS5 协议验证、本地 HTTP/1.1 传输器、插件引擎、IPC 与 CLI 路由；承担 **90/90/85** 单元测试覆盖率门禁。
- **`PiplyApp`**（可执行目标）：极薄的 AppKit + SwiftUI 外壳与严格 MVVM 视图模型（`@Observable @MainActor`），仅依赖 `PiplyCore`；入口 `PiplyAppMain` 优先分流 `PIPLY_CLI_DISPATCH=1` 至 `PiplyCore.CLIRouter`，未命中时才启动 `NSApplication`。
- **`PiplyCLI`**（开发期独立可执行目标）：直接调用 `PiplyCore.CLIRouter.run`，便于开发调试 `swift run piply`；发布打包时以编译后的 C-shim 替代，保证单份 Swift 运行时。

---

## 4. 双 CLI 路径与统一插件资源解析器

### 4.1 双入口零分叉契约

1. `PiplyCLI/main.swift` 与 `PiplyApp/PiplyAppMain.swift` 共用唯一 `PiplyCore.CLIRouter`。
2. `scripts/piply-shim.c` 使用 `_NSGetExecutablePath` + `realpath` 规范化自身路径（兼容 Homebrew/用户目录 symlink），拼接同目录 `PiplyApp`，设置 `PIPLY_CLI_DISPATCH=1` 后执行 `execv`。若伴生二进制缺失或无法执行，向 `stderr` 报错并以保留退出码 **`127`** 退出。
3. `PiplyAppMain` 在任何 `NSApplication.shared` 调用和子进程创建之前检测 `PIPLY_CLI_DISPATCH=1`，**立即 `unsetenv("PIPLY_CLI_DISPATCH")`** 防止传递给受管子进程，随后运行 `CLIRouter` 并以真实业务退出码（`0..5`）调用 `Darwin.exit`。
4. 仅在 `PIPLY_TEST_MODE=1` 下，`PiplyAppMain` 接受内部 `--headless-owner` 选项，以无 GUI 模式持有 `owner.lock` 并监听 `piply.sock`，供 L4 E2E 测试完整覆盖在线 Socket 路径。

### 4.2 统一插件资源解析器（`PluginResourceResolver`）

内置插件源码位于 `Sources/PiplyCore/Resources/Plugins/`，`Package.swift` 中为 `PiplyCore` 声明 `.copy("Resources/Plugins")`。按 SwiftPM `Resource.copy(_:)` 语义，目录末段 `Plugins` 被置于 `Bundle.module.resourceURL` 顶层（即 **`Bundle.module.resourceURL/Plugins`**）。

B1 构建与 P1 组装分别将同一目录树复制到 `b1-bins/Resources/Plugins/` 与 `Piply.app/Contents/Resources/Plugins/`。运行时按如下严格顺序解析（**严禁回退当前工作目录 `cwd`**）：

1. 仅在 `PIPLY_TEST_MODE=1` 下生效的显式测试注入目录（打包检查与无覆盖测试严禁设置该项）；
2. 当前 `.app` Bundle 下的 `Contents/Resources/Plugins`；
3. 当前可执行文件所在目录同级的 `Resources/Plugins`（支撑 B1 裸目录 L4 运行）；
4. SwiftPM 开发态的 `Bundle.module.resourceURL/Plugins`。

若上述路径均未找到合法内置插件目录，立即返回确定性错误并使门禁失败。
