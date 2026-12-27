import SwiftUI

enum PiplyButtonRole {
    case primary
    case secondary
    case caution
    case destructive
}

struct PiplyButtonStyle: ButtonStyle {
    var role: PiplyButtonRole = .secondary
    var compact = false
    var horizontalPadding: CGFloat = 12
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        let height: CGFloat = compact ? PiplyTheme.compactControlHeight : PiplyTheme.controlHeight
        let radius: CGFloat = compact ? 9 : 10
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: height)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(backgroundFill))
            .overlay {
                if role != .primary || !enabled {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.7)
                }
            }
            .brightness(pressed ? -0.08 : (enabled && hovered ? 0.035 : 0))
            .scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .contentShape(.rect(cornerRadius: radius, style: .continuous))
            .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: pressed)
            .onHover { hovered = $0 }
    }

    private var foregroundColor: Color {
        guard enabled else { return PiplyTheme.detail.opacity(0.55) }
        return switch role {
        case .primary: .white
        case .secondary: .primary
        case .caution: PiplyTheme.caution
        case .destructive: PiplyTheme.danger
        }
    }

    private var borderColor: Color {
        guard enabled else { return PiplyTheme.edge }
        return switch role {
        case .primary, .secondary: PiplyTheme.edge
        case .caution: PiplyTheme.caution.opacity(0.32)
        case .destructive: PiplyTheme.danger.opacity(0.32)
        }
    }

    private var backgroundFill: AnyShapeStyle {
        guard enabled else { return AnyShapeStyle(PiplyTheme.inset.opacity(0.68)) }
        return switch role {
        case .primary: AnyShapeStyle(PiplyTheme.action.gradient)
        case .secondary: AnyShapeStyle(PiplyTheme.inset.opacity(0.84))
        case .caution: AnyShapeStyle(PiplyTheme.caution.opacity(0.15))
        case .destructive: AnyShapeStyle(PiplyTheme.danger.opacity(0.14))
        }
    }
}

struct PiplyToggleStyle: ToggleStyle {
    var showsLabel = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            let trackColor = configuration.isOn ? PiplyTheme.action : PiplyTheme.switchOff
            let pill = ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(trackColor.opacity(enabled ? (hovered ? 0.92 : 1) : 0.45))
                    .frame(width: 40, height: 22)
                Circle()
                    .fill(.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                    .padding(3)
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.14), value: configuration.isOn)

            if showsLabel {
                HStack(spacing: 8) {
                    pill
                    configuration.label
                }
                .contentShape(Rectangle())
            } else {
                pill.contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.checkbox)
        }
        .onHover { hovered = $0 }
    }
}

struct PiplySelectMenu<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var compact = false
    @State private var hovered = false

    private var currentTitle: String {
        options.first { $0.value == selection }?.title ?? String(describing: selection)
    }

    var body: some View {
        let height = compact ? PiplyTheme.compactControlHeight : PiplyTheme.controlHeight
        Menu {
            ForEach(options, id: \.value) { option in
                Button {
                    selection = option.value
                } label: {
                    if option.value == selection {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentTitle)
                    .font(.system(size: compact ? 11.5 : 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(PiplyTheme.detail)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: height)
            .background(
                PiplyTheme.inset.opacity(hovered ? 0.95 : 0.78),
                in: .rect(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(PiplyTheme.edge, lineWidth: 0.7)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(title)
        .accessibilityValue(currentTitle)
        .onHover { hovered = $0 }
    }
}

struct PiplyStepper: View {
    let value: Int
    let range: ClosedRange<Int>
    let step: Int
    var suffix: String = ""
    let onChange: (Int) -> Void

    var body: some View {
        HStack(spacing: 5) {
            stepButton("Decrease \(step)", symbol: "minus", delta: -step)
            Text("\(value)\(suffix)")
                .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                .frame(minWidth: 56)
            stepButton("Increase \(step)", symbol: "plus", delta: step)
        }
        .padding(3)
        .background(PiplyTheme.inset.opacity(0.76), in: Capsule(style: .continuous))
        .overlay { Capsule(style: .continuous).strokeBorder(PiplyTheme.edge, lineWidth: 0.6) }
    }

    private func stepButton(_ label: String, symbol: String, delta: Int) -> some View {
        let next = min(range.upperBound, max(range.lowerBound, value + delta))
        let enabled = next != value
        return Button { onChange(next) } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(enabled ? Color.primary : PiplyTheme.detail.opacity(0.4))
                .frame(width: 24, height: 24)
                .background(PiplyTheme.surface.opacity(enabled ? 0.92 : 0.4), in: Circle())
        }
        .buttonStyle(PressFeedback())
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

struct PiplyFieldModifier: ViewModifier {
    var height: CGFloat = PiplyTheme.controlHeight

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: height)
            .background(PiplyTheme.surface.opacity(0.9), in: .rect(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(PiplyTheme.edge, lineWidth: 0.8)
            }
    }
}

extension View {
    func piplyField(height: CGFloat = PiplyTheme.controlHeight) -> some View {
        modifier(PiplyFieldModifier(height: height))
    }
}

struct PreferenceGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(PiplyTheme.heading)
                .foregroundStyle(.primary)
            VStack(spacing: 0) {
                content()
            }
            .background(PiplyTheme.surface, in: .rect(cornerRadius: PiplyTheme.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: PiplyTheme.cardRadius, style: .continuous)
                    .strokeBorder(PiplyTheme.edge, lineWidth: 0.7)
            }
        }
    }
}

struct PreferenceRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(PiplyTheme.label)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(PiplyTheme.caption)
                        .foregroundStyle(PiplyTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}
