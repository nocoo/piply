import AppKit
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
    @State private var healthEnabled: Bool
    @State private var healthTarget: String
    @State private var healthHttpPath: String
    @State private var healthIntervalSec: String
    @State private var healthTimeoutMs: String
    @State private var healthFailureThreshold: String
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
        let hc = existing?.healthCheck
        _healthEnabled = State(initialValue: hc?.enabled ?? false)
        _healthTarget = State(initialValue: hc?.target.displayString ?? "")
        _healthHttpPath = State(initialValue: hc?.httpPath ?? "")
        _healthIntervalSec = State(initialValue: "\(hc?.intervalSec ?? 60)")
        _healthTimeoutMs = State(initialValue: "\(hc?.timeoutMs ?? 5000)")
        _healthFailureThreshold = State(initialValue: "\(hc?.failureThreshold ?? 3)")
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
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(existing == nil ? "Add SOCKS5 Instance" : "Edit \(existing?.id ?? "")")
                        .font(.system(size: 20, weight: .bold))
                    Text("Configure plugin runtime, external file, and local loopback endpoints.")
                        .font(PiplyTheme.caption)
                        .foregroundStyle(PiplyTheme.detail)
                }
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 14)

            Divider().opacity(0.45)

            if plugins.isEmpty {
                PiplyEmptyState(
                    symbol: "puzzlepiece.extension",
                    title: "No Plugins Discovered",
                    description: "Verify bundled or user plugin manifests before adding an instance.",
                    minHeight: 180
                )
            } else {
                ScrollView {
                    formFields
                        .padding(.horizontal, 24)
                        .padding(.vertical, 18)
                }
                .frame(maxHeight: 500)
            }

            if let validationError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(validationError)
                        .font(PiplyTheme.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(PiplyTheme.danger)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PiplyTheme.danger.opacity(0.1), in: .rect(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
            }

            Divider().opacity(0.45)
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(PiplyButtonStyle(role: .secondary))
                    .disabled(saving)
                Button(saving ? "Saving…" : "Save Instance", action: submit)
                    .buttonStyle(PiplyButtonStyle(role: .primary))
                    .disabled(plugins.isEmpty || saving)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 540)
        .background(PiplyTheme.canvas)
        .tint(PiplyTheme.accent)
        .onChange(of: pluginId) { _, _ in
            if !allowedConfigModes.contains(configMode), let first = allowedConfigModes.first {
                configMode = first
            }
        }
    }

    private var formFields: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    labeledField("Instance ID") {
                        TextField("e.g. us1", text: $id).piplyField().disabled(existing != nil)
                    }
                    labeledField("Display Name") {
                        TextField("US1 (10808)", text: $name).piplyField()
                    }
                }
                HStack(spacing: 12) {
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
                }
            }
            .padding(16)
            .preferenceSurface(cornerRadius: 16)

            VStack(alignment: .leading, spacing: 12) {
                configSourceInputs
                labeledField("Executable Override (Optional)") {
                    HStack(spacing: 8) {
                        TextField("/abs/path/to/binary", text: $executableOverride).piplyField()
                        Button("Browse…") { pickFile { executableOverride = $0 } }
                            .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                    }
                }
                Toggle("Auto-start when Piply launches", isOn: $autoStart)
                    .toggleStyle(PiplyToggleStyle(showsLabel: true, compact: true))
                    .padding(.top, 2)
            }
            .padding(16)
            .preferenceSurface(cornerRadius: 16)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    labeledField("SOCKS5 Endpoint") {
                        TextField("127.0.0.1:10801", text: $socksEndpoint).piplyField()
                    }
                    labeledField("Metrics Endpoint (Optional)") {
                        TextField("127.0.0.1:19301", text: $metricsEndpoint).piplyField()
                    }
                }
                labeledField("Control Endpoint (Optional)") {
                    TextField("127.0.0.1:19401 or unix:/path", text: $controlEndpoint).piplyField()
                }
                labeledField("Bind Policy") {
                    PiplySegmentedPicker(
                        options: [
                            (BindPolicy.loopbackOnly, "Loopback Only"),
                            (BindPolicy.reviewedCustom, "Reviewed Custom")
                        ],
                        selection: $bindPolicy,
                        minHeight: 30
                    )
                }
            }
            .padding(16)
            .preferenceSurface(cornerRadius: 16)

            healthCheckSection
        }
    }

    private var healthCheckSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Enable application-layer health check & self-healing", isOn: $healthEnabled)
                .toggleStyle(PiplyToggleStyle(showsLabel: true, compact: true))
            if healthEnabled {
                HStack(spacing: 12) {
                    labeledField("Probe Target (host:port)") {
                        TextField("connectivitycheck.gstatic.com:80", text: $healthTarget).piplyField()
                    }
                    labeledField("HTTP Path (Optional)") {
                        TextField("/generate_204", text: $healthHttpPath).piplyField()
                    }
                }
                HStack(spacing: 12) {
                    labeledField("Interval (sec)") {
                        TextField("60", text: $healthIntervalSec).piplyField()
                    }
                    labeledField("Timeout (ms)") {
                        TextField("5000", text: $healthTimeoutMs).piplyField()
                    }
                    labeledField("Failures") {
                        TextField("3", text: $healthFailureThreshold).piplyField()
                    }
                }
            }
        }
        .padding(16)
        .preferenceSurface(cornerRadius: 16)
    }

    @ViewBuilder
    private var configSourceInputs: some View {
        if configMode == "externalConfig" {
            labeledField("External Private Config (0400 / 0600)") {
                HStack(spacing: 8) {
                    TextField("/Users/.../.config/yamabiko/node.toml", text: $externalPath).piplyField()
                    Button("Browse…") { pickFile { externalPath = $0 } }
                        .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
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

    private func pickFile(onSelect: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let path = panel.url?.path {
            onSelect(path)
        }
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(PiplyTheme.micro).foregroundStyle(PiplyTheme.detail)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension InstanceEditorSheet {
    func submit() {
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
        let healthCheck = try buildValidatedHealthCheck()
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
            executableOverride: exe.isEmpty ? nil : exe,
            healthCheck: healthCheck
        )
        try def.validate()
        return def
    }

    private func buildValidatedHealthCheck() throws -> HealthCheckConfig? {
        guard healthEnabled else { return nil }
        let target = try HostPort.parse(healthTarget)
        let rawPath = healthHttpPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let interval = Int(healthIntervalSec.trimmingCharacters(in: .whitespaces)),
              let timeout = Int(healthTimeoutMs.trimmingCharacters(in: .whitespaces)),
              let failures = Int(healthFailureThreshold.trimmingCharacters(in: .whitespaces)) else {
            throw PiplyError(code: .invalidArgs, message: "Health check numeric fields must be valid integers.")
        }
        let cfg = HealthCheckConfig(
            enabled: true,
            target: target,
            httpPath: rawPath.isEmpty ? nil : rawPath,
            intervalSec: interval,
            timeoutMs: timeout,
            failureThreshold: failures
        )
        try cfg.validate()
        return cfg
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
            return .none(arguments: try validatedUserVariables())
        default:
            return .template(TemplateConfigSource(variables: try validatedUserVariables()))
        }
    }

    private func validatedUserVariables() throws -> [String: String] {
        let initialVariables: [String: String]
        switch existing?.configSource {
        case let .some(.template(tpl)): initialVariables = tpl.variables
        case let .some(.none(args)): initialVariables = args
        default: initialVariables = [:]
        }
        return try TemplateRenderer.mergeAndValidateEditorVariables(
            definitions: editableVariables,
            existing: initialVariables,
            editedValues: variableValues,
            editedNames: editedVariableNames
        )
    }

    private static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "externalConfig": return "External File (0400/0600)"
        case "template": return "Plugin Template"
        case "none": return "CLI Arguments"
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
