import PiplyCore
import SwiftUI

struct InstanceEditorSheet: View {
    let plugins: [LoadedPlugin]
    let existing: InstanceDefinition?
    let onSave: (InstanceDefinition, Bool, @escaping @MainActor (Result<Void, PiplyError>) -> Void) -> Void
    let onCancel: () -> Void

    @State private var id: String
    @State private var name: String
    @State private var pluginId: String
    @State private var configMode: String
    @State private var externalPath: String
    @State private var variableValues: [String: String]
    @State private var editedVariableNames: Set<String> = []
    @State private var socksEndpoint: String
    @State private var metricsEndpoint: String
    @State private var controlEndpoint: String
    @State private var bindPolicy: BindPolicy
    @State private var autoStart: Bool
    @State private var executableOverride: String
    @State private var validationError: String?
    @State private var saving = false

    init(
        plugins: [LoadedPlugin],
        existing: InstanceDefinition?,
        onSave: @escaping (InstanceDefinition, Bool, @escaping @MainActor (Result<Void, PiplyError>) -> Void) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.plugins = plugins
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel

        let initialPluginId = existing?.pluginId ?? plugins.first?.manifest.id ?? ""
        let initialPlugin = plugins.first { $0.manifest.id == initialPluginId }
        let allowedModes = initialPlugin?.manifest.runtime.configModes ?? []
        let initialMode: String
        let initialPath: String
        var initialVars: [String: String] = [:]

        switch existing?.configSource {
        case let .some(.externalConfig(ext)):
            initialMode = "externalConfig"
            initialPath = ext.path
        case let .some(.template(tpl)):
            initialMode = "template"
            initialPath = ""
            initialVars = tpl.variables
        case let .some(.none(args)):
            initialMode = "none"
            initialPath = ""
            initialVars = args
        case nil:
            initialMode = allowedModes.first ?? "externalConfig"
            initialPath = ""
        }

        _id = State(initialValue: existing?.id ?? "")
        _name = State(initialValue: existing?.name ?? "")
        _pluginId = State(initialValue: initialPluginId)
        _configMode = State(initialValue: initialMode)
        _externalPath = State(initialValue: initialPath)
        _variableValues = State(initialValue: initialVars)
        _socksEndpoint = State(initialValue: existing?.socksEndpoint.displayString ?? "127.0.0.1:10801")
        _metricsEndpoint = State(initialValue: existing?.metricsEndpoint?.displayString ?? "")
        _controlEndpoint = State(initialValue: Self.controlString(existing?.controlEndpoint))
        _bindPolicy = State(initialValue: existing?.bindPolicy ?? .loopbackOnly)
        _autoStart = State(initialValue: existing?.autoStart ?? false)
        _executableOverride = State(initialValue: existing?.executableOverride ?? "")
    }

    private var selectedPlugin: LoadedPlugin? {
        plugins.first { $0.manifest.id == pluginId }
    }

    private var allowedConfigModes: [String] {
        selectedPlugin?.manifest.runtime.configModes ?? []
    }

    private var editableVariables: [TemplateVariable] {
        let vars = selectedPlugin?.manifest.runtime.templateVariables ?? []
        return vars.filter { !InstanceLaunchBuilder.reservedVariables.contains($0.name) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add SOCKS5 Instance" : "Edit \(existing?.id ?? "")")
                .font(PiplyTheme.title)

            if plugins.isEmpty {
                Text("No plugins were discovered. Check plugin resources before adding an instance.")
                    .font(PiplyTheme.caption)
                    .foregroundStyle(PiplyTheme.danger)
            } else {
                ScrollView {
                    formFields
                }
                .frame(maxHeight: 460)
            }
            if let validationError {
                Text(validationError).font(PiplyTheme.caption).foregroundStyle(PiplyTheme.danger)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(PiplyButtonStyle(role: .secondary))
                    .disabled(saving)
                Button(saving ? "Saving…" : "Save", action: submit)
                    .buttonStyle(PiplyButtonStyle(role: .primary))
                    .disabled(plugins.isEmpty || saving)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onChange(of: pluginId) { _, _ in
            if !allowedConfigModes.contains(configMode), let first = allowedConfigModes.first {
                configMode = first
            }
        }
    }

    private var formFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            labeledField("Instance ID") {
                TextField("e.g. node1", text: $id).piplyField().disabled(existing != nil)
            }
            labeledField("Display Name") {
                TextField("Node 1", text: $name).piplyField()
            }
            labeledField("Plugin") {
                PiplySelectMenu(
                    title: "Plugin",
                    options: plugins.map { ($0.manifest.id, $0.manifest.name) },
                    selection: $pluginId
                )
            }
            labeledField("Config Source") {
                PiplySelectMenu(
                    title: "Config Source",
                    options: allowedConfigModes.map { ($0, Self.modeLabel($0)) },
                    selection: $configMode
                )
            }
            configSourceInputs
            endpointInputs
            Toggle("Auto-start when Piply launches", isOn: $autoStart)
                .toggleStyle(PiplyToggleStyle(showsLabel: true))
            labeledField("Executable Override (Optional)") {
                TextField("/abs/path/to/binary", text: $executableOverride).piplyField()
            }
        }
    }

