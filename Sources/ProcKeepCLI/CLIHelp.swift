import Foundation
import ProcKeepCore

enum CLIHelp {
    static func usage(for command: String? = nil) -> String {
        guard let command else { return rootUsage }
        switch command {
        case "status":
            return """
            Usage: prockeep status [--json] [--offline]
            Show a structured summary of managed services, Keep Awake, Clamshell Awake, environment variables, and UI settings.
            """
        case "svc":
            return """
            Usage: prockeep svc <subcommand> [options] [--json] [--offline]

            Subcommands:
              list | ls                    List configured background services and live runtime states
              recipes                      List built-in service recipes and local binary detection
              add ...                      Add a daemon (--recipe, --command "<cmd>", or <executable> [args])
                                           Run 'prockeep svc add --help' for all options
              start|stop|restart <id>      Control a managed service (requires live app)
              update <id>                  Run the service's configured update command (requires live app)
              remove | rm <id>             Remove a managed service configuration (requires live app)
              logs <id> [--lines N]        Print recent stdout/stderr logs for a managed service
              import-agents [--apply --label <L> ... [--bootout]]
                                           Scan or explicitly take over user LaunchAgents
            """
        case "agents":
            return """
            Usage: prockeep agents <subcommand> [options] [--json] [--offline]

            Subcommands:
              list | ls [--user-only]      List third-party user and system LaunchAgents/LaunchDaemons
              blocked                      List permanently blocked LaunchAgent labels
              block <label>                Permanently block a user LaunchAgent label and trash its plist if present
              unblock <label>              Remove a label from the permanent blocklist
              ack <label> | --all          Mark newly discovered LaunchAgent label(s) as acknowledged
            """
        case "env":
            return """
            Usage: prockeep env <subcommand> [options] [--json] [--offline]

            Subcommands:
              list | ls                    List configured environment variables and launchctl sync status
              set <KEY> <VALUE> [--note <text>] [--disabled]
                                           Create or update a session environment variable
              unset | rm <KEY>             Remove an environment variable and unset it in launchctl
              apply                        Sync all enabled variables to launchctl
              export [--shell zsh|bash|fish]
                                           Print shell export statements for enabled variables
            """
        case "awake":
            return """
            Usage: prockeep awake [status|on|off|toggle] [--json] [--offline]
            Inspect or toggle macOS Keep Awake (caffeinate). Mutating actions require the live ProcKeep app.
            """
        case "clamshell":
            return """
            Usage: prockeep clamshell <subcommand> [options] [--json] [--offline] [--non-interactive]

            Subcommands:
              status                       Show Clamshell Awake status, power source, and battery policy
              on | off | toggle            Enable, disable, or toggle Clamshell Awake (persisted across restarts when auto-off is 0)
              config [--pause-on-battery true|false] [--auto-off-minutes 0|N]
                                           Update Clamshell Awake safety policy
              setup                        Install sudoers rule via administrator prompt (blocked under --non-interactive)
              remove-helper                Remove sudoers rule via administrator prompt (blocked under --non-interactive)
            """
        case "settings":
            return """
            Usage: prockeep settings [flags] [--json] [--offline]

            Flags:
              --hide-dock <on|off>         Hide Dock icon when main window closes
              --menu-bar <on|off>          Show menu bar status item
              --appearance <system|light|dark>
              --language <system|en|zh-Hans>
              --watch-agents <on|off>      Monitor new LaunchAgents/LaunchDaemons and auto-intercept blocked items
              --launch-at-login <on|off>   Register or unregister Login Item (requires live app)
            """
        case "doctor":
            return """
            Usage: prockeep doctor [--json] [--offline]
            Run environment, XDG path, launchctl, and Clamshell recovery diagnostics.
            """
        case "reset":
            return """
            Usage: prockeep reset [--remove-xdg] [--remove-cli] [--keep-env] [--json] [--offline]
            Stop managed services, disable Keep Awake and Clamshell Awake, and revert system changes.
            """
        case "ui":
            return """
            Usage: prockeep ui [services|env|power|settings]
            Open the ProcKeep desktop window, optionally focusing a specific section.
            """
        case "quit":
            return """
            Usage: prockeep quit
            Gracefully quit the running ProcKeep application.
            """
        default:
            return rootUsage
        }
    }

    static let rootUsage = """
    \(AppIdentity.cliName) \(AppIdentity.version) - macOS Background Service & Runtime Manager

    USAGE:
      \(AppIdentity.cliName) <command> [subcommand] [options] [--json] [--offline] [--non-interactive]
      \(AppIdentity.cliName) help <command>

    COMMANDS:
      status                      Show overview of services, Keep Awake, Clamshell, and env
      ui [section]                Open ProcKeep window (services|env|power|settings)
      awake [status|on|off|toggle]
                                  Toggle macOS Keep Awake switch (caffeinate)
      clamshell [status|on|off|toggle|config|setup|remove-helper]
                                  Toggle Clamshell Awake (--pause-on-battery, --auto-off-minutes)
      svc [list|recipes|add|start|stop|restart|update|remove|logs|import-agents]
                                  Manage background daemons (run 'prockeep svc --help' for details)
      agents [list|blocked|block|unblock|ack]
                                  Inspect user/system LaunchAgents, acknowledge new items, and manage blocklist
      env [list|set|unset|apply|export]
                                  Manage and sync launchctl GUI environment variables
      settings [flags]            Update preferences (--hide-dock, --menu-bar, --appearance,
                                  --language, --watch-agents, --launch-at-login)
      doctor                      Run environment and health diagnostics
      reset [--remove-xdg] [--remove-cli] [--keep-env]
                                  Revert system changes
      quit                        Quit running ProcKeep app

    GLOBAL FLAGS:
      --json                      Emit structured JSON output (and JSON error objects on stderr)
      --offline                   Execute locally without contacting the running app
      --non-interactive           Fail immediately instead of prompting for interactive authorization
    """
}
