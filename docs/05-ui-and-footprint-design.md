# 05 · 原生界面设计、Quill 控件移植与物理内存门禁

> 状态：`v1.0-approved`（2026-12-27）

---

## 1. MVVM 架构与极低资源占用铁律

`Sources/PiplyApp` 严格遵循单向数据流 MVVM，仅依赖 `PiplyCore`：

- **AppKit 外壳**：
  - `AppDelegate`：最早抢占 `owner.lock`，执行启动对账/认领，启动 `ControlSocketServer`，创建 `NSStatusItem` 与菜单栏控制器，并以 `applicationShouldTerminate`（`.terminateLater`）编排退出流程。
  - `MenuBarPanelController`：`NSStatusItem` + 无边框 `.nonactivatingPanel` `MenuPanel`（在 `macOS 27+` 下使用 `#if compiler(>=6.4)` + `#available(macOS 27, *)` 守卫 `NSStatusItemExpandedInterfaceDelegate`，同时完整支持 macOS 14–26 的点击切换路径）。
  - `WorkspaceWindowController`：透明标题栏 + 毛玻璃侧边栏的按需懒加载工作台窗口（`⌘1–⌘4`），仅在用户主动打开时创建。
- **确定性资源释放**：
  - **冷启动零 SwiftUI**：开机自启拉起自启实例后，只要用户未点击菜单栏图标，不实例化任何 SwiftUI 视图树或主窗口；
  - **关闭即销毁**：面板 `dismiss()` 与工作台 `windowWillClose` 均立即取消全部刷新 Task、监听、Timer、`LocalHTTPTransport` 活动请求与日志 tail，并执行 **`contentViewController = nil`**；
  - **Zero-Polling Idle**：面板与窗口均关闭时 UI 轮询数为 **0**；状态变更由内核 `kqueue`（`DispatchSourceProcess`）驱动；若实例显式启用 `healthCheck`，仅由低开销 `HealthMonitor` 按配置周期执行纯 POSIX 探活（断网自动暂停）。

---

## 2. 选择性移植 Quill 控件库

仅从 `Quill` 移植设计 Token 与轻量基础控件至 `Sources/PiplyApp/Design/`，**绝不引入 `QuillCore` 耦合，亦不引入重型 Metal 连续动画背景**：

- **移植组件**：`PiplyTheme`（动态浅/深色语义色板）、`WindowMaterial`（`.underWindowBackground` / `.sidebar` 毛玻璃）、`PressFeedback`、`PiplyButtonStyle`（primary/secondary/caution/destructive）、`PiplyToggleStyle`、`PiplySegmentedPicker`、`PiplySelectMenu`、`PiplyStepper`、`PiplyField`、`ToolbarAction`、`PreferenceGroup` / `PreferenceRow`。
- **边界与无障碍约束**：
  - 菜单栏图标正常态使用 `isTemplate = true` 单色模板矢量；带告警彩色圆点时设 `isTemplate = false`，必须按 `button.effectiveAppearance` 显式区分浅/深色主图形颜色，避免暗色模式图标发黑；
  - 实例行布局须兼容长 IPv6 地址（如 `[::1]:10808`）与长名称标签不发生异常截断，兼容浅/深色动态切换、`accessibilityReduceMotion` 与 `accessibilityReduceTransparency`。

---

## 3. 交互结构（纯本地/局域网 SOCKS5 语义）

### 3.1 菜单栏悬浮面板（宽 `416 pt`，日常高频交互）

- **状态三色语义**：菜单栏图标与卡片状态点统一区分 **绿**（进程运行且健康）/ **黄**（进程运行但探活失败降级 `Degraded` 或磁盘二进制待更新 `Update`）/ **红**（进程异常退出、退避或端口冲突）；
- **顶栏**：矢量 Logo + `Piply` + 活跃运行摘要（如 `All 3 running`）+ `[+ 新增]` `[↻ 刷新]` `[⚙ 工作台]`；
- **实例卡片列表**：
  - 第一行：三色状态灯 + 实例名 + 远端白名单端点（若有）+ `PiplyToggleStyle` 一键启停；
  - 第二行（单行防折行）：模式/降级徽章（`Streams` / `Degraded`）+ 磁盘变更提示（`Update`，点击直接重启）+ RTT/探活延迟 + 活跃流量门控的实时速度与丢包率 + 紧凑文字操作区（`Copy` / `Logs` / `⋯` 菜单含 `Probe SOCKS5`、`Restart Instance`、`Switch Exit`）；
- **底栏**：`Preferences` + 版本徽章 + `Quit ⏻`。

### 3.2 按需管理工作台（`⌘1–⌘4`）

1. **实例（`⌘1`）**：实例列表 + 配置编辑（互斥 `externalConfig` / `template` / `none` 表单与 `bindPolicy` 显式确认）+ 一键 5 阶段 SOCKS5 测试 + 有界脱敏日志终端；当该插件具备已验证 L2 能力时，按能力动态展示 **出口切换 / 活跃流表（仅展示支持的按名称批量断开与命中范围预览）/ 安全契约诊断（仅白名单字段与未知路径类型元数据）**；
2. **插件（`⌘2`）**：已加载内置与用户插件、信任状态、二进制路径状态、`一键被动诊断（plugin doctor）`、打开用户插件目录、重载插件；
3. **诊断（`⌘3`）**：批量 SOCKS5 5 阶段验证、端口冲突/实际监听暴露审计、环境与 Socket 自检；
4. **设置（`⌘4`）**：登录自启（`LoginItemService` 实时反映 `SMAppService.mainApp.status`，清晰区分 `.enabled` / `.requiresApproval` / `.notRegistered` / 开发态不支持）、退出策略（`stop` / `detach` / `ask`）、默认端口池、CLI 软链状态（安装前检查冲突，拒绝覆盖外部文件或异主 symlink）。

---

## 4. 分阶段物理内存实测门禁（`ri_phys_footprint`）

衡量口径统一使用 Darwin `proc_pid_rusage` 的 `ri_phys_footprint`（`1 MiB = 1,048,576 B`），在 stripped `arm64` Release `Piply.app` 上实测并记录 macOS 版本与芯片型号（子进程内存与瞬时 CLI 峰值单独列报）：

| 阶段 | 必测场景（每场景静置 60s 后连续采样 5 分钟） | 硬性门槛 |
| --- | --- | --- |
| **M1a 早期门禁** | 1. 冷启动空闲；<br>2. 托管 3 个测试子进程空闲；<br>3. 连续开关菜单栏面板 20 次后空闲 | App PID **`p95 < 25 MiB`**；均值 CPU **`< 0.1%`** 单核；后台定时探活 **`= 0`**（若热闲置超标，先评估最小 AppKit 面板再扩展 SwiftUI） |
| **M1c 完整终检** | 在完整 4-Tab 工作台与契约检查器落地后，重跑全部 4 场景：冷闲置、3 子进程闲置、20 次面板+工作台开关后闲置、查看大响应后关闭闲置 | 同上全部硬性门槛 |
