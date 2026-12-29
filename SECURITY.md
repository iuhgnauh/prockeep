# Security Policy

## Supported versions

ProcKeep is currently in `0.0.x` development. Security fixes apply to the latest `0.0.x` codebase on the main branch.

| Version | Supported |
| :--- | :--- |
| `0.0.x` | Yes |

## Reporting a vulnerability

If you discover a security vulnerability, privilege escalation, local socket permission bypass, or sensitive environment leakage in ProcKeep, do not open a public issue with exploit details.

Report vulnerabilities privately through GitHub Security Advisories at <https://github.com/iuhgnauh/prockeep/security/advisories/new>.

## Response and disclosure

Maintainers aim to acknowledge vulnerability reports within 72 hours, assess impact, prepare a fix, and coordinate disclosure once a patched release is available.

## Scope and privilege boundaries

In-scope components:

- `ProcKeepCore` UNIX domain socket permissions (`0600`) and RPC input validation.
- `ClamshellManager` least-privilege user-scoped `sudoers.d` rule (`/private/etc/sudoers.d/prockeep-clamshell-<username>`, `0440` `root:wheel`, validated via `/usr/sbin/visudo -cf`, strictly limited to `/usr/bin/pmset -a disablesleep 0` and `/usr/bin/pmset -a disablesleep 1`), native macOS SecurityAgent elevation (`osascript` `with administrator privileges`), `<= 20%` low-battery sleep restore guard, optional auto-off timer, pipe-EOF crash watchdog, and one-click revocation (`prockeep clamshell remove-helper` or **Sleep Control > Remove Auth**).
- `ProcessSupervisor`, `LaunchAgentImporter`, `LaunchAgentGuard`, and `EnvPlanner` environment expansion and subprocess isolation.
- `ProcKeepCLI` (`prockeep`) bundle discovery and binary copying without symbolic links.

Clamshell Awake safely restores `SleepDisabled = 0` on clean app exit, `SIGKILL`/crash (via anonymous pipe EOF watchdog), reboot, or `prockeep reset`. Permanent Clamshell Awake intent (`autoOffMinutes == 0`) is persisted in the state ledger so relaunching ProcKeep automatically re-applies the active policy on AC power (or battery if allowed above 20%), while still respecting every safety boundary.
