# ProcKeep

[简体中文](README.zh-CN.md)

Native macOS background service, LaunchAgent guard, environment sync, and sleep control manager (`ProcKeep.app` and `prockeep` CLI) for Apple Silicon (`arm64`).

## Overview

ProcKeep consolidates headless CLI daemons under one app identity and provides focused runtime controls with zero macOS TCC privacy permissions:

- **Daemon supervision**: Run CLI daemons (`ollama`, `caddy`, `syncthing`, `cloudflared`, `redis`, or custom executables) with 10 MB log rotation, TCP port health probes, conflict takeover, exponential backoff restart, startup policies (`manual`, `restore`, `always`), built-in templates, optional update commands, and per-service `preventSleep`.
- **LaunchAgent guard**: Manage third-party `~/Library/LaunchAgents` (enable, disable, reveal, move to Trash, crash-safe transactional takeover, or permanently block with automatic interception of resurrected plists), inspect `/Library/LaunchAgents` and `/Library/LaunchDaemons` read-only, and receive real-time `kqueue` alerts on newly written launch items.
- **Session environment sync**: Manage global variables in `~/.config/prockeep/env.json`, mask sensitive values in the UI, verify `launchctl getenv` state, and propagate active variables to managed services and GUI apps.
- **Sleep control**: Toggle `caffeinate` Keep Awake (with service-linked sleep prevention) and lid-closed Clamshell Awake via a least-privilege user-scoped `sudoers.d` rule (`/private/etc/sudoers.d/prockeep-clamshell-<username>`, strictly limited to `pmset -a disablesleep 0/1`) with battery pause, `<= 20%` low-battery guard, optional auto-off timer, pipe-EOF crash watchdog, and automatic relaunch restoration for permanent mode.
- **Native UX & Agent-friendly CLI**: Adaptive System/Light/Dark appearance, bilingual EN/ZH UI, standalone Settings (`⌘,`) and About windows (manual GitHub Releases update check), optional menu bar icon (off by default), optional Dock-hide background mode, Carbon global hotkeys, zero third-party dependencies, zero `UserDefaults`, strict XDG paths, and zero symbolic links.

## Quick start

Requirements: macOS 14.0+ on Apple Silicon (`arm64`).

### Install via Homebrew Tap

```sh
brew tap iuhgnauh/tap
brew trust iuhgnauh/tap
brew install --cask prockeep
```

Releases are ad-hoc signed without an Apple Developer ID. If Gatekeeper blocks the first launch, run:

```sh
xattr -dr com.apple.quarantine /Applications/ProcKeep.app
```

or allow it in **System Settings > Privacy & Security**.

### Build from source

Requires Swift 6.0+. Installs `/Applications/ProcKeep.app` and copies `~/.local/bin/prockeep` without symbolic links:

```sh
make install
export PATH="$HOME/.local/bin:$PATH"
prockeep status
```

To uninstall:

```sh
make uninstall
```

## Usage

Launch `/Applications/ProcKeep.app` or run commands with `prockeep`:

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

Run `prockeep --help` or `prockeep help <command>` for full CLI options. Pass `--json` for structured output and stderr JSON errors, `--offline` to bypass RPC, and `--non-interactive` in scripts or AI agents to fail immediately instead of prompting for administrator authorization. `prockeep settings --launch-at-login on|off` requires the running app and cannot be combined with `--offline`.

## Permissions

| Capability | Required permission | Notes |
| :--- | :--- | :--- |
| Daemon supervision, LaunchAgent guard, env sync, Keep Awake, global shortcuts | None | Zero TCC permissions (global hotkeys use Carbon `RegisterEventHotKey`) |
| Clamshell Awake (optional) | One-time administrator prompt | Installs `/private/etc/sudoers.d/prockeep-clamshell-<username>` scoped strictly to `pmset -a disablesleep 0/1`; revoke anytime via Sleep Control or `prockeep clamshell remove-helper` |
| New LaunchAgent alerts (optional) | macOS Notifications | Requested only when system notifications are used for newly discovered launch items |

## Architecture

- **`ProcKeepCore`**: Pure Foundation and Darwin library for XDG paths, JSON config and state ledger, command-line parser, recipes, transactional LaunchAgent importer, LaunchAgent guard and system scanner, `posix_spawn` supervisor, `ClamshellManager`, environment planner, and `0600` UNIX socket JSON-RPC 2.0 server (`prockeep.sock`).
- **`ProcKeepCLI` (`prockeep`)**: Standalone CLI client bundled in `ProcKeep.app/Contents/MacOS/prockeep` and copied to `~/.local/bin/prockeep`.
- **`ProcKeepUI` & `ProcKeepApp`**: SwiftUI and AppKit interface with Background Items, Environment, and Sleep Control views, standalone Settings and About windows, optional `NSStatusItem` menu bar controls, Carbon hotkeys, and Dock-hide background lifecycle.

## Documentation

- [Changelog](CHANGELOG.md)
- [Contributing](CONTRIBUTING.md)
- [Security](SECURITY.md)
- [Releasing](RELEASING.md)
- Companion suite utilities: [IconKeep](https://github.com/iuhgnauh/iconkeep) and [KeyWash](https://github.com/iuhgnauh/keywash)

## License

[MITNC-1.0](LICENSE) (MIT + NO CLAUDE; Anthropic, PBC and its affiliates, personnel, and automated systems are excluded from all rights).
