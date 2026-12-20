import Foundation
import Combine
import Testing
@testable import dev_manager

@MainActor
@Suite("GitHub login model", .timeLimit(.minutes(1)))
struct GitHubLoginModelTests {
    private func fullInspection() -> ProvisioningInspection {
        func ready(_ id: ProvisioningCheck.ID) -> ProvisioningCheck { .init(id: id, state: .ready("ready")) }
        return ProvisioningInspection(developerTools: ready(.developerTools), developerToolsExecutableURL: nil,
            homebrew: ready(.homebrew),
            githubCLI: ready(.githubCLI), githubCLIContext: .init(executableURL: URL(fileURLWithPath: "/tmp/gh"), version: "2.101.0"))
    }


    @Test(arguments: [0, 1, 2]) func refusedQuitLeavesRetryableModal(phase: Int) async {
        let fixture = fullInspection()
        let owner = GitHubLoginCoordinator()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, _, _ in
                    .init(completion: .cancelled, warnedAboutPlaintextStorage: false)
                },
                status: { _, host in
                    .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
                },
                summary: { _ in .unavailable }
            )
        ), loginCoordinator: owner)
        await model.checkAgain()
        await authIdle(model)
        let observer = model.$loginState.sink { state in
            switch state {
            case .preflight where phase == 0, .waiting where phase == 1, .verifying where phase == 2:
                owner.beginTermination()
            default: break
            }
        }
        model.presentLogin()
        model.continueLogin()
        for await terminating in owner.$isTerminating.values where terminating { break }
        #expect(!(await prepareForApplicationTermination(loginCoordinator: owner) { false }))
        observer.cancel()
        #expect(model.isShowingLogin && model.operationState == nil)
        if case .error = model.loginState {} else { Issue.record("Expected a retryable terminal state") }
        model.continueLogin()
        #expect(model.operationState != nil)
        await operationIdle(model)
        model.dismissLogin()
        #expect(!model.isShowingLogin)
    }

    @Test("existing and unverifiable credentials block login")
    func blockedPreflight() async {
        let outcomes: [GitHubAuthStatus.Outcome] = [.authenticated(login: "existing", source: .stored), .unavailable(reason: .network), .unavailable(reason: .tls), .unverified(reason: .unknownState)]
        for outcome in outcomes {
            let fixture = fullInspection()
            let model = ProvisioningModel(dependencies: .init(
                inspection: .init(all: { fixture }),
                gitHubAuth: .init(
                    login: { _, _, _ in
                        Issue.record("login must not launch")
                        return .init(completion: .failed(.unavailable), warnedAboutPlaintextStorage: false)
                    },
                    status: { _, host in .init(host: host, outcome: outcome, environmentCredential: nil) }
                )
            ))
            await model.checkAgain()
            model.presentLogin()
            model.continueLogin()
            await operationIdle(model)
            if case .blocked = model.loginState {} else { Issue.record("expected blocked state") }
        }
    }

    @Test("blocked preflight refreshes additional logins")
    func blockedRefreshesSummary() async {
        for credential in [false, true] {
            let fixture = fullInspection()
            let selected = GitHubAuthStatus(host: "github.com", outcome: .authenticated(login: "existing", source: .stored), environmentCredential: credential ? .ghToken : nil)
            let other = GitHubAuthStatus(host: "other.example", outcome: .authenticated(login: "other", source: .stored), environmentCredential: nil)
            let summary = GitHubAuthSummary.available([selected, other])
            let model = ProvisioningModel(dependencies: .init(
                inspection: .init(all: { fixture }),
                gitHubAuth: .init(
                    login: { _, _, _ in
                        Issue.record("login must not launch")
                        return .init(completion: .failed(.unavailable), warnedAboutPlaintextStorage: false)
                    },
                    status: { _, _ in selected },
                    summary: { _ in summary }
                )
            ))
            await model.checkAgain()
            await authIdle(model)
            model.presentLogin()
            model.continueLogin()
            await operationIdle(model)
            for await value in model.$gitHubAuthSummary.values where value == summary { break }
            #expect(model.gitHubAuthStatus == selected)
            #expect(GitHubAuthSummaryPresentation.hostLabel("github.com", status: model.gitHubAuthStatus, summary: model.gitHubAuthSummary) == "github.com +1")
            if case .blocked = model.loginState {} else { Issue.record("expected blocked state") }
        }
    }

    @Test("exit zero without verified credentials is not success")
    func postflightRequired() async {
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, host, _ in
                    #expect(host.value == "enterprise.example")
                    return .init(completion: .exited(0), warnedAboutPlaintextStorage: true, warnedAboutNonExpiringToken: true)
                },
                status: { _, host in .init(host: host, outcome: .notSignedIn, environmentCredential: nil) }
            )
        ))
        await model.checkAgain()
        model.presentLogin()
        model.loginHostInput = "enterprise.example"
        model.continueLogin()
        await operationIdle(model)
        if case .error = model.loginState {} else { Issue.record("expected verification error") }
        #expect(model.nonExpiringWarningHosts == ["enterprise.example"])
        #expect(model.plaintextWarningHosts == ["enterprise.example"])
        #expect(model.selectedAuthHost == "enterprise.example")
        model.dismissLogin()
        model.presentLogin()
        #expect(model.loginHostInput == "github.com")
    }
    @Test("safe login failures and CLI warnings are preserved")
    func safeFailure() async {
        let fixture = fullInspection()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, _, _ in
                    .init(completion: .failed(.invalidVerificationURL), warnedAboutPlaintextStorage: true)
                },
                status: { _, host in .init(host: host, outcome: .notSignedIn, environmentCredential: nil) }
            )
        ))
        await model.checkAgain()
        model.presentLogin()
        model.continueLogin()
        await operationIdle(model)
        #expect(model.loginState == .error(GitHubLoginFailure.invalidVerificationURL.localizedDescription + " Authentication was not verified."))
        #expect(model.plaintextWarningHosts == ["github.com"])
    }

    @Test(arguments: [false, true]) func verifiedAccountDoesNotImplyAttemptSucceeded(cancelled: Bool) async {
        let fixture = fullInspection()
        let store = LoginTestStore()
        let source: GitHubCredentialSource = cancelled ? .stored : .environment(.ghToken)
        let failure: GitHubLoginFailure = cancelled ? .cancelled : .unsupportedDeviceFlow
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, _, _ in
                    .init(completion: cancelled ? .cancelled : .failed(failure), warnedAboutPlaintextStorage: true)
                },
                status: { _, host in
                    let count = await store.incrementStatus()
                    return .init(host: host, outcome: count >= 3 ? .authenticated(login: "active_managed", source: source) : .notSignedIn, environmentCredential: nil)
                },
                summary: { _ in .unavailable }
            )
        ))
        await model.checkAgain(); await authIdle(model)
        model.presentLogin(); model.continueLogin(); await operationIdle(model)
        #expect(model.gitHubAuthStatus?.outcome == .authenticated(login: "active_managed", source: source))
        #expect(model.loginState == .verifiedAfterAttempt(login: "active_managed", source: source, reason: failure.localizedDescription))
        #expect(model.plaintextWarningHosts == ["github.com"])
    }

    @Test("closing displayed code clears public state while process drains")
    func closeClearsCode() async {
        let fixture = fullInspection()
        let gate = LoginGate()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, _, event in
                    event(.deviceCode("ABCD-1234"))
                    event(.verificationURL(URL(string: "https://github.com/login/device")!))
                    return await gate.wait()
                },
                status: { _, host in .init(host: host, outcome: .notSignedIn, environmentCredential: nil) }
            )
        ))
        await model.checkAgain()
        model.presentLogin()
        model.continueLogin()
        await gate.waitUntilStarted()
        await loginState(model) {
            if case .waiting(code: .some, url: .some) = $0 { return true }
            return false
        }
        if case .waiting(code: .some, url: .some) = model.loginState {} else { Issue.record("expected displayed device code") }
        model.dismissLogin()
        #expect(model.loginState == .cancelled)
        #expect(model.operationState != nil)
        model.copyLoginDeviceCode()
        model.openLoginBrowser()
        await gate.resolve(.init(completion: .cancelled, warnedAboutPlaintextStorage: false))
        await operationIdle(model)
        #expect(model.operationState == nil)
        #expect(model.loginState == .cancelled)
    }

    private func authIdle(_ model: ProvisioningModel) async {
        for await checking in model.$isCheckingGitHubAuth.values where !checking { return }
    }

    private func operationIdle(_ model: ProvisioningModel) async {
        for await state in model.$operationState.values where state == nil { return }
    }

    private func loginState(_ model: ProvisioningModel, matching predicate: (ProvisioningModel.LoginState) -> Bool) async {
        for await state in model.$loginState.values where predicate(state) { return }
    }

    @Test("cancelled login owns postflight and confirms saved credentials")
    func cancelledPostflightOwnership() async {
        let fixture = fullInspection()
        let store = LoginTestStore()
        let process = AsyncGate<GitHubAuthOperationResult>()
        let post = AsyncGate<GitHubAuthStatus>()
        let spies = LoginSpies()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { await store.incrementInspection(); return fixture }),
            gitHubAuth: .init(
                login: { _, _, callback in
                    await store.setCallback(callback)
                    return await process.wait()
                },
                openURL: { spies.urls.append($0); spies.events.append("open") },
                copyCode: { spies.codes.append($0); spies.events.append("copy") },
                status: { _, host in
                    let count = await store.incrementStatus()
                    if count == 3 { return await post.wait() }
                    return .init(host: host, outcome: .notSignedIn, environmentCredential: nil)
                }
            )
        ))
        await model.checkAgain()
        await authIdle(model)
        model.presentLogin(); model.continueLogin()
        await process.waitUntilStarted()
        model.dismissLogin()
        #expect(model.loginState == .cancelled && model.isBusy)
        let owned = model.operationState
        await model.checkAgain()
        model.presentLogin(); model.refreshGitHubAuthStatus()
        #expect(model.operationState == owned && !model.isShowingLogin)
        #expect(await store.statusCount == 2)
        #expect(await store.inspectionCount == 1)
        await process.resolve(.init(completion: .cancelled, warnedAboutPlaintextStorage: true))
        await post.waitUntilStarted()
        #expect(model.operationState == owned && model.isBusy)
        #expect(model.gitHubAuthStatus?.outcome == .notSignedIn)
        await post.resolve(.init(host: "github.com", outcome: .authenticated(login: "saved", source: .stored), environmentCredential: nil))
        await operationIdle(model)
        #expect(model.gitHubAuthStatus?.outcome == .authenticated(login: "saved", source: .stored))
        #expect(model.plaintextWarningHosts.contains("github.com"))
        await store.emit(.deviceCode("TEST-1234"))
        await store.emit(.verificationURL(URL(string: "https://github.com/login/device")!))
        model.copyLoginDeviceCode(); model.openLoginBrowser()
        #expect(!model.isShowingLogin && model.loginState == .cancelled)
        #expect(spies.urls.isEmpty && spies.codes.isEmpty)
    }

    @Test("browser and copy follow device flow lifecycle")
    func browserCopyLifecycle() async {
        let fixture = fullInspection()
        let store = LoginTestStore()
        let gate = AsyncGate<GitHubAuthOperationResult>()
        let spies = LoginSpies()
        let url = URL(string: "https://github.com/login/device")!
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, _, callback in
                    await store.setCallback(callback); return await gate.wait()
                },
                openURL: { spies.urls.append($0); spies.events.append("open") },
                copyCode: { spies.codes.append($0); spies.events.append("copy") },
                status: { _, host in
                    let count = await store.incrementStatus()
                    return .init(host: host, outcome: count >= 3 ? .authenticated(login: "saved", source: .stored) : .notSignedIn, environmentCredential: nil)
                }
            )
        ))
        await model.checkAgain(); await authIdle(model)
        model.presentLogin(); model.continueLogin(); await gate.waitUntilStarted()
        await store.emit(.deviceCode("TEST-1234"))
        await loginState(model) { $0 == .waiting(code: "TEST-1234", url: nil) }
        #expect(spies.urls.isEmpty && spies.codes.isEmpty)
        await store.emit(.verificationURL(url))
        await loginState(model) { $0 == .waiting(code: "TEST-1234", url: url) }
        #expect(spies.urls == [url] && spies.codes.isEmpty)
        #expect(spies.events == ["open"])
        #expect(!model.loginCodeCopied)
        await store.emit(.clipboardCopied)
        if !model.loginCodeCopied {
            for await copied in model.$loginCodeCopied.values where copied { break }
        }
        #expect(model.loginCodeCopied)
        await store.emit(.verificationURL(url)); await store.emit(.deviceCode("TEST-1234"))
        model.openLoginBrowser(); model.copyLoginDeviceCode()
        model.dismissLogin()
        model.openLoginBrowser(); model.copyLoginDeviceCode()
        await store.emit(.deviceCode("OLD-0000")); await store.emit(.verificationURL(url)); await store.emit(.clipboardCopied)
        await gate.resolve(.init(completion: .cancelled, warnedAboutPlaintextStorage: false))
        await operationIdle(model)
        #expect(model.loginState == .cancelled && !model.isShowingLogin && !model.loginCodeCopied)
        #expect(spies.urls == [url, url] && spies.codes == ["TEST-1234"])
    }

    @Test("confirmed plaintext warnings survive blocked retry and other hosts")
    func plaintextWarningsPerHost() async {
        let fixture = fullInspection()
        let store = LoginTestStore()
        let model = ProvisioningModel(dependencies: .init(
            inspection: .init(all: { fixture }),
            gitHubAuth: .init(
                login: { _, host, _ in
                    await store.login(host.value)
                    return .init(completion: .exited(0), warnedAboutPlaintextStorage: true, warnedAboutNonExpiringToken: true)
                },
                status: { _, host in
                    let authenticated = await store.hasCredential(host)
                    if host == "unknown.example" { return .init(host: host, outcome: .unverified(reason: .unknownState), environmentCredential: nil) }
                    return .init(host: host, outcome: authenticated ? .authenticated(login: "synthetic", source: .stored) : .notSignedIn, environmentCredential: nil)
                }
            )
        ))
        await model.checkAgain(); await authIdle(model)
        model.presentLogin(); model.continueLogin(); await operationIdle(model)
        if case .success = model.loginState {} else { Issue.record("expected success") }
        #expect(model.plaintextWarningHosts == ["github.com"])
        #expect(model.nonExpiringWarningHosts == ["github.com"])
        model.dismissLogin(); model.presentLogin(); model.continueLogin(); await operationIdle(model)
        if case .blocked = model.loginState {} else { Issue.record("expected blocked retry") }
        #expect(await store.loginCount == 1)
        #expect(model.plaintextWarningHosts == ["github.com"])
        #expect(model.nonExpiringWarningHosts == ["github.com"])
        model.chooseLoginHost(); model.loginHostInput = "enterprise.example"
        model.continueLogin(); await operationIdle(model)
        #expect(await store.loginCount == 2)
        #expect(model.plaintextWarningHosts == ["github.com", "enterprise.example"])
        model.chooseLoginHost(); model.loginHostInput = "unknown.example"
        model.continueLogin(); await operationIdle(model)
        if case .blocked = model.loginState {} else { Issue.record("expected unknown status to block") }
        #expect(await store.loginCount == 2)
        #expect(model.plaintextWarningHosts == ["github.com", "enterprise.example"])
    }

}

