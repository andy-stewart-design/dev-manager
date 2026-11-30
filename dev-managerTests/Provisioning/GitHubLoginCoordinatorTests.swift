import Foundation
import Darwin
import Combine
import Testing
@testable import dev_manager

@MainActor
@Suite("GitHub login coordinator lifecycle", .timeLimit(.minutes(1)))
struct GitHubLoginCoordinatorTests {
    private let context = ProvisioningGitHubCLIContext(executableURL: URL(fileURLWithPath: "/tmp/gh"), version: "2.103.0")
    private let host = try! GitHubHostname("github.com")
    private let result = GitHubAuthOperationResult(completion: .cancelled, warnedAboutPlaintextStorage: false)

    private func idle(_ owner: GitHubLoginCoordinator) async {
        for await busy in owner.$isBusy.values where !busy { return }
    }

    @Test func reentrantPublishers() async {
        let owner = GitHubLoginCoordinator()
        let counts = LifecycleCounts()
        let result = result
        func start() -> UUID? {
            owner.tryStart(context: context, host: host, inspect: { _, host in
                await counts.inspect()
                return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
            }, run: { _, _, _ in result }, update: { _, _ in })
        }
        var acquiredOnRelease: UUID?
        var replaceOnRelease = true
        let termination = owner.$isTerminating.dropFirst().sink { terminating in
            if terminating {
                #expect(start() == nil)
                #expect(owner.startRead(operation: { 1 }, update: { _ in }) == nil)
                owner.beginTermination()
            }
        }
        let busy = owner.$isBusy.dropFirst().sink { busy in
            if busy {
                #expect(start() == nil)
                owner.beginTermination()
            } else if replaceOnRelease && !owner.terminating {
                replaceOnRelease = false
                acquiredOnRelease = start()
            }
        }
        #expect(start() != nil)
        #expect(owner.isBusy && owner.isTerminating)
        await owner.cancelAndWait()
        #expect(await counts.inspections == 0)
        busy.cancel()
        owner.resume()
        let release = owner.$isBusy.dropFirst().sink { busy in
            if !busy && replaceOnRelease {
                replaceOnRelease = false
                acquiredOnRelease = start()
            }
        }
        #expect(start() != nil)
        await counts.waitForInspections(4)
        await idle(owner)
        #expect(await counts.inspections == 4)
        #expect(acquiredOnRelease != nil && !owner.isBusy)
        release.cancel()
        termination.cancel()
    }

