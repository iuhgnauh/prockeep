import Foundation
import Testing
@testable import ProcKeepCore

@Suite("ConfigAndPathsTests")
struct ConfigAndPathsTests {
    @Test func xdgPathsRespectEnvironmentVariables() {
        let env = [
            "XDG_CONFIG_HOME": "/tmp/prockeep-cfg",
            "XDG_DATA_HOME": "/tmp/prockeep-data",
            "XDG_STATE_HOME": "/tmp/prockeep-state",
            "XDG_CACHE_HOME": "/tmp/prockeep-cache",
            "XDG_RUNTIME_DIR": "/tmp/prockeep-run"
        ]
        let paths = XDGPaths(environment: env)
        #expect(paths.configFile.path == "/tmp/prockeep-cfg/prockeep/config.json")
        #expect(paths.envFile.path == "/tmp/prockeep-cfg/prockeep/env.json")
        #expect(paths.stateFile.path == "/tmp/prockeep-state/prockeep/state.json")
        #expect(paths.rpcSocketURL.path == "/tmp/prockeep-run/prockeep/prockeep.sock")
    }

    @Test func corruptConfigPreservesBackupAndMutatePreservesOtherFields() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let cfgURL = base.appendingPathComponent("config.json")
        let brokenJSON = "{ \"schemaVersion\": 1, broken json"
        try Data(brokenJSON.utf8).write(to: cfgURL)

        let loaded = AppConfig.load(from: cfgURL)
        #expect(loaded.daemons.isEmpty)
        let backupURL = PersistenceStore.corruptBackupURL(for: cfgURL)
        #expect(FileManager.default.fileExists(atPath: backupURL.path))
        #expect((try? String(contentsOf: backupURL, encoding: .utf8)) == brokenJSON)

