import AppKit
import SwiftUI

enum PiplyTheme {
    static let canvas = color(0xF3F6FA, 0x10141B)
    static let surface = color(0xFFFFFF, 0x1C222D)
    static let inset = color(0xE2E8F0, 0x26303E)
    static let sidebar = color(0xDDE5EF, 0x141923)
    static let console = color(0x131820, 0x0B0F16)
    static let switchOff = color(0xC2CCD8, 0x454F61)
    static let edge = color(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.62, darkAlpha: 0.11)
    static let detail = color(0x475569, 0xB3C0D1)
    static let muted = color(0x64748B, 0x8291A6)
    static let accent = color(0x0D7A74, 0x4DE0C6)
    static let action = color(0x0C6E6A, 0x13807A)
    static let success = color(0x077850, 0x4ADEA6)
    static let caution = color(0x9A5207, 0xFFB85C)
    static let danger = color(0xBE2440, 0xFF7E93)

    static let title = Font.system(size: 22, weight: .bold)
    static let heading = Font.system(size: 14.5, weight: .semibold)
    static let label = Font.system(size: 13, weight: .medium)
    static let caption = Font.system(size: 12)
    static let micro = Font.system(size: 11, weight: .medium)
    static let mono = Font.system(size: 11.5, design: .monospaced)

    static let panelRadius: CGFloat = 22
    static let cardRadius: CGFloat = 14
    static let rowRadius: CGFloat = 10
    static let controlHeight: CGFloat = 34
    static let compactControlHeight: CGFloat = 28

    private static func color(
        _ light: UInt32,
        _ dark: UInt32,
        lightAlpha: CGFloat = 1,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        })
    }
}

struct PiplyBrandLogoView: View {
    let size: CGFloat

    var body: some View {
        let radius = size * 0.24
        Canvas { context, canvasSize in
            let rect = CGRect(origin: .zero, size: canvasSize)
            let bg = Gradient(colors: [
                Color(red: 0.08, green: 0.16, blue: 0.22),
                Color(red: 0.04, green: 0.08, blue: 0.12)
            ])
            context.fill(
                Path(roundedRect: rect, cornerRadius: radius),
                with: .linearGradient(bg, startPoint: .zero, endPoint: CGPoint(x: rect.maxX, y: rect.maxY))
            )
            let stroke = max(1.4, size * 0.09)
            var pipe = Path()
            pipe.move(to: CGPoint(x: size * 0.24, y: size * 0.64))
            pipe.addLine(to: CGPoint(x: size * 0.50, y: size * 0.36))
            pipe.addLine(to: CGPoint(x: size * 0.76, y: size * 0.64))
            context.stroke(
                pipe,
                with: .color(Color(red: 0.30, green: 0.88, blue: 0.78)),
                style: StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round)
            )
            let nodeSize = size * 0.18
            for pt in [
                CGPoint(x: size * 0.24, y: size * 0.64),
                CGPoint(x: size * 0.50, y: size * 0.36),
                CGPoint(x: size * 0.76, y: size * 0.64)
            ] {
                let dot = CGRect(x: pt.x - nodeSize / 2, y: pt.y - nodeSize / 2, width: nodeSize, height: nodeSize)
                context.fill(Path(ellipseIn: dot), with: .color(.white))
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 0.7)
        }
        .accessibilityHidden(true)
    }
}

struct WindowMaterial: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    var radius: CGFloat = 0
    var alwaysActive = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        return effect
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.state = (alwaysActive || material == .popover || material == .hudWindow)
            ? .active
            : .followsWindowActiveState
        view.material = material
        view.layer?.cornerRadius = radius
    }
}

struct PressFeedback: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        configuration.label
            .brightness(pressed ? -0.07 : (enabled && hovered ? 0.025 : 0))
            .opacity(enabled ? 1 : 0.48)
            .scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: pressed)
            .onHover { hovered = $0 }
    }
}

struct ToolbarAction: View {
    let title: String
    let symbol: String
    var tint: Color?
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(tint ?? PiplyTheme.detail)
                .frame(width: 30, height: 30)
                .background(
                    PiplyTheme.surface.opacity(reduceTransparency ? 1 : 0.76),
                    in: Circle()
                )
                .overlay {
                    Circle().strokeBorder(PiplyTheme.edge, lineWidth: 0.7)
                }
                .contentShape(Circle())
        }
        .buttonStyle(PressFeedback())
        .help(title)
    }
}
