import AppKit
import SwiftUI

@MainActor
final class MenuBarPanelController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let content: () -> MenuBarPanelView?
    private let onVisibilityChanged: (Bool) -> Void
    private var panel: MenuPanel?
    private var globalClickMonitor: Any?
    private var localMonitor: Any?

    init(
        onVisibilityChanged: @escaping (Bool) -> Void,
        content: @escaping () -> MenuBarPanelView?
    ) {
        self.onVisibilityChanged = onVisibilityChanged
        self.content = content
        super.init()
        guard let button = item.button else { return }
        button.image = PiplyStatusIcon.image(alertState: .normal, isDarkMenuBar: false)
        button.imagePosition = .imageLeading
        button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.toolTip = "Piply"
        button.setAccessibilityLabel("Piply")
        button.target = self
        button.action = #selector(toggle)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func updateStatus(runningCount: Int, critical: Bool, warning: Bool) {
        guard let button = item.button else { return }
        let title = runningCount > 0 ? " \(runningCount)" : ""
        if button.title != title {
            button.title = title
        }
        let state: PiplyStatusAlertState = critical ? .critical : (warning ? .warning : .normal)
        let isDark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        button.image = PiplyStatusIcon.image(alertState: state, isDarkMenuBar: isDark)
        button.toolTip = critical ? "Piply · Attention Required" : "Piply (\(runningCount) running)"
    }

    @objc private func toggle() {
        if panel?.isVisible == true {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        guard let button = item.button, let window = button.window, let view = content() else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let bounds = (window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame)
            .insetBy(dx: 8, dy: 8)
        let width = MenuBarPanelView.width
        let top = min(bounds.maxY, anchor.minY - 6)
        let host = NSHostingController(rootView: view)
        let popup = panel ?? MenuPanel()
        panel = popup
        host.sizingOptions = []
        popup.contentViewController = host
        let maxHeight = min(660, max(280, top - bounds.minY))
        let fitting = host.sizeThatFits(in: NSSize(width: width, height: maxHeight))
        let height = min(max(ceil(fitting.height), 260), maxHeight)
        let left = min(max(bounds.minX, anchor.midX - width / 2), bounds.maxX - width)
        popup.setFrame(NSRect(x: round(left), y: round(top - height), width: width, height: height), display: true)
        popup.makeKeyAndOrderFront(nil)
        onVisibilityChanged(true)
        installMonitors()
    }

    func dismiss() {
        guard panel != nil else { return }
        removeMonitors()
        panel?.orderOut(nil)
        panel?.contentViewController = nil
        panel?.close()
        panel = nil
        onVisibilityChanged(false)
    }

    private func installMonitors() {
        removeMonitors()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.dismiss()
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53, let panel = self.panel, panel.isKeyWindow, event.window === panel {
                    self.dismiss()
                    return nil
                }
            } else if event.window !== self.panel && event.window !== self.item.button?.window {
                self.dismiss()
            }
            return event
        }
    }

    private func removeMonitors() {
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalClickMonitor = nil
        localMonitor = nil
    }
}

private final class MenuPanel: NSPanel {
    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .statusBar
        collectionBehavior = [.transient, .moveToActiveSpace, .ignoresCycle, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .none
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private enum PiplyStatusAlertState: Int {
    case normal = 0
    case warning = 1
    case critical = 2
}

@MainActor
private enum PiplyStatusIcon {
    private static let templateImage = renderTemplate()
    private static var alertCache: [Int: NSImage] = [:]

    static func image(alertState: PiplyStatusAlertState, isDarkMenuBar: Bool) -> NSImage {
        guard alertState != .normal else { return templateImage }
        let key = alertState.rawValue * 2 + (isDarkMenuBar ? 1 : 0)
        if let cached = alertCache[key] { return cached }
        let built = renderAlert(critical: alertState == .critical, isDarkMenuBar: isDarkMenuBar)
        alertCache[key] = built
        return built
    }

    private static func renderTemplate() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            drawGlyph(color: .black)
            return true
        }
        img.isTemplate = true
        return img
    }

    private static func renderAlert(critical: Bool, isDarkMenuBar: Bool) -> NSImage {
        let fg: NSColor = isDarkMenuBar ? .white : .black
        let dot: NSColor = critical
            ? NSColor(srgbRed: 0.96, green: 0.31, blue: 0.42, alpha: 1)
            : NSColor(srgbRed: 0.98, green: 0.68, blue: 0.22, alpha: 1)
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            drawGlyph(color: fg)
            let badge = NSBezierPath(ovalIn: NSRect(x: 12.2, y: 2.0, width: 4.5, height: 4.5))
            dot.setFill()
            badge.fill()
            return true
        }
        img.isTemplate = false
        return img
    }

    private static func drawGlyph(color: NSColor) {
        let pipe = NSBezierPath()
        pipe.move(to: NSPoint(x: 3.5, y: 6.0))
        pipe.line(to: NSPoint(x: 9.0, y: 12.5))
        pipe.line(to: NSPoint(x: 14.5, y: 6.0))
        color.setStroke()
        pipe.lineWidth = 1.6
        pipe.lineCapStyle = .round
        pipe.lineJoinStyle = .round
        pipe.stroke()

        color.setFill()
        for pt in [NSPoint(x: 3.5, y: 6.0), NSPoint(x: 9.0, y: 12.5), NSPoint(x: 14.5, y: 6.0)] {
            NSBezierPath(ovalIn: NSRect(x: pt.x - 1.9, y: pt.y - 1.9, width: 3.8, height: 3.8)).fill()
        }
    }
}
