# Piply 系统设计文档索引

> 状态：`v1.0-approved`（2026-12-27，已完成 4 轮独立架构复审收敛）

本目录记录 **Piply**（`ai.hexly.piply`）的完整系统设计、插件协议、进程与 SOCKS5 验证模型、CLI 与 Agent Skill 规范、原生界面与性能预算，以及 CI/测试质量门禁。

## 文档目录

| 编号 | 文档 | 核心内容 |
| --- | --- | --- |
| **01** | [项目概述与总体架构](01-overview-and-architecture.md) | 定位与边界、架构不变量、分层结构、双生 `PiplyApp`/`piply` 入口、统一插件资源解析器 |
| **02** | [插件契约、能力模型与本地 HTTP 传输](02-plugin-protocol-and-capabilities.md) | 发现与信任锁、互斥配置源、Operation Contract 与 `effectClass` 安全白名单、连接级控制端点身份强证明、独立 `LocalHTTPTransport` |
| **03** | [进程托管、并发控制与 SOCKS5 验证](03-process-lifecycle-and-socks5.md) | 单一根与严格锁序、在线/离线仲裁、单会话门控 `posix_spawn`、亲生/认领双回收、单汇有界日志、5 阶段 SOCKS5 验证、Loopback 强门禁 |
| **04** | [CLI 协议、JSON 信封与项目级 Skills](04-cli-and-skills-protocol.md) | `piply` 全命令矩阵、退出码 `0..5`/`127`、Control Socket 帧协议、内置 `--skill` 与 `.agents/skills/` 维护体系 |
| **05** | [原生界面、Quill 控件移植与性能门禁](05-ui-and-footprint-design.md) | Quill 控件库选择性移植、`NSStatusItem` + 无边框 `MenuPanel`、懒加载工作台、`SMAppService` 与分阶段 `ri_phys_footprint` 实测门禁 |
| **06** | [CI 门禁、四层测试与演进路线](06-ci-testing-and-roadmap.md) | `base-ci v2026.29` 原生槽位（`S1..Z1`）、`PIPLY_TEST_MODE=1` 全链路隔离、L1/L3/L4/P1 测试矩阵、上游演进升级验收与分阶段路线图 |
