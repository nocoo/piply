import Foundation
import PiplyCore

@MainActor
extension PiplyViewModel {
    func requestExitSwitch(
        instanceId: String,
        exitName: String,
        onNeedsConfirmation: (@MainActor () -> Void)? = nil
    ) {
        let store = instanceStore
        let reg = registry
        let sup = supervisor
        let engine = capabilityEngine
        let epoch = visibilityEpoch
        busyInstanceIds.insert(instanceId)
        runOnWorkQueue(
            epoch: epoch,
            onCancel: { [weak self] in
                Task { @MainActor in self?.busyInstanceIds.remove(instanceId) }
            },
            work: { [weak self] in
                do {
                    guard let inst = try store.get(id: instanceId) else {
                        Task { @MainActor in self?.busyInstanceIds.remove(instanceId) }
                        return
                    }
                    let plugin = try reg.loadPlugin(id: inst.pluginId)
                    let pinned = try sup.readPidState(instanceId: instanceId)
                    let plan = try engine.planExitSwitch(
                        plugin: plugin,
                        instance: inst,
                        exitName: exitName,
                        pinnedState: pinned
                    )
                    Task { @MainActor in
                        guard let self else { return }
                        self.busyInstanceIds.remove(instanceId)
                        guard self.isUIVisible, self.visibilityEpoch == epoch else { return }
                        if plan.requiresExternalPersistenceConfirmation {
                            self.pendingExitSwitchPlan = plan
                            onNeedsConfirmation?()
                        } else {
                            self.executeConfirmedExitSwitch(plan: plan, confirmedExternalWrite: false)
                        }
                    }
                } catch {
                    Task { @MainActor in
                        self?.busyInstanceIds.remove(instanceId)
                        guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                        self.errorNotice = "\(error)"
                    }
                }
            }
        )
    }

    func executeConfirmedExitSwitch(plan: ExitSwitchPlan, confirmedExternalWrite: Bool) {
        pendingExitSwitchPlan = nil
        let store = instanceStore
        let reg = registry
        let sup = supervisor
        let insp = inspector
        let engine = capabilityEngine
        let lockURL = paths.instanceLockURL(for: plan.instanceId)
        busyInstanceIds.insert(plan.instanceId)
        runOnWorkQueue { [weak self] in
            let result: Result<CapabilityInvocationResult, Error>
            do {
                guard let inst = try store.get(id: plan.instanceId) else {
                    throw PiplyError(code: .notFound, message: "Instance '\(plan.instanceId)' not found.")
                }
                let plugin = try reg.loadPlugin(id: inst.pluginId)
                let pinned = try sup.readPidState(instanceId: plan.instanceId)
                let ident = Self.liveVerifiedIdentity(sup: sup, insp: insp, id: plan.instanceId)
                let mutCtx = MutationExecutionContext(
                    expectedIdentity: ident,
                    pinnedState: pinned,
                    instanceLockURL: lockURL
                ) { try sup.readPidState(instanceId: plan.instanceId) }
                let res = try engine.executeExitSwitch(
                    plan: plan,
                    plugin: plugin,
                    instance: inst,
                    confirmedExternalWrite: confirmedExternalWrite,
                    context: mutCtx
                )
                result = .success(res)
            } catch {
                result = .failure(error)
            }
            Task { @MainActor in
                guard let self else { return }
                self.busyInstanceIds.remove(plan.instanceId)
                self.applySwitchOutcome(plan: plan, result: result)
            }
        }
    }

