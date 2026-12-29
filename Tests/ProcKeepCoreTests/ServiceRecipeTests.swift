import Foundation
import Testing
@testable import ProcKeepCore

@Suite("ServiceRecipeTests")
struct ServiceRecipeTests {
    @Test func makeDaemonSpecExpandsRecipePathsAndPreservesEmptyArguments() {
        let recipe = ServiceRecipe(
            id: "recipe",
            displayName: "Recipe",
            category: "Test",
            binaryNames: ["recipe"],
            defaultArguments: ["", "serve", "--config", "~/recipe/config.yaml", "literal~value"],
            defaultConfigPath: "~/recipe/config.yaml",
            defaultWorkingDirectory: "~/recipe"
        )

        let spec = recipe.makeDaemonSpec(resolvedExecutable: "/bin/echo")
        let home = NSHomeDirectory()

        #expect(spec.arguments == [
            "",
            "serve",
            "--config",
            "\(home)/recipe/config.yaml",
            "literal~value"
        ])
        #expect(spec.configPath == "\(home)/recipe/config.yaml")
        #expect(spec.workingDirectory == "\(home)/recipe")
    }

    @Test func builtInRecipeArgumentsMatchExpandedDefaultsWithoutDroppingValues() {
        for recipe in ServiceRecipes.all {
            let spec = recipe.makeDaemonSpec(resolvedExecutable: "/bin/echo")
            #expect(spec.arguments == recipe.defaultArguments.map(XDGPaths.expandTilde))
            #expect(spec.arguments.count == recipe.defaultArguments.count)
        }
    }

    @Test func createDaemonAppendsOnlyWhenIDIsNew() throws {
        let first = DaemonSpec(id: "first", name: "First", executable: "/bin/true")
        let second = DaemonSpec(id: "second", name: "Second", executable: "/bin/echo")
        var config = AppConfig(daemons: [first])

        try config.createDaemon(second)

        #expect(config.daemons == [first, second])
    }

    @Test func duplicateCreateLeavesEntireOriginalSpecAndConfigurationUnchanged() throws {
        let original = DaemonSpec(
            id: "duplicate",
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
        let replacement = DaemonSpec(
            id: original.id,
            name: "Replacement",
            description: "Replacement description",
            executable: "/bin/true",
            arguments: ["--replacement"],
            workingDirectory: "/tmp/replacement",
            configPath: "/tmp/replacement.yaml",
            environment: ["REPLACEMENT": "yes"],
            restartPolicy: .onFailure,
            startupPolicy: .manual,
            healthCheckPort: 54321,
            updateCommand: "/bin/true replacement"
        )
        let originalConfig = AppConfig(daemons: [original])
        var config = originalConfig

        #expect(throws: AppConfigError.duplicateDaemonID(original.id)) {
            try config.createDaemon(replacement)
        }
        #expect(config == originalConfig)
        #expect(config.daemons == [original])
    }
}
