import AppKit
import SwiftUI

@MainActor
final class WorkspaceWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel: PiplyViewModel
    private let onVisibilityChanged: (Bool) -> Void

    init(viewModel: PiplyViewModel, onVisibilityChanged: @escaping (Bool) -> Void) {
        self.viewModel = viewModel
        self.onVisibilityChanged = onVisibilityChanged
        super.init()
    }

    func show(tab: WorkspaceTab? = nil) {
        if let tab { viewModel.selectedTab = tab }
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Piply"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.minSize = NSSize(width: 720, height: 480)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.contentViewController = NSHostingController(rootView: WorkspaceRootView(viewModel: viewModel))
        window = win
        onVisibilityChanged(true)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeIfOpen() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        // Release SwiftUI hosting tree deterministically to keep idle physical footprint minimal.
        window?.contentViewController = nil
        window = nil
        onVisibilityChanged(false)
    }
}