    func loadFlows(instanceId: String) {
        guard let inst = snapshots.first(where: { $0.instance.id == instanceId })?.instance,
              let plugin = plugins.first(where: { $0.manifest.id == inst.pluginId }) else { return }
        let engine = capabilityEngine
        let sup = supervisor
        let epoch = visibilityEpoch
        runOnTelemetryQueue(epoch: epoch) { [weak self] in
            let pinned = try? sup.readPidState(instanceId: instanceId)
            do {
                let res = try engine.invoke(
                    plugin: plugin,
                    instance: inst,
                    operationId: "flows.list",
                    policy: .passiveOnly,
                    pinnedState: pinned
                )
                Task { @MainActor in
                    guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                    let badDrift = res.drifts.contains {
                        $0.kind == .invalidPayload || $0.kind == .typeMismatch
                            || $0.kind == .missingRequired || $0.kind == .nullValue
                    }
                    if res.outcome == .unsupported {
                        self.flowsByInstance[instanceId] = []
                        self.flowsErrorByInstance[instanceId] = "Flow tracking is disabled on this endpoint."
                    } else if res.outcome == .rejected || badDrift {
                        let code = res.statusCode ?? 0
                        self.flowsErrorByInstance[instanceId] = "Invalid or malformed flow list (HTTP \(code))."
                    } else if let flows = res.projected["flows"]?.array(at: []) {
                        self.flowsErrorByInstance[instanceId] = nil
                        self.flowsByInstance[instanceId] = flows
                    } else {
                        self.flowsErrorByInstance[instanceId] = "Endpoint omitted required flow list."
                    }
                }
            } catch {
                Task { @MainActor in
                    guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                    self.flowsErrorByInstance[instanceId] = "\(error)"
                }
            }
        }
    }

    func requestFlowCut(instanceId: String, pattern: String) {
        let store = instanceStore
        let reg = registry
        let sup = supervisor
        let engine = capabilityEngine
        let epoch = visibilityEpoch
        runOnWorkQueue(epoch: epoch) { [weak self] in
            do {
                guard let inst = try store.get(id: instanceId) else { return }
                let plugin = try reg.loadPlugin(id: inst.pluginId)
                let pinned = try sup.readPidState(instanceId: instanceId)
                let plan = try engine.planFlowCut(
                    plugin: plugin,
                    instance: inst,
                    pattern: pattern,
                    pinnedState: pinned
                )
                Task { @MainActor in
                    guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                    self.pendingFlowCutPlan = plan
                }
            } catch {
                Task { @MainActor in
                    guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                    self.errorNotice = "\(error)"
                }
            }
        }
    }

    func executeConfirmedFlowCut(plan: FlowCutPlan) {
        pendingFlowCutPlan = nil
        let store = instanceStore
        let reg = registry
        let sup = supervisor
        let insp = inspector
        let engine = capabilityEngine
        let lockURL = paths.instanceLockURL(for: plan.instanceId)
        busyInstanceIds.insert(plan.instanceId)
        runOnWorkQueue { [weak self] in
            let result: Result<CapabilityInvocationResult, Error>
            do {
                guard let inst = try store.get(id: plan.instanceId) else {
                    throw PiplyError(code: .notFound, message: "Instance '\(plan.instanceId)' not found.")
                }
                let plugin = try reg.loadPlugin(id: inst.pluginId)
                let pinned = try sup.readPidState(instanceId: plan.instanceId)
                let ident = Self.liveVerifiedIdentity(sup: sup, insp: insp, id: plan.instanceId)
                let mutCtx = MutationExecutionContext(
                    expectedIdentity: ident,
                    pinnedState: pinned,
                    instanceLockURL: lockURL
                ) { try sup.readPidState(instanceId: plan.instanceId) }
                let res = try engine.executeFlowCut(
                    plan: plan,
                    plugin: plugin,
                    instance: inst,
                    confirmedGroupCut: true,
                    context: mutCtx
                )
                result = .success(res)
            } catch {
                result = .failure(error)
            }
            Task { @MainActor in
                guard let self else { return }
                self.busyInstanceIds.remove(plan.instanceId)
                self.applyFlowCutOutcome(plan: plan, result: result)
            }
        }
    }