    @ViewBuilder
    private var configSourceInputs: some View {
        if configMode == "externalConfig" {
            labeledField("Config File Path") {
                TextField("/abs/path/to/config.toml", text: $externalPath).piplyField()
            }
        } else if !editableVariables.isEmpty {
            ForEach(editableVariables, id: \.name) { variable in
                let label = variable.required == true ? "\(variable.name) (Required)" : "\(variable.name) (Optional)"
                labeledField(label) {
                    TextField(
                        variable.defaultValue ?? variable.type.rawValue,
                        text: Binding(
                            get: { variableValues[variable.name] ?? "" },
                            set: {
                                variableValues[variable.name] = $0
                                editedVariableNames.insert(variable.name)
                            }
                        )
                    )
                    .piplyField()
                }
            }
        }
    }

    private var endpointInputs: some View {
        VStack(alignment: .leading, spacing: 10) {
            labeledField("SOCKS5 Endpoint") {
                TextField("127.0.0.1:10801", text: $socksEndpoint).piplyField()
            }
            labeledField("Metrics Endpoint (Optional)") {
                TextField("127.0.0.1:19301", text: $metricsEndpoint).piplyField()
            }
            labeledField("Control Endpoint (Optional)") {
                TextField("127.0.0.1:19401 or unix:/path", text: $controlEndpoint).piplyField()
            }
            labeledField("Bind Policy") {
                PiplySelectMenu(
                    title: "Bind Policy",
                    options: [
                        (BindPolicy.loopbackOnly, "Loopback Only (Strict)"),
                        (BindPolicy.reviewedCustom, "Reviewed Custom")
                    ],
                    selection: $bindPolicy
                )
            }
        }
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(PiplyTheme.micro).foregroundStyle(PiplyTheme.muted)
            content()
        }
    }

    private func submit() {
        validationError = nil
        do {
            let def = try buildValidatedDefinition()
            saving = true
            onSave(def, existing == nil) { result in
                saving = false
                if case let .failure(err) = result {
                    validationError = "[\(err.code.rawValue)] \(err.message)"
                }
            }
        } catch {
            validationError = "\(error)"
        }
    }

    private func buildValidatedDefinition() throws -> InstanceDefinition {
        guard let plugin = selectedPlugin else {
            throw PiplyError(code: .invalidArgs, message: "Select a valid plugin before saving.")
        }
        guard plugin.manifest.runtime.configModes.contains(configMode) else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Plugin '\(plugin.manifest.id)' does not support mode '\(configMode)'."
            )
        }
        let socks = try HostPort.parse(socksEndpoint)
        let metrics = metricsEndpoint.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : try HostPort.parse(metricsEndpoint)
        let ctrl = controlEndpoint.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : try LocalEndpoint.parse(controlEndpoint)
        let source = try buildValidatedConfigSource()
        let exe = executableOverride.trimmingCharacters(in: .whitespaces)
        let cleanId = id.trimmingCharacters(in: .whitespaces)
        let cleanName = name.trimmingCharacters(in: .whitespaces)
        let def = InstanceDefinition(
            id: cleanId,
            name: cleanName.isEmpty ? cleanId : cleanName,
            pluginId: plugin.manifest.id,
            configSource: source,
            socksEndpoint: socks,
            metricsEndpoint: metrics,
            controlEndpoint: ctrl,
            bindPolicy: bindPolicy,
            autoStart: autoStart,
            desiredState: existing?.desiredState ?? .stopped,
            executableOverride: exe.isEmpty ? nil : exe
        )
        try def.validate()
        return def
    }

    private func buildValidatedConfigSource() throws -> ConfigSource {
        switch configMode {
        case "externalConfig":
            let path = externalPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.hasPrefix("/") else {
                throw PiplyError(code: .invalidArgs, message: "External config file path must be absolute.")
            }
            return .externalConfig(ExternalConfigSource(path: path))
        case "none":
            let cleaned = try validatedUserVariables()
            return .none(arguments: cleaned)
        default:
            let cleaned = try validatedUserVariables()
            return .template(TemplateConfigSource(variables: cleaned))
        }
    }

    private func validatedUserVariables() throws -> [String: String] {
        var result = variableValues
        for variable in editableVariables {
            let raw = result[variable.name] ?? ""
            let effective: String
            if !editedVariableNames.contains(variable.name) {
                // Preserve exact unedited values verbatim without trimming (P1-09).
                effective = raw
            } else if variable.type == .string {
                effective = raw
            } else {
                effective = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if effective.isEmpty {
                if variable.required == true {
                    throw PiplyError(code: .invalidArgs, message: "Required parameter '\(variable.name)' is missing.")
                }
                result.removeValue(forKey: variable.name)
            } else {
                try TemplateRenderer.validateVariable(effective, definition: variable)
                result[variable.name] = effective
            }
        }
        return result
    }

    private static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "externalConfig": return "External Private File (0400/0600)"
        case "template": return "Rendered Plugin Template"
        case "none": return "CLI Arguments Only"
        default: return mode
        }
    }

    private static func controlString(_ endpoint: LocalEndpoint?) -> String {
        guard let endpoint else { return "" }
        switch endpoint {
        case let .loopbackTCP(hp): return hp.displayString
        case let .unixSocket(path): return "unix:\(path)"
        }
    }
}
