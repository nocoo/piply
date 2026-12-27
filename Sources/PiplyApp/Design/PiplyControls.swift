import AppKit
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
    var horizontalPadding: CGFloat = 15
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        let height: CGFloat = compact ? PiplyTheme.compactControlHeight : PiplyTheme.controlHeight
        let radius: CGFloat = compact ? 11 : 12
        configuration.label
            .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: height)
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(backgroundFill)
            }
            .overlay {
                if role != .primary || !enabled {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.7)
                }
            }
            .brightness(pressed ? -0.08 : (enabled && hovered ? 0.04 : 0))
            .scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .contentShape(.rect(cornerRadius: radius, style: .continuous))
            .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: pressed)
            .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: enabled)
            .onHover { hovered = $0 }
    }

    private var foregroundColor: Color {
        guard enabled else { return PiplyTheme.detail.opacity(0.6) }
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
        guard enabled else { return AnyShapeStyle(PiplyTheme.inset.opacity(0.72)) }
        return switch role {
        case .primary: AnyShapeStyle(PiplyTheme.action.gradient)
        case .secondary: AnyShapeStyle(PiplyTheme.inset.opacity(0.86))
        case .caution: AnyShapeStyle(PiplyTheme.caution.opacity(0.15))
        case .destructive: AnyShapeStyle(PiplyTheme.danger.opacity(0.14))
        }
    }
}

struct PiplyToggleStyle: ToggleStyle {
    var showsLabel = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let trackWidth: CGFloat = compact ? 40 : 48
        let trackHeight: CGFloat = compact ? 24 : 28
        let knobSize: CGFloat = compact ? 18 : 22
        Button {
            configuration.isOn.toggle()
        } label: {
            let trackColor = configuration.isOn ? PiplyTheme.action : PiplyTheme.switchOff
            let pill = ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(trackColor.opacity(enabled ? (hovered ? 0.92 : 1) : 0.45))
                    .frame(width: trackWidth, height: trackHeight)
                Circle()
                    .fill(.white)
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: .black.opacity(0.18), radius: 2.5, y: 1)
                    .padding(3)
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.18), value: configuration.isOn)

            if showsLabel {
                HStack(spacing: 10) {
                    pill
                    configuration.label
                        .font(PiplyTheme.label)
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

struct PiplySegmentedPicker<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var minHeight: CGFloat = 32
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.value) { option in
                segment(option)
            }
        }
        .padding(4)
        .background(
            PiplyTheme.inset.opacity(reduceTransparency ? 1 : 0.78),
            in: Capsule(style: .continuous)
        )
        .overlay {
            Capsule(style: .continuous).strokeBorder(PiplyTheme.edge, lineWidth: 0.6)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.14), value: selection)
    }

    private func segment(_ option: (value: Value, title: String)) -> some View {
        let selected = selection == option.value
        return Button {
            guard !selected else { return }
            selection = option.value
        } label: {
            Text(option.title)
                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(selected ? PiplyTheme.accent : PiplyTheme.detail)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: minHeight)
                .background {
                    if selected {
                        Capsule(style: .continuous)
                            .fill(PiplyTheme.surface)
                            .shadow(color: .black.opacity(0.11), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "piplySegment", in: indicator)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(PressFeedback())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct PiplySelectMenu<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var compact = false
    var width: CGFloat?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var isOpen = false
    @State private var anchorView: NSView?

    private var currentTitle: String {
        options.first { $0.value == selection }?.title ?? String(describing: selection)
    }

    var body: some View {
        let height = compact ? PiplyTheme.compactControlHeight : PiplyTheme.controlHeight
        Button(action: presentNativeMenu) {
            HStack(spacing: 8) {
                Text(currentTitle)
                    .font(.system(size: compact ? 12.5 : 13.5, weight: .medium))
                    .foregroundStyle(enabled ? Color.primary : PiplyTheme.detail.opacity(0.62))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isOpen ? PiplyTheme.accent : PiplyTheme.detail)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: width ?? .infinity, minHeight: height)
            .background(
                PiplyTheme.surface.opacity(enabled ? (hovered || isOpen ? 1.0 : 0.9) : 0.55),
                in: .rect(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isOpen ? PiplyTheme.accent.opacity(0.72) : PiplyTheme.edge,
                        lineWidth: isOpen ? 1.5 : 0.8
                    )
            }
            .shadow(color: .black.opacity(0.04), radius: 3, y: 1)
            .contentShape(.rect(cornerRadius: 12, style: .continuous))
            .background(SelectMenuAnchor { view in
                if anchorView !== view { anchorView = view }
            })
        }
        .buttonStyle(.plain)
        .frame(width: width)
        .accessibilityLabel(title)
        .accessibilityValue(currentTitle)
        .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: hovered)
        .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: isOpen)
        .onHover { hovered = $0 }
    }

    private func presentNativeMenu() {
        guard enabled, let anchor = anchorView, !options.isEmpty else { return }
        let menu = NSMenu(title: title)
        let font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        let maxTextWidth = options
            .map { ceil(($0.title as NSString).size(withAttributes: [.font: font]).width) }
            .max() ?? 0
        let menuWidth = min(360, max(anchor.bounds.width, maxTextWidth + 52))
        menu.minimumWidth = menuWidth
        for option in options {
            let value = option.value
            let item = NSMenuItem()
            item.view = SelectMenuRowView(
                title: option.title,
                isSelected: option.value == selection,
                width: menuWidth
            ) {
                selection = value
            }
            menu.addItem(item)
        }
        isOpen = true
        _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchor)
        isOpen = false
    }
}

