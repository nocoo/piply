<p align="center"><img src="logo.png" width="128" alt="Piply logo" /></p>
<h1 align="center">Piply</h1>
<p align="center">原生 macOS 菜单栏与 CLI：统一管理本机或局域网的 SOCKS5 传输端点。</p>
<p align="center"><a href="docs/README.en.md">English</a></p>

## 这是什么

Piply 将不同的本地传输程序统一为标准 SOCKS5（RFC 1928）端点。它面向需要在 macOS 上管理本机或局域网传输的使用者；不提供公共转发服务、系统级 VPN 或路由劫持。应用 `Piply.app` 与命令行 `piply` 共用核心，后者通过经当前用户身份验证的 `0600` 本地 Unix 域套接字（`piply.sock`，无 TCP、免 Token）访问应用。

## 功能

- 原生 Swift 6 / SwiftPM，零第三方 Swift 依赖；macOS 14+、Apple Silicon（`arm64`）。
- 统一管理声明式 JSON 传输插件；内置 `ssh-socks` 与 `yamabiko`。
- 进程托管、自动启动、日志脱敏、5 阶段 SOCKS5 验证、按需开启的应用层健康检查与指数退避自愈（含切网/唤醒恢复）、以及磁盘二进制变更感知（`binaryOutdated`）。
- `Piply.app` 菜单栏（绿/黄/红三态指示）与 `piply` CLI（`status`、`restart --all --wait-probe`、`check`、`logs --tail`、`--skill`）。发布包体积目标小于 8 MB，空闲 `phys_footprint` 目标小于 25 MiB。

## 使用

### 安装与 CLI

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build.sh --no-sign
mkdir -p /Applications
cp -R build/release/Piply.app /Applications/Piply.app
open -a /Applications/Piply.app
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/Piply.app/Contents/MacOS/piply "$HOME/.local/bin/piply"
piply --version && piply doctor --json
```

将 `~/.local/bin` 加入 `PATH`。也可在菜单栏选择 **Piply → Settings → Install CLI**；用实际签名身份替换 `--no-sign` 可构建签名版本。构建前请确保已安装完整 Xcode。将外部二进制放在 `~/.local/bin/` 或 `/opt/homebrew/bin/`；外部配置放在 `~/.config/<plugin>/`，目录权限为 `700`，配置文件必须是非符号链接的普通文件且权限为 `600` 或 `400`。Piply 仅在 `~/Library/Application Support/Piply/` 保存非秘密实例元数据和有界日志。

### 注册并验证端点

菜单栏 **`+`** 或 CLI 都可注册；以下使用内置 `ssh-socks`，需有可访问的 SSH 主机与系统 `ssh`：

```sh
piply add \
  --id lab-ssh \
  --name "Lab SSH (10801)" \
  --plugin ssh-socks \
  --config-mode none \
  --socks 127.0.0.1:10801 \
  --var ssh_target=user@host.example.internal \
  --bind-policy loopbackOnly \
  --auto-start \
  --json
piply start lab-ssh --json
piply status --json
piply check lab-ssh --json
```

`piply plugin list --json` 查看插件；`piply --help` 查看完整命令；`piply --skill` 输出面向自动化与运维的完整内置 CLI 技能手册。

## 开发

```sh
bash scripts/setup-hooks.sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/build.sh --no-sign
```

| 路径 | 用途 |
| --- | --- |
| `Sources/PiplyApp/` | 原生菜单栏与工作台；`Resources/` 为应用元数据 |
| `Sources/PiplyCLI/` | `piply` CLI 入口 |
| `Sources/PiplyCore/` | 插件、进程、SOCKS5、IPC、配置与 CLI 核心 |
| `Sources/PiplySpawnBridge/` | Darwin 进程桥接 |
| `Tests/` | 单测、集成测试与端到端测试 |
| `scripts/` | 构建、图标、覆盖率与质量门禁 |

应用图标由 `scripts/make-icon.swift` 从根目录透明 `logo.png` 生成；无须单独维护二进制图标。

## 测试

```sh
PIPLY_TEST_MODE=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

完整测试包括 `PiplyCoreTests`、`PiplyIntegrationTests` 和 `PiplyE2ETests`。端到端测试使用已构建的 `build/release/Piply.app`；若尚未构建，请先运行上节构建命令。测试使用隔离的短 `/tmp/piply-*` 路径，不操作用户配置。仓库门禁另设 `bash scripts/check-coverage.sh 90 90 85`。

## 技术栈

Swift 6、SwiftPM、AppKit / SwiftUI、Foundation、Darwin 进程与 IPC API；无第三方 Swift 包。标准 SOCKS5 与版本化 JSON 插件契约提供传输中立的边界。

## 文档

- [中文设计索引](docs/README.md) · [概述与架构](docs/01-overview-and-architecture.md)
- [插件协议](docs/02-plugin-protocol-and-capabilities.md) · [进程与 SOCKS5](docs/03-process-lifecycle-and-socks5.md)
- [CLI 与技能协议](docs/04-cli-and-skills-protocol.md) · [原生 UI](docs/05-ui-and-footprint-design.md) · [CI 与测试](docs/06-ci-testing-and-roadmap.md)
- [安装技能](.agents/skills/piply-setup/SKILL.md) · [操作技能](.agents/skills/piply-ops/SKILL.md) · [插件开发技能](.agents/skills/piply-plugin-author/SKILL.md)

## 许可证

[MIT](LICENSE)。
