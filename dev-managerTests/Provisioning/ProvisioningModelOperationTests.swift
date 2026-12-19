#if DEBUG
import Foundation
import Combine
import Testing
@testable import dev_manager

@MainActor
@Suite("Provisioning model operation state", .timeLimit(.minutes(1)))
struct ProvisioningModelOperationTests {
    @Test("reopening updates administrator eligibility without another tools inspection")
    func refreshAdminEligibilityOnReopen() async {
        let eligibility = AsyncGate<ProvisioningAdminEligibility>()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                adminEligibility: { await eligibility.wait() },
                all: { inspection() }
            )
        ))

        let first = Task { await model.refreshAdminEligibilityOnOpen() }
        await eligibility.waitUntilStarted()
        await eligibility.resolve(.notAdministrator)
        await first.value
        await model.checkAgain()
        #expect(model.supportedEnvironmentIssue?.contains("not an administrator") == true)
        #expect(model.messagePresentation == nil)
        #expect(!model.checks.isEmpty)

        let reopened = Task { await model.refreshAdminEligibilityOnOpen() }
        await eligibility.waitUntilStarted(2)
        #expect(!model.isSupportedEnvironment)
        await eligibility.resolve(.administrator)
        await reopened.value
        #expect(model.supportedEnvironmentIssue == nil)
        #expect(model.messagePresentation == nil)
    }

    @Test("full and targeted inspections have distinct derived operation state")
    func inspectionTransitions() async {
        let fullGate = AsyncGate<ProvisioningInspection>()
        let targetGate = AsyncGate<ProvisioningTargetedInspection>()
        let target = ProvisioningCheck.ID.homebrew
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullGate.wait() },
                target: { _ in await targetGate.wait() }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()

        let fullTask = Task { await model.checkAgain() }
        await fullGate.waitUntilStarted()
        guard case let .inspection(_, activeTarget) = model.operationState else {
            Issue.record("full inspection was not active")
            return
        }
        #expect(activeTarget == nil)
        #expect(model.isChecking)
        await fullGate.resolve(inspection())
        await fullTask.value
        #expect(model.operationState == nil)

        let targetTask = Task { await model.checkTool(target) }
        await targetGate.waitUntilStarted()
        guard case let .inspection(_, activeTarget) = model.operationState else {
            Issue.record("targeted inspection was not active")
            return
        }
        #expect(activeTarget == target)
        #expect(model.activeInspectionTargetID == target)
        await targetGate.resolve(targetedInspection(target))
        await targetTask.value
        #expect(model.operationState == nil)
    }

    @Test("GitHub CLI installation nests preflight and post-install inspection")
    func nestedGitHubCLIInstallation() async {
        let fullGate = AsyncGate<ProvisioningInspection>()
        let preflightGate = AsyncGate<ProvisioningTargetedInspection>()
        let installGate = AsyncGate<ProvisioningProcessResult>()
        let recorder = InstallationRecorderBox()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullGate.wait() },
                target: { _ in
                    // The test releases preflight and postflight separately.
                    await preflightGate.wait()
                }
            ),
            installers: .init(
                installGitHubCLI: { await installGate.wait() },
                recordInstallation: { label, result in recorder.record(label, result) }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        let fullTask = Task { await model.checkAgain() }
        await fullGate.waitUntilStarted()
        await fullGate.resolve(inspection(githubCLIState: .missing("gh missing")))
        await fullTask.value

        #expect(model.canInstallGitHubCLI)
        model.isShowingToolConsent = true
        #expect(model.isBusy && !model.canInstallGitHubCLI)
        let installTask = Task { await model.installTool(.githubCLI) }
        await preflightGate.waitUntilStarted()
        guard case let .tool(_, target, phase) = model.operationState else {
            Issue.record("GitHub CLI operation was not active")
            return
        }
        #expect(target == .githubCLI)
        #expect(!model.isShowingToolConsent)
        guard case .preflight = phase else {
            Issue.record("GitHub CLI operation did not enter preflight")
            return
        }
        await preflightGate.resolve(targetedInspection(.githubCLI, githubCLIState: .missing("gh still missing")))
        await installGate.waitUntilStarted()
        guard case let .tool(_, _, installPhase) = model.operationState else {
            Issue.record("GitHub CLI operation ended before installation")
            return
        }
        #expect(installPhase == .installing)
        await installGate.resolve(successfulProcess())
        await preflightGate.waitUntilStarted(2)
        guard case let .tool(_, _, postPhase) = model.operationState,
              case .reinspecting = postPhase else {
            Issue.record("GitHub CLI operation did not enter postflight")
            await preflightGate.resolve(targetedInspection(.githubCLI))
            await installTask.value
            return
        }
        await preflightGate.resolve(targetedInspection(.githubCLI, githubCLIState: .ready("gh ready")))
        await installTask.value
        #expect(model.operationState == nil)
        #expect(recorder.value == 1)
        #expect(model.installationLogURL == recorder.url)
    }

    @Test("cancelled full inspection retains ownership until drain")
    func cancelledFullInspectionRetainsOwnershipUntilDrain() async {
        let inspectionProbe = InspectionProbe<ProvisioningInspection>()
        await inspectionProbe.resolve(inspection(githubCLIState: .missing("initial gh missing")))
        let targetProbe = InspectionProbe<ProvisioningTargetedInspection>()
        let calls = CallCounter()
        let installCalls = CallCounter()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: {
                    switch await calls.next() {
                    case 0: return await inspectionProbe.wait()
                    default: return await inspectionProbe.wait()
                    }
                },
                target: { _ in await targetProbe.wait() }
            ),
            installers: .init(
                installGitHubCLI: {
                    _ = await installCalls.next()
                    return successfulProcess()
                }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        let checksBeforeCancellation = model.checks
        let contextBeforeCancellation = model.githubCLIContext
        let failureLogBeforeCancellation = model.installationFailureLogURL

        let cancelled = Task { await model.checkAgain() }
        await inspectionProbe.waitUntilStarted(2)
        let ownership = model.operationState
        cancelled.cancel()
        #expect(model.operationState == ownership)
        #expect(model.isBusy)

        // The old probe owns the model: neither a new check nor an eligible
        // install may reach its dependency while that probe is suspended.
        await model.checkAgain()
        await model.installTool(.githubCLI)
        #expect(await inspectionProbe.calls == 2)
        #expect(await targetProbe.calls == 0)
        #expect(await installCalls.value == 0)

        await inspectionProbe.resolve(inspection(githubCLIState: .ready("stale returned gh")))
        await cancelled.value
        #expect(model.operationState == nil)
        #expect(model.checks == checksBeforeCancellation)
        #expect(model.githubCLIContext == contextBeforeCancellation)
        #expect(model.messagePresentation == .progress("Inspecting installed tools…"))
        #expect(model.installationFailureLogURL == failureLogBeforeCancellation)

        let current = Task { await model.checkAgain() }
        await inspectionProbe.waitUntilStarted(3)
        await inspectionProbe.resolve(inspection(githubCLIState: .ready("current gh")))
        await current.value
        #expect(model.checks.first(where: { $0.id == .githubCLI })?.state == .ready("current gh"))
    }

    @Test("cancelled targeted inspection retains ownership until drain")
    func cancelledTargetedInspectionRetainsOwnershipUntilDrain() async {
        let fullProbe = InspectionProbe<ProvisioningInspection>()
        await fullProbe.resolve(inspection(githubCLIState: .missing("gh missing")))
        let targetProbe = InspectionProbe<ProvisioningTargetedInspection>()
        let target = ProvisioningCheck.ID.githubCLI
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullProbe.wait() },
                target: { _ in await targetProbe.wait() }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        let checksBeforeCancellation = model.checks

        let cancelled = Task { await model.checkTool(target) }
        await targetProbe.waitUntilStarted()
        let ownership = model.operationState
        cancelled.cancel()
        #expect(model.operationState == ownership)
        #expect(model.isBusy)

        await model.checkAgain()
        await model.checkTool(target)
        await model.installTool(target)
        #expect(await targetProbe.calls == 1)

        await targetProbe.resolve(targetedInspection(target, githubCLIState: .ready("stale returned gh")))
        await cancelled.value
        #expect(model.operationState == nil)
        #expect(model.checks == checksBeforeCancellation)
        #expect(model.messagePresentation == .progress("Checking GitHub CLI…"))

        let current = Task { await model.checkTool(target) }
        await targetProbe.waitUntilStarted(2)
        await targetProbe.resolve(targetedInspection(target, githubCLIState: .ready("current gh")))
        await current.value
        #expect(model.checks.first(where: { $0.id == target })?.state == .ready("current gh"))
    }

    @Test("cancelled installation keeps ownership until the installer returns")
    func cancelledInstallationKeepsBusyUntilDrain() async {
        let fullGate = AsyncGate<ProvisioningInspection>()
        let preflightGate = AsyncGate<ProvisioningTargetedInspection>()
        let installGate = AsyncGate<ProvisioningProcessResult>()
        let installCalls = CallCounter()
        let recorder = InstallationRecorderBox()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullGate.wait() },
                target: { _ in await preflightGate.wait() }
            ),
            installers: .init(
                installGitHubCLI: {
                    _ = await installCalls.next()
                    return await installGate.wait()
                },
                recordInstallation: { label, result in recorder.record(label, result) }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        let fullTask = Task { await model.checkAgain() }
        await fullGate.waitUntilStarted()
        await fullGate.resolve(inspection(githubCLIState: .missing("gh missing")))
        await fullTask.value

        let cancelled = Task { await model.installTool(.githubCLI) }
        await preflightGate.waitUntilStarted()
        await preflightGate.resolve(targetedInspection(.githubCLI, githubCLIState: .missing("gh still missing")))
        await installGate.waitUntilStarted()
        #expect(model.isInstallingGitHubCLI)
        cancelled.cancel()
        #expect(model.isBusy)
        #expect(model.isInstallingGitHubCLI)
        #expect(await installCalls.value == 1)

        // A second install is refused while the real installer is still suspended.
        await model.installTool(.githubCLI)
        #expect(await installCalls.value == 1)
        #expect(model.isBusy)

        await installGate.resolve(successfulProcess())
        await cancelled.value
        #expect(model.operationState == nil)
        #expect(!model.isBusy)
        #expect(recorder.value == 0)
        #expect(model.installationFailureLogURL == nil)
    }

    @Test("consent contributes to busy state and releasing it permits work")
    func consentBusyRelease() async {
        let gate = AsyncGate<ProvisioningInspection>()
        let model = ProvisioningModel(dependencies: ProvisioningModelDependencies(
            inspection: .init(all: { await gate.wait() })
        ))
        model.isShowingToolConsent = true
        #expect(model.isBusy)
        model.isShowingToolConsent = false
        let task = Task { await model.checkAgain() }
        await gate.waitUntilStarted()
        #expect(model.isChecking)
        await gate.resolve(inspection())
        await task.value
        #expect(!model.isBusy)
    }

    @Test("handoff completion leaves the check-needed flag distinct")
    func handoffWaitingFlag() async {
        let fullGate = AsyncGate<ProvisioningInspection>()
        let targetGate = AsyncGate<ProvisioningTargetedInspection>()
        let callbackBox = CallbackBox()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullGate.wait() },
                target: { _ in await targetGate.wait() }
            ),
            installers: .init(
                requestCommandLineTools: { completion in
                    Task { await callbackBox.set(completion) }
                }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        let fullTask = Task { await model.checkAgain() }
        await fullGate.waitUntilStarted()
        await fullGate.resolve(inspection(developerToolsState: .missing("developer tools missing")))
        await fullTask.value

        let requestTask = Task { await model.requestCommandLineTools() }
        await targetGate.waitUntilStarted()
        await targetGate.resolve(targetedInspection(.developerTools, developerToolsState: .missing("still missing")))
        await requestTask.value
        #expect(model.commandLineToolsRequestNeedsCheck)
        #expect(model.isBusy)
        await callbackBox.waitUntilSet()
        await callbackBox.call(index: 0, status: 0)
        for await state in model.$operationState.values where state == nil { break }
        #expect(!model.isBusy)
        #expect(model.commandLineToolsRequestNeedsCheck)

        let newerInspection = Task { await model.checkAgain() }
        await fullGate.waitUntilStarted(2)
        let currentMessage = model.messagePresentation
        let currentChecks = model.checks
        await callbackBox.call(index: 0, status: 1)
        await Task.yield()
        #expect(model.activeInspectionID != nil)
        #expect(model.messagePresentation == currentMessage)
        #expect(model.checks == currentChecks)
        #expect(model.installationFailureLogURL == nil)
        await fullGate.resolve(inspection())
        await newerInspection.value
    }

    @Test("cancelled Homebrew download stays busy until it returns and cannot open Installer")
    func cancelledHomebrewDownloadRetainsOwnership() async {
        let download = AsyncGate<URL>()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { inspection(homebrewState: .missing("Homebrew missing")) },
                target: { id in .init(checks: [.init(id: id, state: .missing("still missing"))]) }
            ),
            installers: .init(
                downloadHomebrew: { _ in await download.wait() },
                openHomebrewPackage: { _ in Issue.record("Opened a cancelled download"); return false }
            )
        ))
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        let task = Task { await model.installTool(.homebrew) }
        await download.waitUntilStarted()
        let owner = model.operationState
        task.cancel()
        await Task.yield()
        await model.checkAgain()
        #expect(model.operationState == owner)
        #expect(model.isBusy && model.isDownloadingHomebrew)

        await download.resolve(URL(fileURLWithPath: "/tmp/Homebrew.pkg"))
        await task.value
        #expect(!model.isBusy)
        #expect(model.messagePresentation == nil)
        let action = model.rowAction(for: .homebrew)
        #expect(action.label == "Check installation")
        #expect(action.reason?.contains("download was cancelled") == true)
    }

    @Test("Homebrew handoff requires a fresh check before reporting Ready")
    func homebrewHandoffNeedsRecheck() async {
        let package = URL(fileURLWithPath: "/tmp/Homebrew.pkg")
        let inspections = CallCounter()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { inspection(homebrewState: .missing("Homebrew missing")) },
                target: { id in
                    #expect(id == .homebrew)
                    let state: ProvisioningCheck.State = await inspections.next() == 0 ? .missing("still missing") : .ready("Homebrew verified")
                    return .init(checks: [.init(id: id, state: state)])
                }
            ),
            installers: .init(
                downloadHomebrew: { onDownloadReady in await onDownloadReady(); return package },
                openHomebrewPackage: { url in #expect(url == package); return true }
            )
        ))
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        #expect(model.canRequestHomebrew)
        model.isShowingToolConsent = true
        await model.installTool(.homebrew)
        #expect(!model.isBusy && model.homebrewHandoffNeedsCheck)
        #expect(!model.canRequestHomebrew)
        #expect(model.rowAction(for: .homebrew).label == "Check installation")
        await model.checkTool(.homebrew)
        #expect(!model.homebrewHandoffNeedsCheck)
        #expect(model.checks.first(where: { $0.id == .homebrew })?.state == .ready("Homebrew verified"))
    }

    @Test("cancelled preflight retains parent tool ownership and never installs")
    func cancelledPreflightRetainsParentOwnership() async {
        let fullProbe = InspectionProbe<ProvisioningInspection>()
        await fullProbe.resolve(inspection(githubCLIState: .missing("gh missing")))
        let preflightProbe = InspectionProbe<ProvisioningTargetedInspection>()
        let installCalls = CallCounter()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullProbe.wait() },
                target: { _ in await preflightProbe.wait() }
            ),
            installers: .init(
                installGitHubCLI: {
                    _ = await installCalls.next()
                    return successfulProcess()
                }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()

        let cancelled = Task { await model.installTool(.githubCLI) }
        await preflightProbe.waitUntilStarted()
        let ownership = model.operationState
        cancelled.cancel()
        #expect(model.operationState == ownership)
        #expect(model.isBusy)
        await model.installTool(.githubCLI)
        #expect(await installCalls.value == 0)

        await preflightProbe.resolve(targetedInspection(.githubCLI, githubCLIState: .missing("stale preflight")))
        await cancelled.value
        #expect(model.operationState == nil)
        #expect(await installCalls.value == 0)
    }

    @Test("cancelled postflight retains parent ownership and suppresses returned inspection")
    func cancelledPostflightRetainsParentOwnership() async {
        let fullProbe = InspectionProbe<ProvisioningInspection>()
        await fullProbe.resolve(inspection(githubCLIState: .missing("gh missing")))
        let targetProbe = InspectionProbe<ProvisioningTargetedInspection>()
        let installStarted = AsyncSignal()
        let recorder = InstallationRecorderBox()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullProbe.wait() },
                target: { _ in await targetProbe.wait() }
            ),
            installers: .init(
                installGitHubCLI: {
                    await installStarted.signal()
                    return successfulProcess()
                },
                recordInstallation: { label, result in recorder.record(label, result) }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        let installTask = Task { await model.installTool(.githubCLI) }
        await targetProbe.waitUntilStarted()
        await targetProbe.resolve(targetedInspection(.githubCLI, githubCLIState: .missing("preflight missing")))
        await installStarted.wait()
        await targetProbe.waitUntilStarted(2)
        let checksBeforeCancellation = model.checks
        let ownership = model.operationState
        installTask.cancel()
        #expect(model.operationState == ownership)
        #expect(model.isBusy)

        await targetProbe.resolve(targetedInspection(.githubCLI, githubCLIState: .ready("stale postflight")))
        await installTask.value
        #expect(model.operationState == nil)
        #expect(model.checks == checksBeforeCancellation)
        #expect(model.checks.first(where: { $0.id == .githubCLI })?.state == .missing("preflight missing"))
        #expect(model.githubCLIContext == nil)
        #expect(recorder.value == 1)

        let current = Task { await model.checkTool(.githubCLI) }
        await targetProbe.waitUntilStarted(3)
        await targetProbe.resolve(targetedInspection(.githubCLI, githubCLIState: .ready("current gh")))
        await current.value
        #expect(model.checks.first(where: { $0.id == .githubCLI })?.state == .ready("current gh"))
    }

    @Test("failed GitHub CLI installation always returns to idle")
    func failedInstallationFinishes() async {
        let fullGate = AsyncGate<ProvisioningInspection>()
        let targetGate = AsyncGate<ProvisioningTargetedInspection>()
        let installGate = AsyncGate<ProvisioningProcessResult>()
        let recorder = InstallationRecorderBox()
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .administrator },
                all: { await fullGate.wait() },
                target: { _ in await targetGate.wait() }
            ),
            installers: .init(
                installGitHubCLI: { await installGate.wait() },
                recordInstallation: { label, result in recorder.record(label, result) }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies)
        await model.refreshAdminEligibilityOnOpen()
        let fullTask = Task { await model.checkAgain() }
        await fullGate.waitUntilStarted()
        await fullGate.resolve(inspection(githubCLIState: .missing("gh missing")))
        await fullTask.value
        let installTask = Task { await model.installTool(.githubCLI) }
        await targetGate.waitUntilStarted()
        await targetGate.resolve(targetedInspection(.githubCLI, githubCLIState: .missing("still missing")))
        await installGate.waitUntilStarted()
        await installGate.resolve(failedProcess())
        await targetGate.waitUntilStarted(2)
        await targetGate.resolve(targetedInspection(.githubCLI, githubCLIState: .missing("still missing")))
        await installTask.value
        #expect(model.operationState == nil)
        #expect(model.messagePresentation?.isError == true)
        #expect(recorder.value == 1)
        #expect(model.installationFailureLogURL == recorder.url)
    }
}

