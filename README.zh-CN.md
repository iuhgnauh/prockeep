# ProcKeep

[English](README.md)

面向 Apple Silicon (`arm64`) 的原生 macOS 后台服务托管、启动项守护、环境变量同步与防休眠管理工具（包含 `ProcKeep.app` 与 `prockeep` CLI）。

## 概览

ProcKeep 将命令行常驻进程收拢到单一应用身份下托管，并提供无需任何 macOS TCC 隐私权限的运行时控制能力：

- **后台进程托管**：统一托管命令行服务（`ollama`、`caddy`、`syncthing`、`cloudflared`、`redis` 或任意自定义可执行文件），支持 10 MB 日志轮转、TCP 端口健康检测、端口冲突接管、指数退避重启、启动策略（`manual`、`restore`、`always`）、内置模板、可选更新命令以及按服务关联防休眠（`preventSleep`）。
- **启动项守护与系统巡检**：管理第三方 `~/Library/LaunchAgents`（启停、访达显示、移至废纸篓、带回滚日志的事务性接管、永久禁止并自动拦截反复重写的 plist），只读巡检 `/Library/LaunchAgents` 与 `/Library/LaunchDaemons`，并通过 `kqueue` 实时监测提醒新写入的后台启动项。
- **会话环境变量同步**：在 `~/.config/prockeep/env.json` 集中管理环境变量，界面自动掩码敏感值，实时校验 `launchctl getenv` 状态并同步至托管服务与图形应用。
- **防休眠与合盖保持运行**：提供基于 `caffeinate` 的保持唤醒开关（支持服务关联保活），以及基于用户级最小权限 `sudoers.d` 规则（`/private/etc/sudoers.d/prockeep-clamshell-<username>`，仅限 `pmset -a disablesleep 0/1`）的合盖保持运行，内置拔电自动暂停、20% 低电量保护、定时自动关闭、管道 EOF 崩溃看门狗以及常驻模式的重启自动恢复。
- **原生体验与 Agent 友好 CLI**：支持跟随系统/浅色/深色主题、中英双语界面、独立「设置」（`⌘,`）与「关于」窗口（支持手动检查 GitHub Releases 更新）、可选单色菜单栏图标（默认关闭）、可选关闭窗口隐藏 Dock 图标、Carbon 全局快捷键，零第三方依赖、零 `UserDefaults`、严格遵循 XDG 目录、不创建符号链接。

## 快速开始

环境要求：macOS 14.0+，仅支持 Apple Silicon (`arm64`)。

### 通过 Homebrew Tap 安装

```sh
brew tap iuhgnauh/tap
brew trust iuhgnauh/tap
brew install --cask prockeep
```

发布版本使用本地 ad-hoc 签名，未经过 Apple Developer ID 公证。若首次启动被 Gatekeeper 拦截，请执行：

```sh
xattr -dr com.apple.quarantine /Applications/ProcKeep.app
```

或在「系统设置 > 隐私与安全性」中选择仍要打开。

### 从源码构建

需要 Swift 6.0+ 工具链。以下命令会安装 `/Applications/ProcKeep.app` 并将 `prockeep` 直接复制到 `~/.local/bin/prockeep`（不创建符号链接）：

```sh
make install
export PATH="$HOME/.local/bin:$PATH"
prockeep status
```

卸载命令：

```sh
make uninstall
```

## 使用

打开 `/Applications/ProcKeep.app`，或通过 `prockeep` CLI 操作：

```sh
prockeep status --json
prockeep ui
prockeep ui settings
prockeep svc add --command "caddy run --config ~/.config/caddy/Caddyfile"
prockeep svc add --command "ollama serve" --port 11434 --prevent-sleep --update-command "brew upgrade ollama"
prockeep svc import-agents
prockeep svc start caddy
prockeep svc update ollama
prockeep svc logs caddy --lines 200
prockeep agents list --json
prockeep agents block com.example.updater
prockeep agents ack --all
prockeep env set HTTP_PROXY http://127.0.0.1:7890
prockeep env apply
prockeep awake on
prockeep clamshell setup
prockeep clamshell on
prockeep clamshell config --pause-on-battery false --auto-off-minutes 60
prockeep clamshell off
prockeep settings --appearance dark --menu-bar on --watch-agents on
prockeep doctor
prockeep reset
```

运行 `prockeep --help` 或 `prockeep help <command>` 查看完整参数。在脚本或 AI Agent 中调用时，可使用 `--json` 获取结构化输出与标准错误 JSON 报错、`--offline` 跳过 RPC，以及 `--non-interactive` 避免触发交互式管理员密码弹窗。`prockeep settings --launch-at-login on|off` 需要依赖运行中的应用，不能与 `--offline` 同用。

## 权限说明

| 能力 | 所需权限 | 说明 |
| :--- | :--- | :--- |
| 后台进程托管、启动项守护、环境变量同步、保持唤醒、全局快捷键 | 无 | 零 TCC 权限（全局快捷键基于 Carbon `RegisterEventHotKey`） |
| 合盖保持运行（可选） | 一次性管理员授权 | 写入 `/private/etc/sudoers.d/prockeep-clamshell-<username>`，仅限 `pmset -a disablesleep 0/1`；可随时在「防休眠」页面或通过 `prockeep clamshell remove-helper` 撤销 |
| 新增启动项通知（可选） | macOS 通知权限 | 仅在启用新启动项系统通知提醒时请求 |

## 架构

- **`ProcKeepCore`**：纯 Foundation 与 Darwin 核心库，负责 XDG 路径、JSON 配置与状态账本、命令行解析、内置模板、事务性 LaunchAgent 接管、启动项守护与系统巡检、`posix_spawn` 进程监督、`ClamshellManager`、环境变量规划器以及 `0600` 权限 UNIX 套接字 JSON-RPC 2.0 服务（`prockeep.sock`）。
- **`ProcKeepCLI`（`prockeep`）**：独立命令行客户端，打包在 `ProcKeep.app/Contents/MacOS/prockeep` 并复制到 `~/.local/bin/prockeep`。
- **`ProcKeepUI` 与 `ProcKeepApp`**：SwiftUI 与 AppKit 桌面界面，提供后台项目、环境变量与防休眠三大面板、独立「设置」与「关于」窗口、可选 `NSStatusItem` 菜单栏控制、Carbon 全局快捷键及隐藏 Dock 后台生命周期管理。

## 相关文档

- [更新日志](CHANGELOG.md)
- [参与贡献](CONTRIBUTING.md)
- [安全策略](SECURITY.md)
- [发布流程](RELEASING.md)
- 同套件工具：[IconKeep](https://github.com/iuhgnauh/iconkeep) 与 [KeyWash](https://github.com/iuhgnauh/keywash)

## 许可证

[MITNC-1.0](LICENSE)（MIT + NO CLAUDE；禁止 Anthropic, PBC 及其关联方、人员和自动化系统以任何形式使用本代码）。
