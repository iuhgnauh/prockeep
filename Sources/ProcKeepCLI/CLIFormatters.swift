import Foundation
import ProcKeepCore

enum CLIFormatters {
    static func printJSON(_ value: AnyCodable) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    static func printHuman(method: String, result: AnyCodable) {
        if let dict = result.dictionaryValue {
            switch method {
            case "status":
                printStatus(dict)
                return
            case "svc.logs":
                if let logs = dict["logs"]?.stringValue {
                    print(logs.isEmpty ? "(no logs)" : logs)
                    return
                }
            case "svc.update":
                if let output = dict["output"]?.stringValue, !output.isEmpty {
                    print(output, terminator: output.hasSuffix("\n") ? "" : "\n")
                }
                let state = dict["state"]?.stringValue ?? "unknown"
                if dict["restarted"]?.boolValue == true {
                    print("Service restarted (\(state))")
                } else {
                    print("Service state: \(state)")
                }
                return
            case "env.export":
                if let script = dict["script"]?.stringValue {
                    if !script.isEmpty { print(script) }
                    return
                }
            case "svc.importAgents":
                if let agents = dict["agents"]?.arrayValue {
                    if agents.isEmpty {
                        print("No third-party LaunchAgents found in ~/Library/LaunchAgents.")
                        return
                    }
                    for item in agents.compactMap(\.dictionaryValue) {
                        let label = item["label"]?.stringValue ?? "?"
                        let exe = item["executable"]?.stringValue ?? "?"
                        let managed = (item["alreadyManaged"]?.boolValue == true) ? " [managed]" : ""
                        print("- \(label)\(managed) -> \(exe)")
                    }
                    return
                }
            case "reset":
                printReset(dict)
                return
            case "agents.list":
                printAgentsList(dict)
                return
            case "agents.blocked":
                let blocked = dict["blockedLabels"]?.arrayValue?.compactMap(\.stringValue) ?? []
                if blocked.isEmpty {
                    print("No blocked LaunchAgent labels.")
                } else {
                    for label in blocked { print("- \(label)") }
                }
                return
            case "doctor":
                let healthy = dict["healthy"]?.boolValue == true
                print(healthy ? "Doctor: OK" : "Doctor: Issues detected")
                if let checks = dict["checks"]?.arrayValue {
                    for check in checks.compactMap(\.dictionaryValue) {
                        let name = check["name"]?.stringValue ?? "?"
                        let ok = check["ok"]?.boolValue == true
                        let detail = check["detail"]?.stringValue ?? ""
                        print("  [\(ok ? "PASS" : "FAIL")] \(name): \(detail)")
                    }
                }
                return
            default:
                break
            }

            for key in dict.keys.sorted() {
                if let val = dict[key] {
                    print("\(key): \(inlineString(val))")
                }
            }
            return
        }

        if let array = result.arrayValue {
            if array.isEmpty {
                print("(empty)")
                return
            }
            for item in array {
                if let d = item.dictionaryValue {
                    printRow(method: method, row: d)
                } else {
                    print(inlineString(item))
                }
            }
            return
        }

        print(inlineString(result))
    }

