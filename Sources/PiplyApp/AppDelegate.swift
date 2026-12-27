import AppKit
import Foundation
import PiplyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var ownerLock: FileLock?
    private var paths: ConfigPaths?
    private var supervisor: InstanceSupervisor?
    private var controlServer: ControlSocketServer?
    private var viewModel: PiplyViewModel?
    private var menuBarController: MenuBarPanelController?
    private var workspaceController: WorkspaceWindowController?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            let resolved = try ConfigPaths.resolve()
            try resolved.ensureDirectories()
            guard let lock = try FileLock.acquire(at: resolved.ownerLockURL, nonBlocking: true) else {
                NSApp.terminate(nil)
                return
            }
            self.ownerLock = lock
            self.paths = resolved

            let sup = InstanceSupervisor(paths: resolved, ownerTag: "app")
            try sup.reconcileOnStartup()
            self.supervisor = sup

            let vm = PiplyViewModel(paths: resolved, supervisor: sup)
            self.viewModel = vm

            let server = try makeControlServer(paths: resolved, viewModel: vm)
            try server.start()
            self.controlServer = server

            let workspace = WorkspaceWindowController(viewModel: vm) { [weak vm] visible in
                vm?.setWindowVisible(visible)
            }
            self.workspaceController = workspace

            let menuBar = makeMenuBarController(viewModel: vm)
            self.menuBarController = menuBar
            vm.onStatusSummaryChanged = { [weak menuBar] running, critical, warning in
                menuBar?.updateStatus(runningCount: running, critical: critical, warning: warning)
            }
            vm.refreshStaticState()
        } catch {
            NSApp.terminate(nil)
        }
    }

    private func makeControlServer(paths: ConfigPaths, viewModel vm: PiplyViewModel) throws -> ControlSocketServer {
        try ControlSocketServer(socketURL: paths.socketURL) { [weak vm] req in
            let res = CLIRouter.execute(
                arguments: [req.command] + req.arguments,
                environment: ProcessInfo.processInfo.environment,
                isOwnerServer: true
            )
            DispatchQueue.main.async {
                vm?.refreshStaticState()
            }
            return ControlRPCResponse(
                requestId: req.requestId,
                exitCode: res.exitCode,
                stdout: res.stdout,
                stderr: res.stderr,
                status: .completed
            )
        }
    }

    private func makeMenuBarController(viewModel vm: PiplyViewModel) -> MenuBarPanelController {
        MenuBarPanelController(
            onVisibilityChanged: { [weak vm] visible in
                vm?.setPanelVisible(visible)
            },
            content: { [weak self, weak vm] in
                guard let self, let vm else { return nil }
                return MenuBarPanelView(
                    viewModel: vm,
                    onOpenWorkspace: { tab in
                        self.menuBarController?.dismiss()
                        self.workspaceController?.show(tab: tab)
                    },
                    onAddInstance: {
                        self.menuBarController?.dismiss()
                        self.workspaceController?.show(tab: .instances)
                    },
                    onQuit: {
                        self.menuBarController?.dismiss()
                        NSApp.terminate(nil)
                    }
                )
            }
        )
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateNow }
        terminating = true
        menuBarController?.dismiss()
        workspaceController?.closeIfOpen()

        let currentPolicy = viewModel?.config.quitPolicy ?? .stop
        let hasRunning = (viewModel?.runningCount ?? 0) > 0
        let chosenPolicy: QuitPolicy
        if currentPolicy == .ask && hasRunning {
            guard let decision = promptQuitDecision() else {
                terminating = false
                return .terminateCancel
            }
            chosenPolicy = decision
        } else {
            chosenPolicy = currentPolicy == .ask ? .stop : currentPolicy
        }

        let sup = supervisor
        let srv = controlServer
        let lock = ownerLock
        DispatchQueue.global(qos: .userInitiated).async {
            srv?.stop()
            sup?.shutdownAll(policy: chosenPolicy)
            lock?.release()
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    private func promptQuitDecision() -> QuitPolicy? {
        let alert = NSAlert()
        alert.messageText = "Quit Piply?"
        alert.informativeText = "Choose whether to stop running SOCKS5 instances or keep them detached."
        alert.addButton(withTitle: "Stop & Quit")
        alert.addButton(withTitle: "Detach & Quit")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .stop
        case .alertSecondButtonReturn: return .detach
        default: return nil
        }
    }
}
