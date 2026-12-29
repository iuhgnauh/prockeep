import Foundation
import Testing
@testable import ProcKeepCore
@testable import ProcKeepUI

@MainActor
@Suite("ServiceEditorRegressionTests")
struct ServiceEditorRegressionTests {
    @Test func applyRecipePopulatesEditorFields() throws {
        let vm = ServiceEditorViewModel()
        let caddy = try #require(ServiceRecipes.recipe(id: "caddy"))
        vm.applyRecipe(caddy)

        #expect(vm.errorMessage == nil)
        #expect(vm.id == "caddy")
        #expect(vm.name == "Caddy")
        #expect(vm.executable.hasSuffix("/caddy"))
        #expect(vm.argumentsText.contains("run"))
        #expect(vm.configPath.hasSuffix("/.config/caddy/Caddyfile"))
        #expect(vm.workingDirectory.hasSuffix("/.config/caddy"))
        #expect(vm.showAdvanced == true)
    }

    @Test func successfulParseClearsOptionalValuesMissingFromFollowUpCommand() {
        let vm = ServiceEditorViewModel()
        vm.commandInput = "A=one /bin/echo --workdir /tmp/a --config /tmp/a.yaml --port 8080 first"
        vm.applyParsedCommand()

        #expect(vm.errorMessage == nil)
        #expect(vm.workingDirectory == "/tmp/a")
        #expect(vm.configPath == "/tmp/a.yaml")
        #expect(vm.portString == "8080")
        #expect(vm.environmentText == "A=one")

        vm.commandInput = "/bin/true second"
        vm.applyParsedCommand()

        #expect(vm.errorMessage == nil)
        #expect(vm.executable == "/bin/true")
        #expect(vm.argumentsText == "second")
        #expect(vm.workingDirectory.isEmpty)
        #expect(vm.configPath.isEmpty)
        #expect(vm.portString.isEmpty)
        #expect(vm.environmentText.isEmpty)
    }

    @Test func failedFollowUpParseRetainsAllPreviouslyParsedFields() {
        let vm = ServiceEditorViewModel()
        vm.commandInput = "A=one /bin/echo --workdir /tmp/a --config /tmp/a.yaml --port 8080 first"
        vm.applyParsedCommand()
        #expect(vm.errorMessage == nil)

        let id = vm.id
        let name = vm.name
        let executable = vm.executable
        let arguments = vm.argumentsText
        let workingDirectory = vm.workingDirectory
        let configPath = vm.configPath
        let port = vm.portString
        let environment = vm.environmentText

        vm.commandInput = "B=two /bin/true \"unterminated"
        vm.applyParsedCommand()

        #expect(vm.errorMessage != nil)
        #expect(vm.id == id)
        #expect(vm.name == name)
        #expect(vm.executable == executable)
        #expect(vm.argumentsText == arguments)
        #expect(vm.workingDirectory == workingDirectory)
        #expect(vm.configPath == configPath)
        #expect(vm.portString == port)
        #expect(vm.environmentText == environment)
    }

    @Test func duplicateNewServiceDoesNotReplaceAnyOriginalSpecFields() throws {
        let original = originalSpec()
        let (base, paths, state) = try makeState(original: original)
        defer { try? FileManager.default.removeItem(at: base) }
        let vm = ServiceEditorViewModel()
        vm.id = original.id
        vm.name = "Replacement"
        vm.executable = "/bin/true"
        vm.argumentsText = "--replacement"
        vm.workingDirectory = "/tmp/replacement"
        vm.configPath = "/tmp/replacement.yaml"
        vm.environmentText = "REPLACEMENT=yes"
        vm.portString = "54321"
        vm.startupPolicy = .manual
        vm.autoRestart = true
        vm.updateCommand = "/bin/true replacement"
        var saved = false

        vm.save(appState: state) { saved = true }

        #expect(!saved)
        #expect(vm.errorMessage != nil)
        #expect(state.config.daemons == [original])
        #expect(AppConfig.load(from: paths.configFile).daemons == [original])
    }

    @Test func editingExistingServicePersistsCompleteUpdatedSpec() throws {
        let original = originalSpec()
        let (base, paths, state) = try makeState(original: original)
        defer { try? FileManager.default.removeItem(at: base) }
        let vm = ServiceEditorViewModel(initialSpec: original)
        vm.id = "changed-id-must-not-apply"
        vm.name = "Edited"
        vm.executable = "/bin/true"
        vm.argumentsText = "serve\n--verbose"
        vm.workingDirectory = "/tmp/edited"
        vm.configPath = "/tmp/edited.yaml"
        vm.environmentText = "EDITED=yes"
        vm.portString = "8080"
        vm.startupPolicy = .manual
        vm.autoRestart = true
        vm.updateCommand = "/bin/true updated"
        var saved = false

        vm.save(appState: state) { saved = true }

        let expected = DaemonSpec(
            id: original.id,
            name: "Edited",
            description: original.description,
            executable: "/bin/true",
            arguments: ["serve", "--verbose"],
            workingDirectory: "/tmp/edited",
            configPath: "/tmp/edited.yaml",
            environment: ["EDITED": "yes"],
            restartPolicy: .onFailure,
            startupPolicy: .manual,
            healthCheckPort: 8080,
            updateCommand: "/bin/true updated"
        )
        #expect(saved)
        #expect(vm.errorMessage == nil)
        #expect(state.config.daemons == [expected])
        #expect(AppConfig.load(from: paths.configFile).daemons == [expected])
    }

    private func originalSpec() -> DaemonSpec {
        DaemonSpec(
            id: "original",
            name: "Original",
            description: "Original description",
            executable: "/bin/echo",
            arguments: ["", "--original"],
            workingDirectory: "/tmp/original",
            configPath: "/tmp/original.yaml",
            environment: ["ORIGINAL": "yes"],
            restartPolicy: .never,
            startupPolicy: .always,
            healthCheckPort: 12345,
            updateCommand: "/bin/true original"
        )
    }

    private func makeState(original: DaemonSpec) throws -> (base: URL, paths: XDGPaths, state: AppState) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-service-editor-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        try AppConfig(daemons: [original]).save(to: paths.configFile)
        let state = AppState(
            paths: paths,
            enableWatchers: false,
            clamshellManager: makeTestClamshellManager()
        )
        return (base, paths, state)
    }
}