        let ledgerURL = base.appendingPathComponent("state.json")
        try StateLedger.mutate(at: ledgerURL) { ledger in
            ledger.systemMutations.clamshellDisabledByTool = true
        }
        let merged = try StateLedger.mutate(at: ledgerURL) { ledger in
            ledger.ui.selectedSidebar = "settings"
        }
        #expect(merged.systemMutations.clamshellDisabledByTool == true)
        #expect(merged.ui.selectedSidebar == "settings")
    }

    @Test func ensureDirectoriesCreatesXDGSubdirectories() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-dirs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let paths = XDGPaths(environment: [
            "XDG_CONFIG_HOME": base.appendingPathComponent("cfg").path,
            "XDG_DATA_HOME": base.appendingPathComponent("data").path,
            "XDG_STATE_HOME": base.appendingPathComponent("state").path,
            "XDG_CACHE_HOME": base.appendingPathComponent("cache").path,
            "XDG_RUNTIME_DIR": base.appendingPathComponent("run").path
        ])
        try paths.ensureDirectoriesExist()

        for dir in [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir, paths.logsDir] {
            #expect(FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func appConfigDefaultsAndRoundtrip() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("prockeep-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var cfg = AppConfig()
        #expect(cfg.schemaVersion == 1)
        #expect(cfg.general.hideDockIconWhenClosed == true)
        #expect(cfg.general.showMenuBarIcon == false)
        #expect(cfg.general.appearance == "system")
        #expect(cfg.clamshell.pauseOnBattery == true)
        #expect(cfg.clamshell.autoOffMinutes == 0)
        #expect(cfg.daemons.isEmpty)

        cfg.general.appearance = "dark"
        cfg.general.showMenuBarIcon = true
        cfg.clamshell.pauseOnBattery = false
        cfg.clamshell.autoOffMinutes = 60
        cfg.daemons.append(
            DaemonSpec(
                id: "demo",
                name: "Demo",
                executable: "/bin/sleep",
                arguments: ["10"],
                workingDirectory: "/tmp",
                configPath: "/tmp/demo.yaml",
                startupPolicy: .restore,
                preventSleep: true
            )
        )
        try cfg.save(to: tmp)

        let loaded = AppConfig.load(from: tmp)
        #expect(loaded == cfg)
        #expect(loaded.general.showMenuBarIcon == true)
        #expect(loaded.daemons.first?.startupPolicy == .restore)
        #expect(loaded.daemons.first?.preventSleep == true)
        #expect(loaded.clamshell.pauseOnBattery == false)
        #expect(loaded.clamshell.autoOffMinutes == 60)

        let withUpdate = DaemonSpec(
            id: "updater",
            name: "Updater",
            executable: "/bin/sleep",
            arguments: ["1"],
            updateCommand: "brew upgrade caddy"
        )
        let encodedUpdate = try JSONEncoder().encode(withUpdate)
        let decodedUpdate = try JSONDecoder().decode(DaemonSpec.self, from: encodedUpdate)
        #expect(decodedUpdate.updateCommand == "brew upgrade caddy")
        let legacyDaemon = try JSONDecoder().decode(DaemonSpec.self, from: Data(#"{"id":"legacy","name":"Legacy","executable":"/bin/sleep"}"#.utf8))
        #expect(legacyDaemon.updateCommand == nil)

        let legacyCfgJSON = """
        {
          "schemaVersion": 1,
          "general": { "appearance": "light" }
        }
        """
        let legacyDecoded = try JSONDecoder().decode(AppConfig.self, from: Data(legacyCfgJSON.utf8))
        #expect(legacyDecoded.general.appearance == "light")
        #expect(legacyDecoded.clamshell.pauseOnBattery == true)
    }

    @Test func stateLedgerPersistsKeepAwakeAndCliPath() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("prockeep-ledger-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var ledger = StateLedger()
        ledger.ui.lastLoginSessionID = "session-uuid-123"
        ledger.keepAwake = KeepAwakeState(enabled: true, pid: 12345, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        ledger.setServiceDesiredRunning("redis", running: true)
        ledger.setServiceDesiredRunning("caddy", running: true)
        ledger.setServiceDesiredRunning("caddy", running: true)
        ledger.systemMutations.installedCliPath = "/Users/example/.local/bin/prockeep"

        try ledger.save(to: tmp)
        let decoded = StateLedger.load(from: tmp)
        #expect(decoded.ui.lastLoginSessionID == "session-uuid-123")
        #expect(decoded.keepAwake.enabled == true)
        #expect(decoded.keepAwake.pid == 12345)
        #expect(decoded.desiredRunningServices == ["caddy", "redis"])
        #expect(decoded.isServiceDesiredRunning("redis") == true)
        #expect(decoded.isServiceDesiredRunning("ollama") == false)
        #expect(decoded.systemMutations.installedCliPath == "/Users/example/.local/bin/prockeep")

        let legacyUIJSON = """
        {
          "schemaVersion": 1,
          "ui": { "selectedSidebar": "services" },
          "systemMutations": {
            "loginItemInstalled": false
          }
        }
        """
        let legacyDecoded = try JSONDecoder().decode(StateLedger.self, from: Data(legacyUIJSON.utf8))
        #expect(legacyDecoded.ui.selectedSidebar == "services")
        #expect(legacyDecoded.ui.lastLoginSessionID == nil)
        #expect(legacyDecoded.systemMutations.clamshellDisabledByTool == false)
    }

    @Test func serviceRecipesProduceCleanSpecs() {
        #expect(!ServiceRecipes.all.isEmpty)
        let ollama = ServiceRecipes.recipe(id: "ollama")
        #expect(ollama != nil)
        let spec = ollama?.makeDaemonSpec(resolvedExecutable: "/opt/homebrew/bin/ollama")
        #expect(spec?.id == "ollama")
        #expect(spec?.arguments == ["serve"])
        #expect(spec?.healthCheckPort == 11434)
    }

    @Test func shortcutsDefaultToUnconfigured() throws {
        let defaults = ShortcutsConfig()
        #expect(!defaults.keepAwakeToggle.isConfigured)
        #expect(!defaults.clamshellToggle.isConfigured)
        #expect(!defaults.hasAnyConfigured)

        let json = """
        {
          "keepAwakeToggle": { "keyCode": 40, "modifiers": 1179648 },
          "clamshellToggle": { "modifiers": 0 }
        }
        """
        let decoded = try JSONDecoder().decode(ShortcutsConfig.self, from: Data(json.utf8))
        #expect(decoded.keepAwakeToggle.keyCode == 40)
        #expect(decoded.keepAwakeToggle.isConfigured)
        #expect(!decoded.clamshellToggle.isConfigured)
        #expect(decoded.hasAnyConfigured)
    }
}