private actor LoginGate {
    private var continuation: CheckedContinuation<GitHubAuthOperationResult, Never>?
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?

    func wait() async -> GitHubAuthOperationResult {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func resolve(_ result: GitHubAuthOperationResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}


private actor AsyncGate<Value: Sendable> {
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async -> Value {
        started = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        if let value { return value }
        return await withCheckedContinuation { waiter = $0 }
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
    func resolve(_ value: Value) {
        self.value = value
        waiter?.resume(returning: value)
        waiter = nil
    }
}

private actor LoginTestStore {
    private(set) var statusCount = 0
    private(set) var inspectionCount = 0
    private(set) var loginCount = 0
    private var credentials: Set<String> = []
    private var callback: (@Sendable (GitHubDeviceFlowEvent) -> Void)?
    func incrementStatus() -> Int { statusCount += 1; return statusCount }
    func incrementInspection() { inspectionCount += 1 }
    func setCallback(_ callback: @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) { self.callback = callback }
    func emit(_ event: GitHubDeviceFlowEvent) { callback?(event) }
    func login(_ host: String) { loginCount += 1; credentials.insert(host) }
    func hasCredential(_ host: String) -> Bool { credentials.contains(host) }
}

@MainActor private final class LoginSpies {
    var events: [String] = []
    var urls: [URL] = []
    var codes: [String] = []
}
