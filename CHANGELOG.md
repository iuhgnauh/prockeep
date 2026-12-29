# Changelog

All notable changes to ProcKeep are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.0.1] - 2026-12-30

### Added

- Initial `ProcKeep` macOS app and `prockeep` CLI (`ProcKeepCore`, `ProcKeepUI`, `ProcKeepCLI`, `ProcKeepApp`) for Apple Silicon (`arm64`) with zero TCC privacy permissions.
- Single-identity headless daemon supervision with 10 MB log rotation, TCP port health probes, conflict takeover, exponential backoff restart, configurable startup policies (`manual`, `restore`, `always`), built-in service templates, optional update commands, and per-service sleep prevention (`preventSleep`).
- LaunchAgent real-time guard (`kqueue` directory watching), user `~/Library/LaunchAgents` management with crash-safe transactional takeover and permanent blocklist auto-interception, plus read-only `/Library/LaunchAgents` and `/Library/LaunchDaemons` inspection with code-signer and root-owned helper binary detection.
- Global session environment manager with UI masking, `launchctl getenv` verification, and shell sync.
- Sleep Control featuring `caffeinate` Keep Awake and `pmset disablesleep` Clamshell Awake with user-scoped `sudoers.d` rule, battery pause, `<= 20%` low-battery guard, optional auto-off timer, pipe-EOF crash watchdog, and relaunch restoration for permanent mode.
- Adaptive System/Light/Dark interface, bilingual English and Simplified Chinese UI, 3-item sidebar, standalone Settings (`⌘,`) and About windows with manual GitHub Releases update check, optional monochrome menu bar icon, Dock-hide background mode, Carbon global hotkeys, and agent-friendly CLI (`--json` stderr errors, `--non-interactive`, per-command `--help`, and `prockeep agents`).