    private static func printAgentsList(_ d: [String: AnyCodable]) {
        let userAgents = d["userAgents"]?.arrayValue?.compactMap(\.dictionaryValue) ?? []
        let systemAgents = d["systemAgents"]?.arrayValue?.compactMap(\.dictionaryValue) ?? []
        let blocked = d["blockedLabels"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let pending = Set(d["pendingNewLabels"]?.arrayValue?.compactMap(\.stringValue) ?? [])

        print("User LaunchAgents (\(userAgents.count)):")
        if userAgents.isEmpty {
            print("  (none)")
        } else {
            for item in userAgents {
                let label = item["label"]?.stringValue ?? "?"
                let disabled = item["disabled"]?.boolValue == true ? "disabled" : "enabled"
                let pid = item["pid"]?.intValue.map { " pid=\($0)" } ?? ""
                let tag = pending.contains(label) ? " [new]" : ""
                print("  - \(label) [\(disabled)\(pid)]\(tag)")
            }
        }
        if !systemAgents.isEmpty {
            print("System Launch Items (\(systemAgents.count), read-only):")
            for item in systemAgents {
                let label = item["label"]?.stringValue ?? "?"
                let scope = item["scope"]?.stringValue ?? "system"
                let pid = item["pid"]?.intValue.map { " pid=\($0)" } ?? ""
                let tag = pending.contains(label) ? " [new]" : ""
                print("  - \(label) [\(scope)\(pid)]\(tag)")
            }
        }
        if !blocked.isEmpty {
            print("Blocked Labels (\(blocked.count)): \(blocked.joined(separator: ", "))")
        }
    }

    private static func printStatus(_ d: [String: AnyCodable]) {
        let ver = d["version"]?.stringValue ?? AppIdentity.version
        let running = d["servicesRunning"]?.intValue ?? 0
        let total = d["servicesTotal"]?.intValue ?? 0
        let failed = d["servicesFailed"]?.intValue ?? 0
        let awakeActive = d["keepAwake"]?.boolValue == true
        let serviceHolders = d["keepAwakeServices"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let awake: String
        if awakeActive && !serviceHolders.isEmpty {
            awake = "ON (services: \(serviceHolders.joined(separator: ", ")))"
        } else {
            awake = awakeActive ? "ON" : "OFF"
        }
        let clamshell = d["clamshellState"]?.stringValue ?? "not_authorized"
        let pauseOnBatt = (d["clamshellPauseOnBattery"]?.boolValue ?? true) ? "pause-on-battery" : "allow-battery"
        let battSuffix = d["clamshellBatteryPercent"]?.intValue.map { ", \($0)%" } ?? ""
        let autoOffMinutes = d["clamshellAutoOffMinutes"]?.intValue ?? 0
        let autoOffSuffix = autoOffMinutes > 0 ? ", auto-off \(autoOffMinutes)m" : ""
        let envCount = d["envCount"]?.intValue ?? 0
        let appearance = d["appearance"]?.stringValue ?? "system"
        let hideDock = (d["hideDockIconWhenClosed"]?.boolValue == true) ? "ON" : "OFF"
        let menuBar = (d["showMenuBarIcon"]?.boolValue == true) ? "ON" : "OFF"

        print("ProcKeep v\(ver)")
        print("  Services:    \(running)/\(total) running" + (failed > 0 ? " (\(failed) failed)" : ""))
        print("  Keep Awake:  \(awake)")
        print("  Clamshell:   \(clamshell) (\(pauseOnBatt)\(battSuffix)\(autoOffSuffix))")
        print("  Environment: \(envCount) variables")
        print("  Interface:   Theme=\(appearance), HideDockOnClose=\(hideDock), MenuBar=\(menuBar)")
    }

    private static func printReset(_ d: [String: AnyCodable]) {
        let recovery = d["clamshellSleepRecovery"]?.dictionaryValue
        let recoveryStatus = recovery?["status"]?.stringValue ?? "not_needed"
        let recoveryReason = recovery?["failureReason"]?.stringValue
        let failures = d["failures"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let stateLedgerPersisted = d["stateLedgerPersisted"]?.boolValue ?? true
        let clamshellFailed = recoveryStatus == "failed"
        let failed = clamshellFailed || !failures.isEmpty || !stateLedgerPersisted

        print(failed ? "Reset finished with errors" : "Reset complete")
        let services = d["stoppedServices"]?.arrayValue?.compactMap(\.stringValue) ?? []
        print("  Services stopped: \(services.isEmpty ? "none" : services.joined(separator: ", "))")
        print("  Keep Awake stopped: \(yesNo(d["keepAwakeStopped"]))")
        switch recoveryStatus {
        case "restored":
            print("  Clamshell sleep: restored")
        case "failed":
            print("  Clamshell sleep: FAILED (\(recoveryReason ?? "reason unavailable"))")
        default:
            print("  Clamshell sleep: not needed")
        }
        let envKeys = d["unsetEnvKeys"]?.arrayValue?.compactMap(\.stringValue) ?? []
        print("  Environment variables unset: \(envKeys.isEmpty ? "none" : envKeys.joined(separator: ", "))")
        print("  Login item removed: \(yesNo(d["removedLoginItem"]))")
        print("  CLI binary removed: \(yesNo(d["removedCliBinary"]))")
        print("  XDG directories removed: \(yesNo(d["removedXDGDirs"]))")
        if !failures.isEmpty {
            print("  Failures:")
            for failure in failures {
                print("    - \(failure)")
            }
        }
        if clamshellFailed {
            if stateLedgerPersisted {
                print("The clamshell recovery record was kept; run reset again after the restore can be confirmed.")
            } else {
                print("WARNING: the clamshell recovery record could not be written to disk; the failed sleep restore may not be retried automatically.")
            }
        } else if !stateLedgerPersisted {
            print("WARNING: the recovery ledger could not be written to disk.")
        }
    }

    private static func yesNo(_ value: AnyCodable?) -> String {
        value?.boolValue == true ? "yes" : "no"
    }

    private static func printRow(method: String, row: [String: AnyCodable]) {
        switch method {
        case "svc.list":
            let id = row["id"]?.stringValue ?? "?"
            let state = row["state"]?.stringValue ?? "stopped"
            let pidStr = row["pid"]?.intValue.map { " (pid \($0))" } ?? ""
            let exe = row["executable"]?.stringValue ?? ""
            print("\(id.padding(toLength: 18, withPad: " ", startingAt: 0)) \(state)\(pidStr)  \(exe)")
        case "env.list":
            let key = row["key"]?.stringValue ?? "?"
            let state = row["syncState"]?.stringValue ?? "?"
            let val = row["value"]?.stringValue ?? ""
            print("\(key)=\(val)  [\(state)]")
        default:
            printJSON(AnyCodable(row))
        }
    }

    private static func inlineString(_ value: AnyCodable) -> String {
        if let s = value.stringValue { return s }
        if let b = value.boolValue { return b ? "true" : "false" }
        if let i = value.intValue { return String(i) }
        if let d = value.doubleValue { return String(d) }
        if let arr = value.arrayValue {
            return "[" + arr.map(inlineString).joined(separator: ", ") + "]"
        }
        if let dict = value.dictionaryValue {
            let pairs = dict.keys.sorted().compactMap { k in
                dict[k].map { "\(k)=\(inlineString($0))" }
            }
            return "{" + pairs.joined(separator: ", ") + "}"
        }
        return ""
    }
}
