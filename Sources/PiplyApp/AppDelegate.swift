import AppKit
import Darwin
import Foundation
import Network
import PiplyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var ownerLock: FileLock?
    private let ownerWriteLease = OwnerWriteLease()
    private var paths: ConfigPaths?
    private var supervisor: InstanceSupervisor?
    private var ownerContext: CLIContext?
    private var controlServer: ControlSocketServer?
    private var healthMonitor: HealthMonitor?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkSignature: String?
    private var viewModel: PiplyViewModel?
    private var menuBarController: MenuBarPanelController?
    private var workspaceController: WorkspaceWindowController?
    private let autoStartGroup = DispatchGroup()
    private var terminating = false
    private var isSystemPowerOff = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        registerWorkspaceObservers()
        do {
            let resolved = try ConfigPaths.resolve()
            try resolved.ensureDirectories()
            guard let lock = try FileLock.acquire(at: resolved.ownerLockURL, nonBlocking: true) else {
                NSApp.terminate(nil)
                return
            }
            self.ownerLock = lock
            self.paths = resolved

            let sup = InstanceSupervisor(paths: resolved, ownerTag: "app", writeLease: ownerWriteLease)
            try sup.reconcileOnStartup()
            self.supervisor = sup
            let ctx = CLIContext(paths: resolved, ownerTag: "app", supervisor: sup, writeLease: ownerWriteLease)
            self.ownerContext = ctx

            let vm = PiplyViewModel(paths: resolved, supervisor: sup, writeLease: ownerWriteLease)
            self.viewModel = vm
            sup.setRuntimeObserver { [weak vm] in
                Task { @MainActor in
                    vm?.scheduleCoalescedStaticRefresh()
                }
            }

            let server = try makeControlServer(paths: resolved, ownerContext: ctx, viewModel: vm)
            try server.start()
            self.controlServer = server

            startHealthAndNetworkMonitors(supervisor: sup, ownerContext: ctx)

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
            scheduleAutoStart(supervisor: sup)
        } catch {
            NSApp.terminate(nil)
        }
    }

    private func scheduleAutoStart(supervisor sup: InstanceSupervisor) {
        autoStartGroup.enter()
        let group = autoStartGroup
        DispatchQueue.global(qos: .utility).async {
            defer {
                malloc_zone_pressure_relief(nil, 0)
                group.leave()
            }
            autoreleasepool {
                sup.startAutoStartInstances()
            }
        }
    }

    private func registerWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(handleSystemPowerOff),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc private func handleSystemPowerOff(_ notification: Notification) {
        isSystemPowerOff = true
    }

    @objc private func handleSystemWake(_ notification: Notification) {
        healthMonitor?.triggerImmediateSweep(delaySec: 3.0)
    }

    private func startHealthAndNetworkMonitors(supervisor sup: InstanceSupervisor, ownerContext ctx: CLIContext) {
        let restartBlock: HealthMonitor.RestartRunner = { inst in
            let plugin = try? ctx.registry.loadPlugin(id: inst.pluginId)
            let timeout = plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
            _ = try sup.restart(instanceId: inst.id, timeoutSec: timeout) { state in
                Self.verifiedGracefulQuit(ctx: ctx, instance: inst, state: state)
            }
        }
        let monitor = HealthMonitor(supervisor: sup, instanceStore: ctx.instanceStore, restartRunner: restartBlock)
        monitor.start()
        self.healthMonitor = monitor

        let nwMonitor = NWPathMonitor()
        nwMonitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let online = path.status == .satisfied
            monitor?.setNetworkOnline(online)
            let ifaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let sig = "\(path.status)|\(ifaceNames)|\(path.isExpensive)|\(path.isConstrained)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.lastNetworkSignature
                self.lastNetworkSignature = sig
                if previous != nil && previous != sig && online {
                    self.healthMonitor?.triggerImmediateSweep(delaySec: 3.0)
                }
            }
        }
        nwMonitor.start(queue: DispatchQueue(label: "ai.hexly.piply.nwpath", qos: .utility))
        self.pathMonitor = nwMonitor
    }

    private func makeControlServer(
        paths: ConfigPaths,
        ownerContext: CLIContext,
        viewModel vm: PiplyViewModel
    ) throws -> ControlSocketServer {
        try ControlSocketServer(socketURL: paths.socketURL) { [weak vm] req in
            let res = autoreleasepool {
                CLIRouter.execute(
                    arguments: [req.command] + req.arguments,
                    environment: ProcessInfo.processInfo.environment,
                    isOwnerServer: true,
                    ownerContext: ownerContext
                )
            }
            if CLICommandClassifier.isMutatingRPC(command: req.command, arguments: req.arguments) {
                Task { @MainActor in
                    vm?.scheduleCoalescedStaticRefresh()
                }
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
        viewModel?.setAdmissionFrozen(true)
        menuBarController?.dismiss()
        workspaceController?.closeIfOpen()

        let resolvedPaths = paths
        let sup = supervisor
        let powerOff = isSystemPowerOff
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let currentPolicy = (try? resolvedPaths.map { try ConfigStore(paths: $0).load().quitPolicy }) ?? .stop
            let hasRunning = Self.countRunningInstances(paths: resolvedPaths, supervisor: sup) > 0
            Task { @MainActor [weak self] in
                guard let self else {
                    NSApp.reply(toApplicationShouldTerminate: true)
                    return
                }
                let chosenPolicy: QuitPolicy
                if currentPolicy == .ask && hasRunning && !powerOff {
                    guard let decision = self.promptQuitDecision() else {
                        self.controlServer?.setAdmissionFrozen(false)
                        self.viewModel?.setAdmissionFrozen(false)
                        self.terminating = false
                        NSApp.reply(toApplicationShouldTerminate: false)
                        return
                    }
                    chosenPolicy = decision
                } else {
                    chosenPolicy = currentPolicy == .ask ? .stop : currentPolicy
                }
                self.finishQuiescedShutdown(policy: chosenPolicy)
            }
        }
        return .terminateLater
    }

    private func finishQuiescedShutdown(policy: QuitPolicy) {
        healthMonitor?.stop()
        pathMonitor?.cancel()
        pathMonitor = nil
        let sup = supervisor
        let srv = controlServer
        let lock = ownerLock
        let ctx = ownerContext
        let vm = viewModel
        let group = autoStartGroup
        let lease = ownerWriteLease
        DispatchQueue.global(qos: .userInitiated).async {
            let ipcDrained = srv?.beginShutdownAndDrain(timeoutSec: 4.0) ?? true
            let autoDrained = group.wait(timeout: .now() + 4.0) == .success
            let uiDrained = vm?.drainPendingWork(timeoutSec: 4.0) ?? true
            // Revoke & drain owner commit barrier BEFORE sweep and owner.lock release (R4-P1-03).
            let leaseDrained = lease.revokeAndDrain(timeoutSec: 4.0)
            sup?.beginShutdown()
            let residuals = sup?.shutdownAll(policy: policy) { inst, state in
                Self.verifiedGracefulQuit(ctx: ctx, instance: inst, state: state)
            } ?? []
            if !ipcDrained || !autoDrained || !uiDrained || !leaseDrained {
                let msg = "ipc=\(ipcDrained) auto=\(autoDrained) ui=\(uiDrained) lease=\(leaseDrained)"
                NSLog("Piply shutdown drain incomplete: %@", msg)
            }
            for item in residuals {
                NSLog("Piply shutdown residual: %@", item)
            }
            // Only release owner.lock before exit when all active writers have drained (R5-P1-03).
            if leaseDrained {
                lock?.release()
            }
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
    }

    nonisolated private static func countRunningInstances(
        paths: ConfigPaths?,
        supervisor: InstanceSupervisor?
    ) -> Int {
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
            pinnedState: state,
            mutationContext: .gracefulQuitWhileStopping,
            bypassWriteLease: true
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