private actor CallCounter {
    private var count = 0

    func next() -> Int {
        defer { count += 1 }
        return count
    }

    var value: Int { count }
}

private final class InstallationRecorderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var countStorage = 0
    let url = URL(fileURLWithPath: "/tmp/dev-manager-provisioning-test.log")

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return countStorage
    }

    func record(_ label: String, _ result: ProvisioningProcessResult) -> ProvisioningInstallationLog.AppendResult {
        lock.lock()
        countStorage += 1
        lock.unlock()
        return .wrote(url)
    }
}

private actor CallbackBox {
    private var callbacks: [(@Sendable (Int32) -> Void)] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilSet() async {
        if !callbacks.isEmpty { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func set(_ callback: @escaping @Sendable (Int32) -> Void) {
        callbacks.append(callback)
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
    }

    func call(index: Int, status: Int32) {
        guard callbacks.indices.contains(index) else { return }
        callbacks[index](status)
    }
}

private actor AsyncSignal {
    private var signaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func signal() {
        signaled = true
        let waiting = continuations
        continuations.removeAll()
        waiting.forEach { $0.resume() }
    }
}

private actor AsyncGate<Value: Sendable> {
    private var continuations: [CheckedContinuation<Value, Never>] = []
    private var pending: [Value] = []
    private var startedCount = 0
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func waitUntilStarted(_ expected: Int = 1) async {
        guard startedCount < expected else { return }
        await withCheckedContinuation { startWaiters.append((expected, $0)) }
    }

    func wait() async -> Value {
        startedCount += 1
        let ready = startWaiters.filter { $0.0 <= startedCount }
        startWaiters.removeAll { $0.0 <= startedCount }
        ready.forEach { $0.1.resume() }
        if !pending.isEmpty { return pending.removeFirst() }
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func resolve(_ value: Value) {
        if !continuations.isEmpty {
            continuations.removeFirst().resume(returning: value)
        } else {
            pending.append(value)
        }
    }
}

/// A deterministic, cancellation-agnostic dependency probe. It signals entry
/// before suspending, so tests never use a yield as a proxy for operation state.
private actor InspectionProbe<Value: Sendable> {
    private var continuations: [CheckedContinuation<Value, Never>] = []
    private var pending: [Value] = []
    private var startedCount = 0
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    var calls: Int { startedCount }

    func wait() async -> Value {
        startedCount += 1
        let ready = startWaiters.filter { $0.0 <= startedCount }
        startWaiters.removeAll { $0.0 <= startedCount }
        ready.forEach { $0.1.resume() }
        if !pending.isEmpty { return pending.removeFirst() }
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func waitUntilStarted(_ expected: Int = 1) async {
        guard startedCount < expected else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((expected, continuation))
        }
    }

    func resolve(_ value: Value) {
        if !continuations.isEmpty {
            continuations.removeFirst().resume(returning: value)
        } else {
            pending.append(value)
        }
    }
}

private func inspection(
    developerToolsState: ProvisioningCheck.State = .ready("developer tools"),
    homebrewState: ProvisioningCheck.State = .ready("Homebrew"),
    githubCLIState: ProvisioningCheck.State = .ready("GitHub CLI")
) -> ProvisioningInspection {
    ProvisioningInspection(
        developerTools: ProvisioningCheck(id: .developerTools, state: developerToolsState),
        developerToolsExecutableURL: nil,
        homebrew: ProvisioningCheck(id: .homebrew, state: homebrewState),
        githubCLI: ProvisioningCheck(id: .githubCLI, state: githubCLIState),
        githubCLIContext: gitHubCLIContext(for: githubCLIState)
    )
}

private func targetedInspection(
    _ target: ProvisioningCheck.ID,
    developerToolsState: ProvisioningCheck.State = .ready("developer tools"),
    githubCLIState: ProvisioningCheck.State = .ready("GitHub CLI")
) -> ProvisioningTargetedInspection {
    let check: ProvisioningCheck
    switch target {
    case .developerTools: check = .init(id: target, state: developerToolsState)
    case .homebrew: check = .init(id: target, state: .ready(target.title))
    case .githubCLI: check = .init(id: target, state: githubCLIState)
    case .githubDesktop: check = .init(id: target, state: .checking)

    }
    return ProvisioningTargetedInspection(
        checks: [check],
        githubCLI: target == .githubCLI ? check : nil,
        githubCLIContext: target == .githubCLI ? gitHubCLIContext(for: githubCLIState) : nil
    )
}

private func gitHubCLIContext(for state: ProvisioningCheck.State) -> ProvisioningGitHubCLIContext? {
    guard case let .ready(label) = state else { return nil }
    return .init(executableURL: URL(fileURLWithPath: "/tmp/gh"), version: label)
}

private func successfulProcess() -> ProvisioningProcessResult {
    ProvisioningProcessResult(succeeded: true, stdout: "", stderr: "", terminationStatus: 0, timedOut: false)
}

private func failedProcess() -> ProvisioningProcessResult {
    ProvisioningProcessResult(succeeded: false, stdout: "", stderr: "failed", terminationStatus: 1, timedOut: false)
}
#endif
