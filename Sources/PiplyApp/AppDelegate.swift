import AppKit
import Foundation
import PiplyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var ownerLock: FileLock?
    private var paths: ConfigPaths?
    private var supervisor: InstanceSupervisor?
    private var ownerContext: CLIContext?
    private var controlServer: ControlSocketServer?
    private var viewModel: PiplyViewModel?
    private var menuBarController: MenuBarPanelController?
    private var workspaceController: WorkspaceWindowController?
    private var terminating = false
    private var isSystemPowerOff = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemPowerOff),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )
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
            let ctx = CLIContext(paths: resolved, ownerTag: "app", supervisor: sup)
            self.ownerContext = ctx

            let vm = PiplyViewModel(paths: resolved, supervisor: sup)
            self.viewModel = vm
            sup.setRuntimeObserver { [weak vm] in
                Task { @MainActor in
                    vm?.scheduleCoalescedStaticRefresh()
                }
            }

            let server = try makeControlServer(paths: resolved, ownerContext: ctx, viewModel: vm)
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

            DispatchQueue.global(qos: .utility).async {
                sup.startAutoStartInstances()
            }
        } catch {
            NSApp.terminate(nil)
        }
    }

    @objc private func handleSystemPowerOff(_ notification: Notification) {
        isSystemPowerOff = true
    }

    private func makeControlServer(
        paths: ConfigPaths,
        ownerContext: CLIContext,
        viewModel vm: PiplyViewModel
    ) throws -> ControlSocketServer {
        try ControlSocketServer(socketURL: paths.socketURL) { [weak vm] req in
            let res = CLIRouter.execute(
                arguments: [req.command] + req.arguments,
                environment: ProcessInfo.processInfo.environment,
                isOwnerServer: true,
                ownerContext: ownerContext
            )
            Task { @MainActor in
                vm?.scheduleCoalescedStaticRefresh()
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
                        vm.requestOpenAddEditor()
                        self.workspaceController?.show(tab: .instances)
                    },
                    onOpenLogs: { instanceId in
                        self.menuBarController?.dismiss()
                        vm.requestOpenLogs(for: instanceId)
                        self.workspaceController?.show(tab: .instances)
                    },
                    onRequestExternalConfirm: {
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
        guard !terminating else { return .terminateLater }
        terminating = true
        controlServer?.setAdmissionFrozen(true)
        menuBarController?.dismiss()
        workspaceController?.closeIfOpen()

        let currentPolicy = (try? paths.map { try ConfigStore(paths: $0).load().quitPolicy }) ?? .stop
        let hasRunning = freshRunningCount() > 0
        let chosenPolicy: QuitPolicy
        if currentPolicy == .ask && hasRunning && !isSystemPowerOff {
            guard let decision = promptQuitDecision() else {
                controlServer?.setAdmissionFrozen(false)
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
        let ctx = ownerContext
        DispatchQueue.global(qos: .userInitiated).async {
            // Drain all accepted IPC workers BEFORE shutting down supervised instances (P1-08).
            _ = srv?.beginShutdownAndDrain(timeoutSec: 4.0)
            sup?.shutdownAll(policy: chosenPolicy) { inst, state in
                Self.verifiedGracefulQuit(ctx: ctx, instance: inst, state: state)
            }
            lock?.release()
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    private func freshRunningCount() -> Int {
        guard let sup = supervisor, let paths else { return 0 }
        let defs = (try? InstanceStore(paths: paths).list()) ?? []
        return defs.filter { sup.snapshot(instance: $0).observedState == .running }.count
    }

    nonisolated private static func verifiedGracefulQuit(
        ctx: CLIContext?,
        instance: InstanceDefinition,
        state: RuntimePidState
    ) -> Bool {
        guard let ctx,
              let plugin = try? ctx.registry.loadPlugin(id: instance.pluginId),
              let opId = plugin.manifest.runtime.gracefulShutdown?.preferOperation,
              let ident = state.identity else {
            return false
        }
        let res = try? ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: instance,
            operationId: opId,
            policy: .explicitMutation,
            expectedIdentity: ident,
            pinnedState: state
        )
        return res?.outcome == .applied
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
