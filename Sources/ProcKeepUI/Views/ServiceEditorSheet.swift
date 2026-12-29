import AppKit
import ProcKeepCore
import SwiftUI

public enum ServiceEditorTab: String, Hashable, Sendable {
    case general
    case advanced
}

@MainActor
public final class ServiceEditorViewModel: ObservableObject {
    public let initialSpec: DaemonSpec?

    @Published public var selectedTab: ServiceEditorTab = .general
    @Published public var commandInput: String = ""
    @Published public var id: String = ""
    @Published public var name: String = ""
    @Published public var executable: String = ""
    @Published public var argumentsText: String = ""
    @Published public var workingDirectory: String = ""
    @Published public var configPath: String = ""
    @Published public var updateCommand: String = ""
    @Published public var environmentText: String = ""
    @Published public var portString: String = ""
    @Published public var startupPolicy: ServiceStartupPolicy = .restore
    @Published public var autoRestart: Bool = true
    @Published public var preventSleep: Bool = false
    @Published public var showAdvanced: Bool = false
    @Published public var errorMessage: String?

    private var lastAutoID: String = ""
    private var lastAutoName: String = ""

    public init(initialSpec: DaemonSpec? = nil) {
        self.initialSpec = initialSpec
        if let spec = initialSpec {
            load(from: spec)
        }
    }

