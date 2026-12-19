import Foundation
import Testing
@testable import dev_manager

private actor AuthGate {
    private var continuation: CheckedContinuation<GitHubAuthStatus, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private(set) var calls = 0

    func wait() async -> GitHubAuthStatus {
        calls += 1
        started?.resume()
        started = nil
        return await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilStarted() async {
        if calls > 0 { return }
        await withCheckedContinuation { started = $0 }
    }
    func resolve(_ status: GitHubAuthStatus) { continuation?.resume(returning: status); continuation = nil }
}

private actor SummaryGate {
    private var continuation: CheckedContinuation<GitHubAuthSummary, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    func wait() async -> GitHubAuthSummary {
        calls += 1
        started?.resume(); started = nil
        return await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilStarted() async {
        if calls > 0 { return }
        await withCheckedContinuation { started = $0 }
    }
    func resolve(_ result: GitHubAuthSummary) { continuation?.resume(returning: result); continuation = nil }
}

@MainActor
@Suite("GitHub authentication model")
struct GitHubAuthModelTests {
    private func fullInspection(ready cliReady: Bool = true) -> ProvisioningInspection {
        func ready(_ id: ProvisioningCheck.ID) -> ProvisioningCheck { .init(id: id, state: .ready("ready")) }
        return ProvisioningInspection(developerTools: ready(.developerTools), developerToolsExecutableURL: nil,
            homebrew: ready(.homebrew),
            githubCLI: cliReady ? ready(.githubCLI) : .init(id: .githubCLI, state: .missing("missing")),
            githubCLIContext: cliReady ? .init(executableURL: URL(fileURLWithPath: "/tmp/gh"), version: "2.200.0") : nil)
    }

    @Test("injecting only tool inspection does not activate live GitHub authentication")
    func inspectionOnlyUsesInactiveAuth() async throws {
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(inspection: .init(all: { fixture })))
        await model.checkAgain()
        let deadline = ContinuousClock.now + .seconds(2)
        while (model.isCheckingGitHubAuth || model.isCheckingGitHubAuthSummary), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.githubCLIContext == fixture.githubCLIContext)
        #expect(model.gitHubAuthStatus?.outcome == .unverified(reason: .unknownState))
        #expect(model.gitHubAuthSummary == .unsupported)
    }

    @Test("selected authentication is ready while summary is pending, and Homebrew refresh does not requery")
    func summaryIsIndependent() async {
        let gate = SummaryGate()
        let fixture = fullInspection()
        let selected = GitHubAuthStatus(host: "github.com", outcome: .authenticated(login: "alice", source: .stored), environmentCredential: nil)
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                all: { fixture },
                target: { id in
                    ProvisioningTargetedInspection(checks: [.init(id: id, state: .ready("ready"))])
                }
            ),
            gitHubAuth: .init(
                status: { _, _ in selected },
                summary: { _ in await gate.wait() }
            )
        ))
        await model.checkAgain()
        await gate.waitUntilStarted()
        #expect(model.gitHubAuthStatus == selected && !model.isCheckingGitHubAuth && !model.isBusy)
        #expect(model.gitHubAuthSummary == nil)
        await model.checkTool(.homebrew)
        #expect(await gate.calls == 1)
        await gate.resolve(.unavailable)
        for _ in 0..<20 { await Task.yield() }
        #expect(model.gitHubAuthStatus == selected)
        #expect(model.gitHubAuthSummary == .unavailable)
    }

    @Test("losing CLI context discards a pending summary")
    func missingContextClearsSummary() async {
        let gate = SummaryGate()
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                all: { fixture },
                target: { _ in
                    ProvisioningTargetedInspection(checks: [.init(id: .githubCLI, state: .missing("missing"))])
                }
            ),
            gitHubAuth: .init(
                status: { _, host in .init(host: host, outcome: .notSignedIn, environmentCredential: nil) },
                summary: { _ in await gate.wait() }
            )
        ))
        await model.checkAgain()
        await gate.waitUntilStarted()
        await model.checkTool(.githubCLI)
        await gate.resolve(.available([]))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.gitHubAuthSummary == nil && model.gitHubAuthStatus == nil)
    }

    @Test("local inspection finishes independently of a suspended account check")
    func localInspectionIsIndependent() async {
        let gate = AuthGate()
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                all: { fixture },
                target: { id in
                    ProvisioningTargetedInspection(checks: [ProvisioningCheck(id: id, state: .ready("ready"))])
                }
            ),
            gitHubAuth: .init(status: { _, _ in await gate.wait() })
        ))
        await model.checkAgain()
        await gate.waitUntilStarted()
        #expect(model.hasCompletedCheck && model.hasLoadedInitialInspection)
        #expect(!model.isBusy && model.operationState == nil)
        #expect(model.developerToolsReady)
        await model.checkTool(.homebrew)
        #expect(await gate.calls == 1)
        #expect(model.developerToolsReady)
        await gate.resolve(.init(host: "github.com", outcome: .unavailable(reason: .network), environmentCredential: nil))
    }

    @Test("losing the verified CLI clears a pending account check")
    func missingContextClearsStatus() async {
        let gate = AuthGate()
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                all: { fixture },
                target: { _ in
                    ProvisioningTargetedInspection(checks: [.init(id: .githubCLI, state: .missing("missing"))])
                }
            ),
            gitHubAuth: .init(status: { _, _ in await gate.wait() })
        ))
        await model.checkAgain()
        await gate.waitUntilStarted()
        await model.checkTool(.githubCLI)
        #expect(model.gitHubAuthStatus == nil)
        #expect(!model.isCheckingGitHubAuth)
        await gate.resolve(.init(host: "github.com", outcome: .notSignedIn, environmentCredential: nil))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.gitHubAuthStatus == nil && !model.isCheckingGitHubAuth)
    }
    @Test func manualRefreshRediscoversEvenWithoutReadyCLI() async {
        let fixture = fullInspection(ready: false)
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                all: { fixture },
                target: { id in
                    #expect(id == .githubCLI)
                    let check = ProvisioningCheck(id: id, state: .ready("Recovered gh"))
                    return .init(checks: [check], githubCLI: check,
                                 githubCLIContext: .init(executableURL: URL(fileURLWithPath: "/recovered/gh"), version: "2.200.0"))
                }
            ),
            gitHubAuth: .init(
                status: { _, host in
                    .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
                }
            )
        ))
        await model.checkAgain()
        #expect(model.canRefreshGitHubAuth)
        #expect(model.githubCLIContext == nil)
        await model.rediscoverGitHubCLIAndRefreshAuth()
        #expect(model.githubCLIContext?.executableURL.path == "/recovered/gh")
        #expect(model.githubCLIContext?.version == "2.200.0")
    }

    @Test("superseded account checks cannot publish late results")
    func supersededCheck() async {
        let first = AuthGate()
        let second = AuthGate()
        let counter = AuthSequence(first: first, second: second)
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(status: { _, _ in await counter.wait() })
        ))
        await model.checkAgain()
        await first.waitUntilStarted()
        model.refreshGitHubAuthStatus()
        await second.waitUntilStarted()
        let expected = GitHubAuthStatus(host: "github.com", outcome: .notSignedIn, environmentCredential: nil)
        await second.resolve(expected)
        for _ in 0..<100 where model.isCheckingGitHubAuth { await Task.yield() }
        #expect(model.gitHubAuthStatus == expected)
        await first.resolve(.init(host: "github.com", outcome: .authenticated(login: "old", source: .stored), environmentCredential: nil))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.gitHubAuthStatus == expected)
        #expect(model.developerToolsReady && !model.isBusy)
    }

    @Test("changed binary context rejects a late old result")
    func changedBinaryContext() async {
        let first = AuthGate(), second = AuthGate()
        let fixture = fullInspection()
        let contextB = ProvisioningGitHubCLIContext(executableURL: URL(fileURLWithPath: "/tmp/gh-b"), version: "2.103.0")
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(
                all: { fixture },
                target: { _ in
                    ProvisioningTargetedInspection(checks: [.init(id: .githubCLI, state: .ready("ready"))], githubCLI: .init(id: .githubCLI, state: .ready("ready")), githubCLIContext: contextB)
                }
            ),
            gitHubAuth: .init(
                status: { context, _ in
                    await (context == contextB ? second : first).wait()
                }
            )
        ))
        await model.checkAgain()
        await first.waitUntilStarted()
        await model.checkTool(.githubCLI)
        await second.waitUntilStarted()
        let expected = GitHubAuthStatus(host: "github.com", outcome: .authenticated(login: "new", source: .stored), environmentCredential: nil)
        await second.resolve(expected)
        for _ in 0..<100 where model.isCheckingGitHubAuth { await Task.yield() }
        #expect(model.gitHubAuthStatus == expected && model.githubCLIContext == contextB)
        await first.resolve(.init(host: "github.com", outcome: .notSignedIn, environmentCredential: nil))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.gitHubAuthStatus == expected && model.githubCLIContext == contextB)
    }

    @Test("read-only refresh never invokes installation or logging", arguments: [
        GitHubAuthStatus.Outcome.notSignedIn, .unavailable(reason: .network), .authenticated(login: "user", source: .stored)
    ])
    func refreshDoesNotInstall(outcome: GitHubAuthStatus.Outcome) async {
        let gate = AuthGate()
        let calls = InstallationCalls()
        let fixture = fullInspection()
        let result = ProvisioningProcessResult(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false)
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            installers: .init(
                requestCommandLineTools: { _ in calls.increment() },
                downloadHomebrew: { _ in calls.increment(); return URL(fileURLWithPath: "/tmp/unused") },
                openHomebrewPackage: { _ in calls.increment(); return false },
                installGitHubCLI: { calls.increment(); return result },
                recordInstallation: { _, _ in calls.increment(); return .failed("unexpected") }
            ),
            gitHubAuth: .init(status: { _, _ in await gate.wait() })
        ))
        await model.checkAgain()
        await gate.waitUntilStarted()
        await gate.resolve(.init(host: "github.com", outcome: outcome, environmentCredential: nil))
        for _ in 0..<100 where model.isCheckingGitHubAuth { await Task.yield() }
        #expect(model.gitHubAuthStatus?.outcome == outcome)
        #expect(calls.count == 0)
    }

    @Test("non-success account outcomes leave local tool readiness unchanged", arguments: [
        GitHubAuthStatus.Outcome.notSignedIn, .invalidCredentials, .unavailable(reason: .network),
        .unsupported(reason: .cliVersion), .unverified(reason: .unknownState)
    ])
    func outcomesAreIndependent(outcome: GitHubAuthStatus.Outcome) async {
        let gate = AuthGate()
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(status: { _, _ in await gate.wait() })
        ))
        await model.checkAgain()
        await gate.waitUntilStarted()
        let brew = model.checks.first(where: { $0.id == .homebrew })?.state
        #expect(model.developerToolsReady && !model.isBusy)
        await gate.resolve(.init(host: "github.com", outcome: outcome, environmentCredential: nil))
        for _ in 0..<100 where model.isCheckingGitHubAuth { await Task.yield() }
        #expect(model.gitHubAuthStatus?.outcome == outcome)
        #expect(model.checks.first(where: { $0.id == .homebrew })?.state == brew && model.developerToolsReady && !model.isBusy)
    }

}

private actor AuthSequence {
    let first: AuthGate
    let second: AuthGate
    var calls = 0
    init(first: AuthGate, second: AuthGate) { self.first = first; self.second = second }
    func wait() async -> GitHubAuthStatus {
        calls += 1
        return await (calls == 1 ? first : second).wait()
    }
}

private final class InstallationCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); defer { lock.unlock() }; value += 1 }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
