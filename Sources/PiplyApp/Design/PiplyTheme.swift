import AppKit
import PiplyCore
import SwiftUI

enum PiplyTheme {
    static let canvas = color(0xF3F5FA, 0x14161F)
    static let surface = color(0xFFFFFF, 0x242836)
    static let inset = color(0xE2E7F3, 0x32374A)
    static let sidebar = color(0xDFE7F7, 0x191D2C)
    static let console = color(0x131722, 0x0C0F18)
    static let switchOff = color(0xC5CCD9, 0x4A5168)
    static let edge = color(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.58, darkAlpha: 0.11)
    static let detail = color(0x4E5970, 0xBAC3D6)
    static let muted = color(0x6B768C, 0x8A95AC)
    static let accent = color(0x364CD1, 0xA4B9FF)
    static let accentNSColor = dynamicNSColor(0x364CD1, 0xA4B9FF)
    static let violet = color(0x7940C5, 0xC7A4FF)
    static let success = color(0x007456, 0x58DDB8)
    static let caution = color(0x975006, 0xFFBD69)
    static let danger = color(0xBF2945, 0xFF8598)
    static let action = Color(red: 0.25, green: 0.33, blue: 0.88)
    static let actionNSColor = NSColor(srgbRed: 0.25, green: 0.33, blue: 0.88, alpha: 1)

    static let title = Font.system(size: 26, weight: .bold)
    static let heading = Font.system(size: 15.5, weight: .semibold)
    static let label = Font.system(size: 13.5, weight: .medium)
    static let caption = Font.system(size: 12.5)
    static let micro = Font.system(size: 11, weight: .semibold)
    static let mono = Font.system(size: 12, design: .monospaced)

    static let panelRadius: CGFloat = 28
    static let radius: CGFloat = 20
    static let cardRadius: CGFloat = 16
    static let rowRadius: CGFloat = 12
    static let controlHeight: CGFloat = 38
    static let compactControlHeight: CGFloat = 34

    static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.16, green: 0.24, blue: 0.62),
            Color(red: 0.25, green: 0.33, blue: 0.84),
            Color(red: 0.12, green: 0.44, blue: 0.66)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    private static func dynamicNSColor(
        _ light: UInt32,
        _ dark: UInt32,
        lightAlpha: CGFloat = 1,
        darkAlpha: CGFloat = 1
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }
    }

    private static func color(
        _ light: UInt32,
        _ dark: UInt32,
        lightAlpha: CGFloat = 1,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(nsColor: dynamicNSColor(light, dark, lightAlpha: lightAlpha, darkAlpha: darkAlpha))
    }
}

@MainActor
enum PiplyBrandLogo {
    static let cachedImage: NSImage = render(size: 128)

    private static func render(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let radius = size * 0.225
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            let gradient = NSGradient(colors: [
                NSColor(srgbRed: 0.14, green: 0.20, blue: 0.50, alpha: 1),
                NSColor(srgbRed: 0.25, green: 0.33, blue: 0.86, alpha: 1),
                NSColor(srgbRed: 0.10, green: 0.48, blue: 0.68, alpha: 1)
            ])
            gradient?.draw(in: path, angle: -42)

            let pipe = NSBezierPath()
            pipe.move(to: NSPoint(x: size * 0.24, y: size * 0.36))
            pipe.line(to: NSPoint(x: size * 0.50, y: size * 0.64))
            pipe.line(to: NSPoint(x: size * 0.76, y: size * 0.36))
            NSColor(srgbRed: 0.58, green: 0.94, blue: 0.90, alpha: 0.95).setStroke()
            pipe.lineWidth = size * 0.085
            pipe.lineCapStyle = .round
            pipe.lineJoinStyle = .round
            pipe.stroke()

            let nodeSize = size * 0.18
            NSColor.white.setFill()
            for pt in [
                NSPoint(x: size * 0.24, y: size * 0.36),
                NSPoint(x: size * 0.50, y: size * 0.64),
                NSPoint(x: size * 0.76, y: size * 0.36)
            ] {
                let dot = NSRect(x: pt.x - nodeSize / 2, y: pt.y - nodeSize / 2, width: nodeSize, height: nodeSize)
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
    }
}

struct PiplyBrandLogoView: View {
    let size: CGFloat

    var body: some View {
        let radius = size * 0.225
        Image(nsImage: PiplyBrandLogo.cachedImage)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: radius, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: max(2, size * 0.08), y: max(1, size * 0.04))
            .accessibilityHidden(true)
    }
}

struct PiplyVersionBadge: View {
    var compact = true

    var body: some View {
        Text("v\(PiplyVersion.current)")
            .font(.system(size: compact ? 10.5 : 12, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(PiplyTheme.detail)
            .padding(.horizontal, compact ? 8 : 11)
            .frame(height: compact ? 20 : 26)
            .background(PiplyTheme.inset.opacity(0.85), in: Capsule())
            .overlay {
                Capsule().strokeBorder(PiplyTheme.edge, lineWidth: 0.6)
            }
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

struct ToolbarFeedback: Equatable {
    let symbol: String
    let color: Color
    var spins = false
}

struct ToolbarAction: View {
    let title: String
    let symbol: String
    var fill: Color = PiplyTheme.surface.opacity(0.76)
    var tint: Color?
    var feedback: (() -> ToolbarFeedback)?
    let action: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeFeedback: ToolbarFeedback?
    @State private var spinDegrees = 0.0
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        let currentSymbol = activeFeedback?.symbol ?? symbol
        let currentColor = activeFeedback?.color ?? tint ?? PiplyTheme.detail
        let ringColor = activeFeedback.map { $0.color.opacity(0.55) } ?? PiplyTheme.edge
        Button {
            action()
            triggerFeedback()
        } label: {
            Label(title, systemImage: currentSymbol)
                .labelStyle(.iconOnly)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(currentColor)
                .rotationEffect(.degrees(spinDegrees))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 36, height: 36)
                .background {
                    Group {
                        Circle().fill(reduceTransparency ? PiplyTheme.surface : fill)
                        #if compiler(>=6.2)
                        if #available(macOS 26, *), !reduceTransparency {
                            Color.clear.glassEffect(.regular.interactive(!reduceMotion), in: .circle)
                        }
                        #endif
                    }
                    .allowsHitTesting(false)
                }
                .overlay {
                    Circle()
                        .strokeBorder(ringColor, lineWidth: activeFeedback == nil ? 0.7 : 1.0)
                        .allowsHitTesting(false)
                }
                .contentShape(Circle())
        }
        .buttonStyle(PressFeedback())
        .help(title)
        .onDisappear { resetTask?.cancel() }
    }

    private func triggerFeedback() {
        guard let next = feedback?() else { return }
        resetTask?.cancel()
        if next.spins && !reduceMotion {
            withAnimation(.easeInOut(duration: 0.42)) { spinDegrees += 360 }
        }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.16)) {
            activeFeedback = next
        }
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) {
                activeFeedback = nil
            }
        }
    }
}