private struct SelectMenuAnchor: NSViewRepresentable {
    let onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onResolve(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { onResolve(nsView) }
    }
}

@MainActor
private final class SelectMenuRowView: NSView {
    private static let rowHeight: CGFloat = 34

    private let title: String
    private let isSelected: Bool
    private let onSelect: () -> Void
    private var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    init(title: String, isSelected: Bool, width: CGFloat, onSelect: @escaping () -> Void) {
        self.title = title
        self.isSelected = isSelected
        self.onSelect = onSelect
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.rowHeight))
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var allowsVibrancy: Bool { true }
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        addTrackingArea(NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        onSelect()
    }

    override func draw(_ dirtyRect: NSRect) {
        let pillRect = bounds.insetBy(dx: 6, dy: 2)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 8, yRadius: 8)
        if isHovered {
            PiplyTheme.actionNSColor.setFill()
            pillPath.fill()
        } else if isSelected {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            pillPath.fill()
        }
        let fgColor: NSColor = isHovered ? .white : .labelColor
        let font = NSFont.systemFont(ofSize: 13.5, weight: isSelected ? .semibold : .medium)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor,
            .paragraphStyle: style
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let trailingReserve: CGFloat = isSelected ? 34 : 16
        let textRect = NSRect(
            x: 16,
            y: round((bounds.height - textSize.height) * 0.5),
            width: max(20, bounds.width - 16 - trailingReserve),
            height: ceil(textSize.height)
        )
        (title as NSString).draw(in: textRect, withAttributes: attrs)
        drawSelectionMark(isHovered: isHovered)
    }

    private func drawSelectionMark(isHovered: Bool) {
        guard isSelected,
              let symbol = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) else { return }
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(.init(paletteColors: [isHovered ? .white : PiplyTheme.accentNSColor]))
        guard let tinted = symbol.withSymbolConfiguration(cfg) else { return }
        let iconSize = tinted.size
        let iconRect = NSRect(
            x: bounds.maxX - 16 - iconSize.width,
            y: round((bounds.height - iconSize.height) * 0.5),
            width: iconSize.width,
            height: iconSize.height
        )
        tinted.draw(in: iconRect)
    }
}

struct PiplyStepper: View {
    let value: Int
    let range: ClosedRange<Int>
    let step: Int
    var suffix: String = ""
    let onChange: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            stepButton("Decrease \(step)", symbol: "minus", delta: -step)
            Text("\(value)\(suffix)")
                .font(.system(size: 14.5, weight: .semibold, design: .rounded).monospacedDigit())
                .frame(minWidth: 64)
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: value)
            stepButton("Increase \(step)", symbol: "plus", delta: step)
        }
        .padding(4)
        .background(PiplyTheme.inset.opacity(0.76), in: Capsule(style: .continuous))
        .overlay { Capsule(style: .continuous).strokeBorder(PiplyTheme.edge, lineWidth: 0.6) }
    }

    private func stepButton(_ label: String, symbol: String, delta: Int) -> some View {
        let next = min(range.upperBound, max(range.lowerBound, value + delta))
        let enabled = next != value
        return Button { onChange(next) } label: {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(enabled ? Color.primary : PiplyTheme.detail.opacity(0.42))
                .frame(width: 30, height: 30)
                .background(PiplyTheme.surface.opacity(enabled ? 0.92 : 0.4), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressFeedback())
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

struct PiplyFieldModifier: ViewModifier {
    var height: CGFloat = PiplyTheme.controlHeight
    var isFocused = false
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .padding(.horizontal, 14)
            .frame(height: height)
            .background(
                PiplyTheme.surface.opacity(enabled ? 0.92 : 0.55),
                in: .rect(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isFocused ? PiplyTheme.accent.opacity(0.72) : PiplyTheme.edge,
                        lineWidth: isFocused ? 1.5 : 0.8
                    )
            }
            .shadow(color: .black.opacity(0.04), radius: 3, y: 1)
    }
}

extension View {
    func piplyField(height: CGFloat = PiplyTheme.controlHeight, focused: Bool = false) -> some View {
        modifier(PiplyFieldModifier(height: height, isFocused: focused))
    }
}
