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
        NSApp.setActivationPolicy(.regular)
        if NSApp.mainMenu == nil { NSApp.mainMenu = Self.workspaceMenu() }
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let host = NSHostingController(rootView: WorkspaceRootView(viewModel: viewModel))
        host.sizingOptions = []
        let win = NSWindow(contentViewController: host)
        win.title = "Piply"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        let toolbar = NSToolbar(identifier: "PiplyWorkspaceToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        win.toolbar = toolbar
        win.toolbarStyle = .unified
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.backgroundColor = .clear
        win.isOpaque = false
        win.isReleasedWhenClosed = false
        win.contentMinSize = NSSize(width: 860, height: 580)
        win.setContentSize(NSSize(width: 960, height: 700))
        win.center()
        win.setFrameAutosaveName("Piply Workspace")
        win.delegate = self
        window = win
        onVisibilityChanged(true)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func closeIfOpen() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
        NSApp.mainMenu = nil
        NSApp.setActivationPolicy(.accessory)
        onVisibilityChanged(false)
    }

    private static func workspaceMenu() -> NSMenu {
        let bar = NSMenu()
        let app = NSMenu(title: "Piply")
        app.addItem(withTitle: "Hide Piply", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit Piply", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for submenu in [app, file, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            bar.addItem(item)
        }
        return bar
    }
}