    func runPluginDoctor(pluginId: String) {
        guard let plugin = plugins.first(where: { $0.manifest.id == pluginId }),
              let inst = snapshots.first(where: { $0.instance.pluginId == pluginId })?.instance else {
            errorNotice = "Configure at least one instance for '\(pluginId)' before running doctor."
            return
        }
        let engine = capabilityEngine
        let sup = supervisor
        let epoch = visibilityEpoch
        let gate = workerGate
        runOnTelemetryQueue(epoch: epoch) { [weak self] in
            let pinned = try? sup.readPidState(instanceId: inst.id)
            let rep = engine.runPassiveDoctor(
                plugin: plugin,
                instance: inst,
                pinnedState: pinned,
                budgetSec: 9.0
            ) { !gate.isValid(epoch: epoch) }
            Task { @MainActor in
                guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                self.pluginDoctorByPlugin[pluginId] = rep
            }
        }
    }

    func trustPlugin(pluginId: String) {
        let reg = registry
        runAsyncBatchAction(okMessage: "Trusted plugin \(pluginId)") { _, _, _, _ in
            let plugin = try reg.loadPlugin(id: pluginId)
            let exe = try reg.resolveExecutable(for: plugin)
            try reg.trustUserPlugin(id: pluginId, resolvedExecutable: exe)
        }
    }

    func updateConfig(_ mutate: @escaping @Sendable (inout PiplyConfig) -> Void) {
        let store = configStore
        runAsyncBatchAction(okMessage: "Saved settings") { _, _, _, _ in
            _ = try store.modify { cfg in
                mutate(&cfg)
            }
        }
    }

    func toggleLoginItem(_ enabled: Bool) {
        switch LoginItemService.shared.apply(enabled: enabled) {
        case let .success(status):
            loginStatus = status
            updateConfig { $0.launchAtLogin = enabled }
        case let .failure(err):
            errorNotice = err.message
        }
    }

    func installCLISymlink() {
        switch LoginItemService.installCLISymlink() {
        case let .success(path):
            statusNotice = "Linked CLI at \(path)"
            cliSymlinkState = LoginItemService.installedCLISymlinkState()
        case let .failure(err):
            errorNotice = err.message
        }
    }
}

private extension PiplyViewModel {
    func applyFlowCutOutcome(plan: FlowCutPlan, result: Result<CapabilityInvocationResult, Error>) {
        switch result {
        case let .success(res):
            if res.outcome == .applied {
                let badDrift = res.drifts.contains { $0.kind == .missingRequired || $0.kind == .invalidPayload }
                if let closed = res.projected["closed"]?.int(at: []), !badDrift {
                    statusNotice = "Closed \(closed) flow(s) matching '\(plan.pattern)'"
                    errorNotice = nil
                } else {
                    errorNotice = "Flow cut applied for '\(plan.pattern)', "
                        + "but endpoint omitted closed count (indeterminate)."
                }
            } else {
                let code = res.statusCode ?? 0
                errorNotice = "Flow cut failed: \(res.outcome.rawValue) (HTTP \(code))"
            }
            loadFlows(instanceId: plan.instanceId)
        case let .failure(err):
            errorNotice = "\(err)"
        }
    }

    func applySwitchOutcome(plan: ExitSwitchPlan, result: Result<CapabilityInvocationResult, Error>) {
        switch result {
        case let .success(res):
            if res.outcome == .pendingRestart {
                statusNotice = "Queued switch \(plan.instanceId) -> \(plan.exitName) (restart required)"
                errorNotice = nil
            } else if res.outcome == .applied {
                if res.drifts.contains(where: { $0.kind == .reconcileMismatch }) {
                    errorNotice = "Switch applied, but reconciled active exit did not match '\(plan.exitName)'."
                } else {
                    statusNotice = "Switched \(plan.instanceId) -> \(plan.exitName)"
                    errorNotice = nil
                }
            } else {
                let code = res.statusCode ?? 0
                errorNotice = "Switch \(plan.exitName) failed: \(res.outcome.rawValue) (HTTP \(code))"
            }
            refreshPassiveTelemetry()
        case let .failure(err):
            errorNotice = "\(err)"
        }
    }
}
