import PiplyCore
import SwiftUI

struct InstanceEditorSheet: View {
    let plugins: [LoadedPlugin]
    let existing: InstanceDefinition?
    let onSave: (InstanceDefinition) -> Void
    let onCancel: () -> Void

    @State private var id: String
    @State private var name: String
    @State private var pluginId: String
    @State private var configMode: String
    @State private var externalPath: String
    @State private var socksEndpoint: String
    @State private var metricsEndpoint: String
    @State private var controlEndpoint: String
    @State private var bindPolicy: BindPolicy
    @State private var executableOverride: String
    @State private var validationError: String?

    init(
        plugins: [LoadedPlugin],
        existing: InstanceDefinition?,
        onSave: @escaping (InstanceDefinition) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.plugins = plugins
        self.existing = existing
        self.onSave = onSave
        self.onCancel = onCancel
        _id = State(initialValue: existing?.id ?? "")
        _name = State(initialValue: existing?.name ?? "")
        _pluginId = State(initialValue: existing?.pluginId ?? plugins.first?.manifest.id ?? "yamabiko")
        _socksEndpoint = State(initialValue: existing?.socksEndpoint.displayString ?? "127.0.0.1:10801")
        _metricsEndpoint = State(initialValue: existing?.metricsEndpoint?.displayString ?? "")
        _controlEndpoint = State(initialValue: Self.controlString(existing?.controlEndpoint))
        _bindPolicy = State(initialValue: existing?.bindPolicy ?? .loopbackOnly)
        _executableOverride = State(initialValue: existing?.executableOverride ?? "")
        let initialMode: String
        let initialPath: String
        switch existing?.configSource {
        case let .some(.externalConfig(ext)):
            initialMode = "externalConfig"
            initialPath = ext.path
        case .some(.none):
            initialMode = "none"
            initialPath = ""
        default:
            initialMode = "template"
            initialPath = ""
        }
        _configMode = State(initialValue: initialMode)
        _externalPath = State(initialValue: initialPath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "Add SOCKS5 Instance" : "Edit \(existing?.id ?? "")")
                .font(PiplyTheme.title)

            formFields
            if let validationError {
                Text(validationError).font(PiplyTheme.caption).foregroundStyle(PiplyTheme.danger)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(PiplyButtonStyle(role: .secondary))
                Button("Save", action: submit)
                    .buttonStyle(PiplyButtonStyle(role: .primary))
            }
        }
        .padding(20)
        .frame(width: 460)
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
                    options: [
                        ("externalConfig", "External Private File (0400/0600)"),
                        ("template", "Rendered Plugin Template"),
                        ("none", "CLI Arguments Only")
                    ],
                    selection: $configMode
                )
            }
            if configMode == "externalConfig" {
                labeledField("Config File Path") {
                    TextField("/abs/path/to/config.toml", text: $externalPath).piplyField()
                }
            }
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
            labeledField("Executable Override (Optional)") {
                TextField("/abs/path/to/binary", text: $executableOverride).piplyField()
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
        do {
            let socks = try HostPort.parse(socksEndpoint)
            let metrics = metricsEndpoint.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil : try HostPort.parse(metricsEndpoint)
            let ctrl = controlEndpoint.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil : try LocalEndpoint.parse(controlEndpoint)
            let source: ConfigSource
            switch configMode {
            case "externalConfig":
                source = .externalConfig(ExternalConfigSource(path: externalPath))
            case "none":
                source = .none(arguments: [:])
            default:
                source = .template(TemplateConfigSource(variables: [:]))
            }
            let exe = executableOverride.trimmingCharacters(in: .whitespaces)
            let def = InstanceDefinition(
                id: id.trimmingCharacters(in: .whitespaces),
                name: name.trimmingCharacters(in: .whitespaces).isEmpty ? id : name,
                pluginId: pluginId,
                configSource: source,
                socksEndpoint: socks,
                metricsEndpoint: metrics,
                controlEndpoint: ctrl,
                bindPolicy: bindPolicy,
                executableOverride: exe.isEmpty ? nil : exe
            )
            try def.validate()
            onSave(def)
        } catch {
            validationError = "\(error)"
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