    public func load(from spec: DaemonSpec) {
        id = spec.id
        name = spec.name
        executable = spec.executable
        argumentsText = spec.arguments.joined(separator: "\n")
        workingDirectory = spec.workingDirectory ?? ""
        configPath = spec.configPath ?? ""
        updateCommand = spec.updateCommand ?? ""
        environmentText = spec.environment.keys.sorted()
            .map { "\($0)=\(spec.environment[$0] ?? "")" }
            .joined(separator: "\n")
        portString = spec.healthCheckPort.map(String.init) ?? ""
        startupPolicy = spec.startupPolicy
        autoRestart = spec.restartPolicy == .onFailure
        preventSleep = spec.preventSleep
        showAdvanced = !spec.environment.isEmpty || !updateCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func applyRecipe(_ recipe: ServiceRecipe, extraSearchPaths: [String] = []) {
        errorMessage = nil
        let resolvedExec = ServiceRecipes.resolveExecutable(
            namedAnyOf: recipe.binaryNames,
            extraPaths: extraSearchPaths
        )
        let spec = recipe.makeDaemonSpec(resolvedExecutable: resolvedExec)
        if initialSpec == nil {
            id = spec.id
            lastAutoID = spec.id
        }
        name = spec.name
        lastAutoName = spec.name
        executable = spec.executable
        argumentsText = spec.arguments.joined(separator: "\n")
        workingDirectory = spec.workingDirectory ?? ""
        configPath = spec.configPath ?? ""
        portString = spec.healthCheckPort.map(String.init) ?? ""
        environmentText = spec.environment.keys.sorted()
            .map { "\($0)=\(spec.environment[$0] ?? "")" }
            .joined(separator: "\n")
        autoRestart = spec.restartPolicy == .onFailure
        preventSleep = spec.preventSleep
        if !spec.environment.isEmpty || !workingDirectory.isEmpty || !configPath.isEmpty {
            showAdvanced = true
        }
    }

    public func applyParsedCommand(extraSearchPaths: [String] = []) {
        errorMessage = nil
        do {
            let parsed = try CommandLineParser.parse(commandInput, extraSearchPaths: extraSearchPaths)
            if initialSpec == nil {
                if id.isEmpty || id == lastAutoID {
                    id = parsed.id
                }
                lastAutoID = parsed.id
            }
            if name.isEmpty || name == lastAutoName {
                name = parsed.name
            }
            lastAutoName = parsed.name
            executable = parsed.executable
            argumentsText = parsed.arguments.joined(separator: "\n")
            workingDirectory = parsed.workingDirectory ?? ""
            configPath = parsed.configPath ?? ""
            portString = parsed.healthCheckPort.map(String.init) ?? ""
            environmentText = parsed.environment.keys.sorted()
                .map { "\($0)=\(parsed.environment[$0] ?? "")" }
                .joined(separator: "\n")
            if !parsed.environment.isEmpty {
                showAdvanced = true
            }
        } catch AppConfigError.duplicateDaemonID(let duplicateID) {
            errorMessage = String(format: L("editor.error.duplicateID"), duplicateID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func chooseFile(
        assign: @escaping (String) -> Void,
        directories: Bool = false,
        resolveAliases: Bool = true
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = resolveAliases
        if panel.runModal() == .OK, let url = panel.url {
            assign(url.path)
        }
    }

    public func save(appState: AppState, onSuccess: () -> Void) {
        let trimmedExec = executable.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedExec = XDGPaths.expandTilde(trimmedExec)
        let resolvedExec = ServiceRecipes.resolveExecutable(
            named: expandedExec,
            extraPaths: appState.envConfig.searchPaths()
        ) ?? expandedExec
        guard resolvedExec.hasPrefix("/") else {
            errorMessage = L("editor.error.execNotAbsolute")
            return
        }

        let execBase = URL(fileURLWithPath: resolvedExec).lastPathComponent
        var trimmedID = CommandLineParser.sanitizeID(id.trimmingCharacters(in: .whitespacesAndNewlines))
        if initialSpec == nil && id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !execBase.isEmpty {
            trimmedID = CommandLineParser.sanitizeID(execBase)
            id = trimmedID
        }
        var trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if initialSpec == nil && trimmedName.isEmpty && !execBase.isEmpty {
            trimmedName = execBase.prefix(1).uppercased() + execBase.dropFirst()
            name = trimmedName
        }

        guard !trimmedID.isEmpty else {
            showAdvanced = true
            errorMessage = L("editor.error.idEmpty")
            return
        }
        guard !trimmedName.isEmpty else {
            errorMessage = L("editor.error.nameEmpty")
            return
        }

        let parsedEnv: [String: String]
        do {
            parsedEnv = try parseEnvironmentText(environmentText)
        } catch {
            showAdvanced = true
            errorMessage = error.localizedDescription
            return
        }

        let args = argumentsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let wd = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let cfg = configPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUpdate = updateCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUpdate.isEmpty {
            do {
                _ = try CommandLineParser.parse(trimmedUpdate, extraSearchPaths: appState.envConfig.searchPaths())
            } catch {
                showAdvanced = true
                errorMessage = String(format: L("editor.error.invalidUpdateCommand"), error.localizedDescription)
                return
            }
        }
        let trimmedPort = portString.trimmingCharacters(in: .whitespacesAndNewlines)
        var port: Int?
        if !trimmedPort.isEmpty {
            guard let parsedPort = Int(trimmedPort), (1...65535).contains(parsedPort) else {
                errorMessage = "Health port must be between 1 and 65535."
                return
            }
            port = parsedPort
        }

        let spec = DaemonSpec(
            id: initialSpec?.id ?? trimmedID,
            name: trimmedName,
            description: initialSpec?.description ?? "",
            executable: resolvedExec,
            arguments: args,
            workingDirectory: wd.isEmpty ? nil : wd,
            configPath: cfg.isEmpty ? nil : cfg,
            environment: parsedEnv,
            restartPolicy: autoRestart ? .onFailure : .never,
            startupPolicy: startupPolicy,
            healthCheckPort: port,
            updateCommand: trimmedUpdate.isEmpty ? nil : trimmedUpdate,
            preventSleep: preventSleep
        )

        do {
            if initialSpec == nil {
                try appState.createDaemon(spec)
            } else {
                try appState.updateDaemon(spec)
            }
            onSuccess()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func parseEnvironmentText(_ raw: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let eq = trimmed.firstIndex(of: "="), eq != trimmed.startIndex else {
                throw NSError(
                    domain: "ProcKeepUI",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: L("editor.error.invalidEnvLine")]
                )
            }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            guard EnvItem.isValidKey(key) else {
                throw NSError(
                    domain: "ProcKeepUI",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: L("editor.error.invalidEnvLine")]
                )
            }
            result[key] = String(trimmed[trimmed.index(after: eq)...])
        }
        return result
    }
}

public struct ServiceEditorSheet: View {
    let onClose: () -> Void
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm: ServiceEditorViewModel

    public init(initialSpec: DaemonSpec? = nil, onClose: @escaping () -> Void) {
        _vm = StateObject(wrappedValue: ServiceEditorViewModel(initialSpec: initialSpec))
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            editorHeader

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if vm.selectedTab == .general {
                        generalTabContent
                    } else {
                        advancedTabContent
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 18)
            }

            if let err = vm.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                    Text(err)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(SurgeTheme.red)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(SurgeTheme.red.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .padding(.horizontal, 22)
                .padding(.bottom, 10)
            }

            Rectangle()
                .fill(SurgeTheme.hairline)
                .frame(height: 1)

            HStack(spacing: 8) {
                Spacer()
                SurgeButton(L("common.cancel")) { onClose() }
                    .keyboardShortcut(.cancelAction)
                SurgeButton(L("common.save"), tint: SurgeTheme.green) {
                    let prevShowAdvanced = vm.showAdvanced
                    vm.showAdvanced = false
                    vm.save(appState: appState, onSuccess: onClose)
                    if vm.errorMessage != nil && vm.showAdvanced {
                        withAnimation(.easeOut(duration: 0.14)) {
                            vm.selectedTab = .advanced
                        }
                    } else if vm.errorMessage == nil {
                        vm.showAdvanced = prevShowAdvanced
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
        .background(SurgeTheme.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var editorHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(vm.initialSpec == nil ? L("editor.title.add") : L("editor.title.edit"))
                .font(.system(size: 19, weight: .bold))
                .lineLimit(1)

            Spacer(minLength: 8)

            SurgeSegmentedPill(
                options: [
                    SurgeSegmentedOption(value: ServiceEditorTab.general, title: L("editor.tab.general")),
                    SurgeSegmentedOption(value: ServiceEditorTab.advanced, title: L("editor.tab.advanced"))
                ],
                selection: $vm.selectedTab
            )
        }
        .padding(.horizontal, 22)
        .padding(.top, 36)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var generalTabContent: some View {
        if vm.initialSpec == nil {
            SurgeCard(spacing: 10, padding: 14) {
                SurgeCardHeader(L("editor.pasteCommand")) {
                    SurgeMenuButton(
                        L("editor.templates"),
                        systemImage: "square.grid.2x2",
                        entries: recipeMenuEntries()
                    )
                }

                HStack(spacing: 8) {
                    SurgeTextField(
                        L("editor.pastePlaceholder"),
                        text: $vm.commandInput,
                        monospaced: true,
                        onSubmit: {
                            vm.applyParsedCommand(extraSearchPaths: appState.envConfig.searchPaths())
                        }
                    )
                    SurgeButton(
                        L("editor.parseCommand"),
                        disabled: vm.commandInput.trimmingCharacters(in: .whitespaces).isEmpty
                    ) {
                        vm.applyParsedCommand(extraSearchPaths: appState.envConfig.searchPaths())
                    }
                }
            }
        }

        SurgeCard(spacing: 10, padding: 14) {
            SurgeCardHeader(L("editor.section.exec"))

            HStack(alignment: .top, spacing: 12) {
                EditorFieldBlock(L("editor.field.name")) {
                    SurgeTextField(L("editor.field.name.placeholder"), text: $vm.name)
                }

                EditorFieldBlock(L("editor.field.portShort")) {
                    SurgeTextField(
                        L("editor.field.port.placeholder"),
                        text: $vm.portString,
                        monospacedDigit: true
                    )
                }
                .frame(width: 124)
            }

            SurgeDivider()

            PathFieldRow(
                label: L("editor.field.executable"),
                placeholder: L("editor.field.executable.placeholder"),
                text: $vm.executable,
                onBrowse: {
                    vm.chooseFile(assign: { vm.executable = $0 }, resolveAliases: false)
                }
            )

            SurgeDivider()

            EditorFieldBlock(L("editor.field.arguments")) {
                SurgeCodeEditor(text: $vm.argumentsText, height: 74)
            }
        }

        SurgeCard(spacing: 4, padding: 14) {
            SurgeCardHeader(L("editor.section.behavior"))
                .padding(.bottom, 4)

            SurgeRow(horizontalPadding: 4, verticalPadding: 6) {
                HStack(spacing: 12) {
                    Text(L("editor.startupPolicy"))
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    SurgeSegmentedPill(
                        options: [
                            SurgeSegmentedOption(value: ServiceStartupPolicy.manual, title: L("startupPolicy.manual")),
                            SurgeSegmentedOption(value: ServiceStartupPolicy.restore, title: L("startupPolicy.restore")),
                            SurgeSegmentedOption(value: ServiceStartupPolicy.always, title: L("startupPolicy.always"))
                        ],
                        selection: $vm.startupPolicy
                    )
                }
            }
            SurgeDivider()

            SurgeRow(horizontalPadding: 4, verticalPadding: 6) {
                SurgeToggleRow(L("editor.autoRestart"), isOn: $vm.autoRestart)
            }
            SurgeDivider()

            SurgeRow(horizontalPadding: 4, verticalPadding: 6) {
                SurgeToggleRow(L("editor.preventSleep"), isOn: $vm.preventSleep)
            }
        }
    }

    @ViewBuilder
    private var advancedTabContent: some View {
        SurgeCard(spacing: 10, padding: 14) {
            SurgeCardHeader(L("editor.section.paths"))

            EditorFieldBlock(L("editor.field.id")) {
                SurgeTextField(
                    L("editor.field.id.placeholder"),
                    text: $vm.id,
                    monospaced: true,
                    disabled: vm.initialSpec != nil
                )
            }

            SurgeDivider()

            PathFieldRow(
                label: L("editor.field.workdir"),
                placeholder: L("editor.field.workdir.placeholder"),
                text: $vm.workingDirectory,
                onBrowse: {
                    vm.chooseFile(assign: { vm.workingDirectory = $0 }, directories: true)
                }
            )

            SurgeDivider()

            PathFieldRow(
                label: L("editor.field.configPath"),
                placeholder: L("editor.field.configPath.placeholder"),
                text: $vm.configPath,
                onBrowse: {
                    vm.chooseFile { vm.configPath = $0 }
                }
            )

            SurgeDivider()

            EditorFieldBlock(L("editor.field.updateCommand")) {
                SurgeTextField(
                    L("editor.field.updateCommand.placeholder"),
                    text: $vm.updateCommand,
                    monospaced: true
                )
                Text(L("editor.field.updateCommand.hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }

        SurgeCard(spacing: 10, padding: 14) {
            SurgeCardHeader(L("editor.section.env"))

            EditorFieldBlock(L("editor.field.environment")) {
                SurgeCodeEditor(text: $vm.environmentText, height: 82)
            }
        }
    }

    private func recipeMenuEntries() -> [PKMenuEntry] {
        let extraPaths = appState.envConfig.searchPaths()
        return ServiceRecipes.all.map { recipe in
            let installed = ServiceRecipes.resolveExecutable(
                namedAnyOf: recipe.binaryNames,
                extraPaths: extraPaths
            ) != nil
            let title = installed
                ? "\(recipe.displayName) · \(recipe.category) (\(L("editor.templates.installed")))"
                : "\(recipe.displayName) · \(recipe.category)"
            return PKMenuEntry(
                title: title,
                systemImage: installed ? "checkmark.circle" : nil
            ) {
                vm.applyRecipe(recipe, extraSearchPaths: extraPaths)
            }
        }
    }
}

private struct EditorFieldBlock<Content: View>: View {
    let label: String
    private let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PathFieldRow: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    let onBrowse: () -> Void

    var body: some View {
        EditorFieldBlock(label) {
            HStack(spacing: 8) {
                SurgeTextField(placeholder, text: $text, monospaced: true)
                SurgeButton(L("common.browse"), action: onBrowse)
            }
        }
    }
}