    @Test(arguments: [false, true]) func cleanupFailurePreventsQuit(background: Bool) async {
        let owner = GitHubLoginCoordinator()
        let counts = LifecycleCounts()
        let failed = GitHubAuthOperationResult(completion: .cleanupUnconfirmed, warnedAboutPlaintextStorage: false)
        if background {
            let read = LifecycleGate<GitHubAuthSummary>()
            _ = owner.startRead(operation: { await read.wait() }, cleanupFailed: { $0 == .cleanupUnconfirmed }, update: { _ in
                Issue.record("Cancelled read should not update the UI")
            })
            await read.started()
            let quit = Task { await prepareForApplicationTermination(loginCoordinator: owner) { true } }
            await read.cancelled()
            await read.release(.cleanupUnconfirmed)
            #expect(!(await quit.value))
        } else {
            _ = owner.tryStart(context: context, host: host, inspect: { _, host in
                await counts.inspect()
                return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
            }, run: { _, _, _ in failed }, update: { _, _ in })
            await idle(owner)
            #expect(await counts.inspections == 1)
        }
        #expect(owner.cleanupUnconfirmed && owner.rejectionMessage == GitHubLoginCoordinator.cleanupMessage)
        #expect(!(await prepareForApplicationTermination(loginCoordinator: owner) { true }))
        #expect(!owner.isTerminating)
        #expect(owner.tryStart(context: context, host: host, inspect: { _, host in
            .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
        }, run: { _, _, _ in failed }, update: { _, _ in }) == nil)
    }

    @Test func quitCancelsDefaultStatusReconciliation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("gh")
        let marker = directory.appendingPathComponent("pids")
        let sentinel = directory.appendingPathComponent("preflight")
        try """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
            echo 'gh version 2.89.0'
            exit 0
        fi
        if [ ! -f "$PREFLIGHT" ]; then
            /usr/bin/touch "$PREFLIGHT"
            printf '%s\\n' '{"hosts":{}}'
            exit 0
        fi
        /bin/sleep 60 &
        child=$!
        trap 'wait "$child"; exit 0' TERM
        printf '%s %s\\n' "$$" "$!" > "$PIDS"
        wait
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let owner = GitHubLoginCoordinator()
        let result = result
        let cli = ProvisioningGitHubCLIContext(executableURL: script, version: "2.89.0")
        #expect(owner.tryStart(context: cli, host: host, inspect: { cli, host in
            await GitHubAuthService.status(using: cli, hostname: host, environment: ["PIDS": marker.path, "PREFLIGHT": sentinel.path])
        }, run: { _, _, _ in result }, update: { _, _ in }) != nil)
        var pids: [Int32] = []
        for _ in 0..<200 {
            pids = (try? String(contentsOf: marker, encoding: .utf8))?.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) } ?? []
            if pids.count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let live = pids.count == 2 && pids.allSatisfy { kill($0, 0) == 0 }
        // Always attempt cleanup, even if the readiness assertion fails.
        let quitStarted = ContinuousClock.now
        #expect(await prepareForApplicationTermination(loginCoordinator: owner) { true })
        let quitDuration = quitStarted.duration(to: .now)
        try #require(live)
        #expect(quitDuration < .seconds(6))
        #expect(pids.allSatisfy { kill($0, 0) != 0 })
        #expect(!ProcessLauncher.isGroupAlive(pids[0]))
    }

    @Test("lease is acquired before preflight and held through cancelled cleanup")
    func sharedLease() async {
        let owner = GitHubLoginCoordinator()
        let preflight = LifecycleGate<GitHubAuthStatus>()
        let process = LifecycleGate<GitHubAuthOperationResult>()
        let counts = LifecycleCounts()
        let inspect: @Sendable (ProvisioningGitHubCLIContext, String) async -> GitHubAuthStatus = { _, _ in
            await counts.inspect()
            return await preflight.wait()
        }
        let run: @Sendable (ProvisioningGitHubCLIContext, GitHubHostname, @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) async -> GitHubAuthOperationResult = { _, _, _ in
            await counts.run()
            return await process.wait()
        }
        let id = owner.tryStart(context: context, host: host, inspect: inspect, run: run, update: { _, _ in })!
        #expect(owner.tryStart(context: context, host: host, inspect: inspect, run: run, update: { _, _ in }) == nil)
        await preflight.started()
        #expect(await counts.inspections == 1)
        await preflight.release(.init(host: host.value, outcome: .notSignedIn, environmentCredential: nil))
        await process.started()
        owner.cancelForOwnerToken(id)
        await process.cancelled()
        #expect(owner.isBusy)
        #expect(owner.tryStart(context: context, host: host, inspect: inspect, run: run, update: { _, _ in }) == nil)
        await process.release(result)
        await idle(owner)
        #expect(await counts.inspections == 2) // dismissal still reconciles
        #expect(await counts.runs == 1)
        let next = owner.tryStart(context: context, host: host, inspect: inspect, run: run, update: { _, _ in })
        #expect(next != nil)
        await idle(owner)
    }

    @Test("termination during run waits for cleanup and skips reconciliation")
    func terminateRun() async {
        let result = result
        let owner = GitHubLoginCoordinator()
        let process = LifecycleGate<GitHubAuthOperationResult>()
        let counts = LifecycleCounts()
        _ = owner.tryStart(context: context, host: host, inspect: { _, host in
            await counts.inspect()
            return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
        }, run: { _, _, _ in await process.wait() }, update: { _, _ in })
        await process.started()
        let finished = CompletionFlag()
        let termination = Task { await owner.cancelAndWait(); finished.value = true }
        await process.cancelled()
        #expect(owner.isTerminating && owner.isBusy && !finished.value)
        #expect(owner.tryStart(context: context, host: host, inspect: { _, host in
            .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
        }, run: { _, _, _ in result }, update: { _, _ in }) == nil)
        await process.release(result)
        await termination.value
        #expect(!owner.isBusy && finished.value)
        #expect(await counts.inspections == 1)
    }

    @Test("quit cancels retained reconciliation and waits for local cleanup")
    func quitDuringReconciliation() async {
        let owner = GitHubLoginCoordinator()
        let process = LifecycleGate<GitHubAuthOperationResult>()
        let post = LifecycleGate<GitHubAuthStatus>()
        let counts = LifecycleCounts()
        let id = owner.tryStart(context: context, host: host, inspect: { _, host in
            let n = await counts.inspect()
            if n == 2 { return await post.wait() }
            return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
        }, run: { _, _, _ in await process.wait() }, update: { _, _ in })!
        await process.started()
        owner.cancelForOwnerToken(id)
        await process.release(result)
        await post.started()
        let finished = CompletionFlag()
        let termination = Task {
            let succeeded = await prepareForApplicationTermination(loginCoordinator: owner) { true }
            #expect(succeeded)
            finished.value = true
        }
        await post.cancelled()
        #expect(owner.isBusy && !finished.value)
        await post.release(.init(host: host.value, outcome: .notSignedIn, environmentCredential: nil))
        await termination.value
        #expect(!owner.isBusy && finished.value)
        #expect(await counts.inspections == 2)
    }

    @Test("failed project stop still waits for auth and permits retry")
    func failedStopResumes() async {
        let result = result
        let owner = GitHubLoginCoordinator()
        let preflight = LifecycleGate<GitHubAuthStatus>()
        _ = owner.tryStart(context: context, host: host, inspect: { _, _ in await preflight.wait() }, run: { _, _, _ in result }, update: { _, _ in })
        await preflight.started()
        let stopped = CompletionFlag()
        let finished = CompletionFlag()
        let termination = Task {
            let succeeded = await prepareForApplicationTermination(loginCoordinator: owner) { stopped.value = true; return false }
            #expect(!succeeded)
            finished.value = true
        }
        await preflight.cancelled()
        #expect(stopped.value && !finished.value && owner.isBusy && owner.isTerminating)
        await preflight.release(.init(host: host.value, outcome: .notSignedIn, environmentCredential: nil))
        await termination.value
        #expect(finished.value && !owner.isTerminating && !owner.isBusy)
        #expect(owner.tryStart(context: context, host: host, inspect: { _, host in
            .init(host: host, outcome: .authenticated(login: "existing", source: .stored), environmentCredential: nil)
        }, run: { _, _, _ in result }, update: { _, _ in }) != nil)
        await idle(owner)
    }

    @Test("quit drains concurrent background reads before declining termination")
    func quitBackgroundReads() async {
        let owner = GitHubLoginCoordinator()
        let first = LifecycleGate<Int>()
        let second = LifecycleGate<Int>()
        #expect(owner.startRead(operation: { await first.wait() }, update: { _ in }) != nil)
        #expect(owner.startRead(operation: { await second.wait() }, update: { _ in }) != nil)
        await first.started()
        await second.started()
        #expect(!owner.isBusy)
        let finished = CompletionFlag()
        let termination = Task {
            #expect(!(await prepareForApplicationTermination(loginCoordinator: owner) { false }))
            finished.value = true
        }
        await first.cancelled()
        await second.cancelled()
        #expect(!finished.value && owner.isTerminating)
        #expect(owner.startRead(operation: { 1 }, update: { _ in }) == nil)
        await first.release(1)
        #expect(!finished.value)
        await second.release(2)
        await termination.value
        #expect(finished.value && !owner.isTerminating)
        let next = owner.startRead(operation: { 3 }, update: { _ in })
        #expect(next != nil)
        await next?.value
    }

    @Test("models share login ownership beyond the initiating model lifetime")
    func sharedModelsSurviveInitiatorDeallocation() async {
        let owner = GitHubLoginCoordinator()
        let process = LifecycleGate<GitHubAuthOperationResult>()
        let counts = LifecycleCounts()
        let context = context
        let dependencies = ProvisioningModelDependencies(
            runGitHubLogin: { _, _, _ in await counts.run(); return await process.wait() },
            inspectGitHubAuth: { _, host in
                await counts.inspect()
                return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
            },
            inspectGitHubAuthSummary: { _ in .unavailable },
            inspect: {
                func missing(_ id: ProvisioningCheck.ID) -> ProvisioningCheck {
                    .init(id: id, state: .missing("missing"))
                }
                return ProvisioningInspection(
                    developerTools: missing(.developerTools), developerToolsExecutableURL: nil,
                    homebrew: missing(.homebrew), fnm: missing(.fnm), fnmExecutableURL: nil,
                    chosenFNMDirectoryURL: nil, node: missing(.node), pnpm: missing(.pnpm),
                    runtimeContext: nil, githubCLI: .init(id: .githubCLI, state: .ready("ready")),
                    githubCLIContext: context)
            })
        var modelA: ProvisioningModel? = ProvisioningModel(dependencies: dependencies, loginCoordinator: owner)
        let modelB = ProvisioningModel(dependencies: dependencies, loginCoordinator: owner)
        await modelA!.checkAgain()
        await modelB.checkAgain()
        for await checking in modelA!.$isCheckingGitHubAuth.values where !checking { break }
        for await checking in modelA!.$isCheckingGitHubAuthSummary.values where !checking { break }
        for await checking in modelB.$isCheckingGitHubAuth.values where !checking { break }
        for await checking in modelB.$isCheckingGitHubAuthSummary.values where !checking { break }
        #expect(modelA!.canPresentLogin && modelB.canPresentLogin)
        modelA!.presentLogin()
        modelB.presentLogin()
        modelA!.continueLogin()
        await process.started()
        #expect(owner.isBusy && !modelB.canPresentLogin)
        let inspections = await counts.inspections
        modelB.continueLogin()
        #expect(modelB.loginState == .blocked("Another sign-in is in progress"))
        modelB.dismissLogin()
        #expect(!modelB.isShowingLogin)
        #expect(!(await process.wasCancelled()))
        #expect(await counts.inspections == inspections)
        #expect(await counts.runs == 1)
        modelA!.dismissLogin()
        await process.cancelled()
        let weakModelA = { [weak modelA] in modelA }
        modelA = nil
        #expect(weakModelA() == nil && owner.isBusy)
        let modelC = ProvisioningModel(dependencies: dependencies, loginCoordinator: owner)
        await modelC.checkAgain()
        #expect(!modelC.canPresentLogin)
        await process.release(result)
        await idle(owner)
        #expect(modelB.canPresentLogin && modelC.canPresentLogin)
        #expect(await counts.runs == 1)
    }

    @Test("synchronous callbacks cannot launch work after cancellation or termination")
    func callbackTermination() async {
        let result = result
        for terminateAtVerification in [false, true] {
            let owner = GitHubLoginCoordinator()
            let counts = LifecycleCounts()
            _ = owner.tryStart(context: context, host: host, inspect: { _, host in
                await counts.inspect()
                return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
            }, run: { _, _, _ in await counts.run(); return result }, update: { id, update in
                switch update {
                case .waiting where !terminateAtVerification: owner.cancelForOwnerToken(id)
                case .verifying where terminateAtVerification: owner.beginTermination()
                default: break
                }
            })
            await idle(owner)
            #expect(await counts.inspections == 1)
            #expect(await counts.runs == (terminateAtVerification ? 1 : 0))
        }
    }
}

@MainActor private final class CompletionFlag { var value = false }

private actor LifecycleCounts {
    private(set) var inspections = 0
    private(set) var runs = 0
    @discardableResult func inspect() -> Int { inspections += 1; return inspections }
    func run() { runs += 1 }
    func waitForInspections(_ count: Int) async {
        for _ in 0..<200 where inspections < count { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

// Cancellation is observed separately from release: the fake models local cleanup
// that must complete even when the enclosing task has already been cancelled.
private actor LifecycleGate<Value: Sendable> {
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?
    private var didStart = false
    private var didCancel = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async -> Value {
        didStart = true
        startWaiters.forEach { $0.resume() }; startWaiters.removeAll()
        return await withTaskCancellationHandler {
            if let value { return value }
            return await withCheckedContinuation { waiter = $0 }
        } onCancel: {
            Task { await self.noteCancellation() }
        }
    }
    private func noteCancellation() {
        didCancel = true
        cancelWaiters.forEach { $0.resume() }; cancelWaiters.removeAll()
    }
    func wasCancelled() -> Bool { didCancel }
    func started() async {
        if !didStart { await withCheckedContinuation { startWaiters.append($0) } }
    }
    func cancelled() async {
        if !didCancel { await withCheckedContinuation { cancelWaiters.append($0) } }
    }
    func release(_ value: Value) {
        self.value = value
        waiter?.resume(returning: value); waiter = nil
    }
}
