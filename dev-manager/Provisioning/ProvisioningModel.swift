import Combine
import Foundation

@MainActor
final class ProvisioningModel: ObservableObject {
    enum ToolPhase: Equatable {
        case preflight(UUID)
        case installing
        case reinspecting(UUID)
        case handoff
    }

    enum InspectionPhase {
        case preflight
        case prerequisite(ProvisioningCheck.ID)
        case reinspecting
    }

    /// One coordinator state is authoritative for all work. A tool operation
    /// owns a nested inspection token during preflight and post-install
    /// refresh, which is why inspection is not a mutually exclusive operation.
    enum OperationState: Equatable {
        case inspection(token: UUID, target: ProvisioningCheck.ID?)
        case tool(token: UUID, target: ProvisioningCheck.ID, phase: ToolPhase)
        case githubLogin(token: UUID)
    }

    enum MessagePresentation: Equatable {
        case progress(String)
        case error(String)

        var text: String {
            switch self {
            case let .progress(text), let .error(text): return text
            }
        }

        var isError: Bool {
            if case .error = self { return true }
            return false
        }
    }

    private let inspector: ProvisioningModelDependencies.Inspection
    let installers: ProvisioningModelDependencies.Installers
    private let gitHubAuth: ProvisioningModelDependencies.GitHubAuth
    let loginCoordinator: GitHubLoginCoordinator
    let homebrewInstalls: HomebrewInstallCoordinator
    let managedStore: ManagedStoreOperations?
    let managedStoreIssue: String?
    private var loginCoordinatorSubscription: AnyCancellable?

    // Machine inspection and installation
    @Published private var adminEligibility: ProvisioningAdminEligibility = .checking
    private var adminEligibilityRequest: UUID?
    @Published private(set) var operationState: OperationState?
    @Published private(set) var checks: [ProvisioningCheck] = []
    @Published private(set) var installationLogURL: URL?
    @Published private(set) var installationFailureLogURL: URL?
    @Published private(set) var installationLogWarning: String?
    @Published private(set) var messagePresentation: MessagePresentation?
    @Published var isShowingToolConsent = false

    @Published private(set) var hasCompletedCheck = false
    @Published private(set) var hasLoadedInitialInspection = false
    @Published private(set) var commandLineToolsRequestNeedsCheck = false
    @Published private(set) var homebrewHandoffNeedsCheck = false

    // GitHub account reads are independent of tool installation.
    private(set) var githubCLIContext: ProvisioningGitHubCLIContext?
    @Published private(set) var gitHubAuthStatus: GitHubAuthStatus?
    @Published private(set) var isCheckingGitHubAuth = false
    private var gitHubAuthTask: Task<Void, Never>?
    private var gitHubAuthGeneration = UUID()
    @Published private(set) var gitHubAuthSummary: GitHubAuthSummary?
    @Published private(set) var isCheckingGitHubAuthSummary = false
    private var gitHubAuthSummaryTask: Task<Void, Never>?
    private var gitHubAuthSummaryGeneration = UUID()

    // Interactive sign-in
    @Published private(set) var selectedAuthHost = "github.com"
    @Published var isShowingLogin = false
    @Published var loginHostInput = "github.com"
    @Published private(set) var loginState: LoginState = .entry(error: false)
    @Published private(set) var loginCodeCopied = false
    @Published private(set) var plaintextWarningHosts: Set<String> = []
    @Published private(set) var nonExpiringWarningHosts: Set<String> = []
    private var loginOpenedBrowser = false

    init(dependencies: ProvisioningModelDependencies = .live, loginCoordinator: GitHubLoginCoordinator? = nil,
         homebrewInstalls: HomebrewInstallCoordinator? = nil,
         managedStore: ManagedStoreOperations? = nil, managedStoreIssue: String? = nil) {
        self.managedStore = managedStore
        self.managedStoreIssue = managedStoreIssue
        self.loginCoordinator = loginCoordinator ?? GitHubLoginCoordinator()
        self.homebrewInstalls = homebrewInstalls ?? HomebrewInstallCoordinator()
        inspector = dependencies.inspection
        installers = dependencies.installers
        installationLogURL = dependencies.installers.existingLogURL()
        gitHubAuth = dependencies.gitHubAuth
        loginCoordinatorSubscription = self.loginCoordinator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var activeToolID: ProvisioningCheck.ID? {
        guard case let .tool(_, target, _) = operationState else { return nil }
        return target
    }

    private var activeInspection: (token: UUID, target: ProvisioningCheck.ID?)? {
        switch operationState {
        case let .inspection(token, target): return (token, target)
        case let .tool(_, target, phase):
            switch phase {
            case let .preflight(token), let .reinspecting(token): return (token, target)
            case .installing, .handoff: return nil
            }
        case .githubLogin, nil: return nil
        }
    }

    var activeInspectionID: UUID? { activeInspection?.token }
    var activeInspectionTargetID: ProvisioningCheck.ID? { activeInspection?.target }
    var isChecking: Bool { activeInspection != nil }
    var isRequestingCommandLineTools: Bool { activeToolID == .developerTools }
    var isDownloadingHomebrew: Bool { activeToolID == .homebrew }
    var isInstallingGitHubCLI: Bool { activeToolID == .githubCLI }

    func refreshAdminEligibilityOnOpen() async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        adminEligibilityRequest = request
        adminEligibility = .checking
        let eligibility = await inspector.adminEligibility()
        guard !Task.isCancelled, adminEligibilityRequest == request else { return }
        adminEligibility = eligibility
    }

    var supportedEnvironmentIssue: String? { adminEligibility.supportedEnvironmentIssue }

    func showProgress(_ text: String) { messagePresentation = .progress(text) }
    func showError(_ text: String) { messagePresentation = .error(text) }
    func clearMessage() { messagePresentation = nil }

    var isSupportedEnvironment: Bool { supportedEnvironmentIssue == nil }
    var isBusy: Bool {
        operationState != nil || isShowingLogin || isShowingToolConsent
    }

    func state(for id: ProvisioningCheck.ID) -> ProvisioningCheck.State? {
        checks.first(where: { $0.id == id })?.state
    }
}

// MARK: - Inspection and tool ownership

extension ProvisioningModel {
    func checkAgain() async {
        // A tool's own preflight/post-install refresh is represented inside its
        // tool state. Public inspections never replace an operation they do not own.
        guard !isBusy else { return }

        let operationID = UUID()
        let isInitialInspection = !hasLoadedInitialInspection
        operationState = .inspection(token: operationID, target: nil)
        defer { finishInspection(operationID) }
        if isInitialInspection {
            hasCompletedCheck = false
            checks = ProvisioningCheck.all
        }
        showProgress("Inspecting installed tools…")

        // Cancellation does not release ownership until the inspection drains.
        guard let inspection = await loginCoordinator.discover(
            operation: inspector.all, cleanupFailed: { $0.githubCLICleanupUnconfirmed }
        ) else { return }
        guard !Task.isCancelled, operationState == .inspection(token: operationID, target: nil) else { return }

        checks = [inspection.developerTools, inspection.homebrew, inspection.githubCLI, inspection.githubDesktop]
        githubCLIContext = inspection.githubCLIContext
        refreshGitHubAuthStatus()
        hasCompletedCheck = true
        if isInitialInspection { hasLoadedInitialInspection = true }
        commandLineToolsRequestNeedsCheck = false
        homebrewHandoffNeedsCheck = false
        clearMessage()
    }

    func checkTool(_ id: ProvisioningCheck.ID) async {
        guard hasLoadedInitialInspection, !isBusy else { return }

        let operationID = UUID()
        operationState = .inspection(token: operationID, target: id)
        defer { finishInspection(operationID) }
        showProgress("Checking \(id.title)…")

        // Cancellation does not release ownership until the inspection drains.
        guard let inspection = await inspectToolSnapshot(id) else { return }
        guard !Task.isCancelled, operationState == .inspection(token: operationID, target: id) else { return }
        apply(inspection, for: id)
        if id == .developerTools { commandLineToolsRequestNeedsCheck = false }
        if id == .homebrew { homebrewHandoffNeedsCheck = false }
        clearMessage()
    }

    private func inspectToolSnapshot(_ id: ProvisioningCheck.ID) async -> ProvisioningTargetedInspection? {
        let inspect = inspector.target
        guard id == .githubCLI else { return await inspect(id) }
        return await loginCoordinator.discover(operation: { await inspect(id) }, cleanupFailed: { $0.githubCLICleanupUnconfirmed })
    }

    private func apply(_ inspection: ProvisioningTargetedInspection, for target: ProvisioningCheck.ID) {
        let returned = Dictionary(uniqueKeysWithValues: inspection.checks.map { ($0.id, $0) })
        checks = checks.map { returned[$0.id] ?? $0 }
        if target == .githubCLI {
            githubCLIContext = inspection.githubCLIContext
            refreshGitHubAuthStatus()
        }
    }

    /// The first preflight claims the operation. Subsequent checks must belong
    /// to that same tool, even when inspecting one of its prerequisites.
    func inspectTarget(_ id: ProvisioningCheck.ID, operationID: UUID, phase: InspectionPhase) async -> Bool {
        let inspectedID: ProvisioningCheck.ID
        let toolPhase: ToolPhase
        switch phase {
        case .preflight:
            guard operationState == nil else { return false }
            inspectedID = id
            toolPhase = .preflight(UUID())
        case let .prerequisite(prerequisite):
            guard ownsTool(id, operationID: operationID) else { return false }
            inspectedID = prerequisite
            toolPhase = .preflight(UUID())
        case .reinspecting:
            guard ownsTool(id, operationID: operationID) else { return false }
            inspectedID = id
            toolPhase = .reinspecting(UUID())
        }
        let expected = OperationState.tool(token: operationID, target: id, phase: toolPhase)
        operationState = expected
        if case .preflight = phase, id == .githubCLI || id == .githubDesktop {
            installationFailureLogURL = nil
        }
        showProgress("Checking \(inspectedID.title)…")
        guard let inspection = await inspectToolSnapshot(inspectedID) else { return false }
        guard !Task.isCancelled, operationState == expected else { return false }
        if id == .githubDesktop, !inspection.checks.contains(where: { $0.id == inspectedID }) {
            showError("Could not verify \(inspectedID.title). Check installation again.")
            return false
        }
        apply(inspection, for: inspectedID)
        operationState = .tool(token: operationID, target: id, phase: .installing)
        return true
    }

    private func finishInspection(_ operationID: UUID) {
        guard case let .inspection(token, _) = operationState, token == operationID else { return }
        operationState = nil
    }

    func ownsTool(_ id: ProvisioningCheck.ID, operationID: UUID) -> Bool {
        guard case let .tool(token, target, _) = operationState else { return false }
        return token == operationID && target == id
    }

    func finishToolOperation(_ id: ProvisioningCheck.ID, operationID: UUID) {
        guard ownsTool(id, operationID: operationID) else { return }
        operationState = nil
    }

    func beginHandoff(_ id: ProvisioningCheck.ID, operationID: UUID) {
        guard ownsTool(id, operationID: operationID) else { return }
        operationState = .tool(token: operationID, target: id, phase: .handoff)
        if id == .developerTools { commandLineToolsRequestNeedsCheck = true }
        if id == .homebrew { homebrewHandoffNeedsCheck = true }
    }

    func setToolState(_ id: ProvisioningCheck.ID, _ state: ProvisioningCheck.State) {
        guard let index = checks.firstIndex(where: { $0.id == id }) else { return }
        checks[index] = ProvisioningCheck(id: id, state: state)
    }

    func recordInstallationResult(_ result: ProvisioningProcessResult, label: String) {
        switch installers.recordInstallation(label, result) {
        case let .wrote(url):
            installationLogURL = url
            installationLogWarning = nil
            installationFailureLogURL = result.succeeded ? nil : url
        case let .failed(detail):
            installationLogWarning = "Installation diagnostics could not be written: \(detail)"
            installationFailureLogURL = nil
        }
    }
}

// MARK: - GitHub account checks

extension ProvisioningModel {
    var canRefreshGitHubAuth: Bool {
        hasLoadedInitialInspection && !isBusy && loginCoordinator.rejectionMessage == nil
    }

    func rediscoverGitHubCLIAndRefreshAuth() async {
        guard canRefreshGitHubAuth else { return }
        await checkTool(.githubCLI)
    }

    private var readyCLI: ProvisioningGitHubCLIContext? {
        state(for: .githubCLI)?.isReady == true ? githubCLIContext : nil
    }

    private func invalidateAccountReads() {
        invalidateGitHubAuthSummary()
        gitHubAuthGeneration = UUID()
        gitHubAuthTask?.cancel()
        gitHubAuthTask = nil
    }

    func refreshGitHubAuthStatus() {
        guard let context = readyCLI else {
            invalidateAccountReads()
            gitHubAuthStatus = nil
            isCheckingGitHubAuth = false
            return
        }
        guard !isShowingLogin else { return }
        if case .githubLogin = operationState { return }

        invalidateAccountReads()
        let generation = gitHubAuthGeneration
        let host = selectedAuthHost
        let inspect = gitHubAuth.status
        gitHubAuthStatus = GitHubAuthStatus(host: host, outcome: .checking, environmentCredential: nil)
        isCheckingGitHubAuth = true
        gitHubAuthTask = loginCoordinator.startRead(operation: {
            await inspect(context, host)
        }, cleanupFailed: { $0.outcome == .unavailable(reason: .cleanupUnconfirmed) }, update: { [weak self] status in
            guard let self,
                  self.gitHubAuthGeneration == generation,
                  self.githubCLIContext == context, self.selectedAuthHost == host, status.host == host else { return }
            self.gitHubAuthStatus = status
            self.isCheckingGitHubAuth = false
            self.gitHubAuthTask = nil
            self.startGitHubAuthSummary(context: context, host: host)
        }, cancelled: { [weak self] in
            self?.authReadDidNotFinish(host: host, generation: generation)
        })
        if gitHubAuthTask == nil { authReadDidNotFinish(host: host, generation: generation) }
    }

    private func authReadDidNotFinish(host: String, generation: UUID) {
        guard gitHubAuthGeneration == generation else { return }
        if selectedAuthHost == host, gitHubAuthStatus?.host == host, gitHubAuthStatus?.outcome == .checking {
            gitHubAuthStatus = .init(host: host, outcome: .unverified(reason: .unknownState), environmentCredential: nil)
        }
        isCheckingGitHubAuth = false
        gitHubAuthTask = nil
    }

    private func invalidateGitHubAuthSummary() {
        gitHubAuthSummaryTask?.cancel()
        gitHubAuthSummaryTask = nil
        isCheckingGitHubAuthSummary = false
        gitHubAuthSummaryGeneration = UUID()
        gitHubAuthSummary = nil
    }

    private func startGitHubAuthSummary(context: ProvisioningGitHubCLIContext, host: String) {
        invalidateGitHubAuthSummary()
        let generation = gitHubAuthSummaryGeneration
        let inspect = gitHubAuth.summary
        isCheckingGitHubAuthSummary = true
        gitHubAuthSummaryTask = loginCoordinator.startRead(operation: {
            await inspect(context)
        }, cleanupFailed: { $0 == .cleanupUnconfirmed }, update: { [weak self] summary in
            guard let self, self.gitHubAuthSummaryGeneration == generation,
                  self.readyCLI == context, self.selectedAuthHost == host else { return }
            self.gitHubAuthSummary = summary
            self.isCheckingGitHubAuthSummary = false
            self.gitHubAuthSummaryTask = nil
        }, cancelled: { [weak self] in
            guard let self, self.gitHubAuthSummaryGeneration == generation else { return }
            self.isCheckingGitHubAuthSummary = false
            self.gitHubAuthSummaryTask = nil
        })
        if gitHubAuthSummaryTask == nil { isCheckingGitHubAuthSummary = false }
    }
}

// MARK: - GitHub sign-in

extension ProvisioningModel {
    var canPresentLogin: Bool {
        guard !isBusy, loginCoordinator.rejectionMessage == nil, let context = readyCLI else { return false }
        return GitHubAuthService.versionCapability(context.version) != .unsupported
    }

    func presentLogin() {
        guard canPresentLogin else { return }
        loginHostInput = "github.com"
        loginState = .entry(error: false)
        isShowingLogin = true
    }

    func chooseLoginHost() {
        guard operationState == nil else { return }
        loginState = .entry(error: false)
    }

    func dismissLogin() {
        isShowingLogin = false
        loginState = .cancelled
        loginCodeCopied = false
        if case let .githubLogin(token) = operationState { loginCoordinator.cancelForOwnerToken(token) }
    }

    func continueLogin() {
        guard isShowingLogin, operationState == nil, let context = readyCLI else { return }
        guard let host = try? GitHubHostname(loginHostInput) else {
            loginState = .entry(error: true); return
        }
        guard let token = loginCoordinator.tryStart(context: context, host: host,
            inspect: gitHubAuth.status, run: gitHubAuth.login,
            update: { [weak self] token, update in
                self?.handleLoginUpdate(update, token: token, context: context, host: host)
            }) else {
            if isShowingLogin { loginState = .blocked(loginCoordinator.rejectionMessage ?? "Sign-in could not be started. Try again.") }
            return
        }
        invalidateAccountReads()
        selectedAuthHost = host.value
        loginHostInput = host.value
        isCheckingGitHubAuth = false
        gitHubAuthStatus = nil
        loginCodeCopied = false
        loginOpenedBrowser = false
        operationState = .githubLogin(token: token)
        if isShowingLogin { loginState = .preflight }
        else { loginCoordinator.cancelForOwnerToken(token) }
    }

    private func handleLoginUpdate(_ update: GitHubLoginCoordinator.Update, token: UUID,
                                   context: ProvisioningGitHubCLIContext, host: GitHubHostname) {
        guard ownsLogin(token, context: context, host: host) else { return }
        switch update {
        case let .preflight(status): gitHubAuthStatus = status
        case let .blocked(message):
            if isShowingLogin { loginState = .blocked(message) }
        case .waiting:
            if isShowingLogin { loginState = .waiting(code: nil, url: nil) }
        case let .event(event): receiveLoginEvent(event, host: host)
        case .verifying:
            loginCodeCopied = false
            if isShowingLogin { loginState = .verifying }
        case let .reportedWarnings(plaintext, nonExpiring):
            if plaintext { plaintextWarningHosts.insert(host.value) }
            if nonExpiring { nonExpiringWarningHosts.insert(host.value) }
        case let .completed(post, result, cancelled):
            if post.host == host.value { gitHubAuthStatus = post }
            if isShowingLogin {
                loginState = .completed(status: post, host: host, result: result, cancelled: cancelled)
            }
        case .finished:
            if isShowingLogin {
                switch loginState {
                case .preflight, .waiting, .verifying:
                    loginState = .error(loginCoordinator.cleanupUnconfirmed
                        ? GitHubLoginCoordinator.cleanupMessage
                        : "Sign-in was interrupted. Retry to check current credentials or close this window.")
                default: break
                }
            }
            operationState = nil
            loginCodeCopied = false
            if !loginCoordinator.terminating, state(for: .githubCLI)?.isReady == true {
                startGitHubAuthSummary(context: context, host: host.value)
            }
        }
    }

    private func ownsLogin(_ token: UUID, context: ProvisioningGitHubCLIContext, host: GitHubHostname) -> Bool {
        operationState == .githubLogin(token: token) && githubCLIContext == context && selectedAuthHost == host.value
    }

    private func receiveLoginEvent(_ event: GitHubDeviceFlowEvent, host: GitHubHostname) {
        guard isShowingLogin, case .waiting(var loginCode, var loginURL) = loginState else { return }
        switch event {
        case let .deviceCode(code): loginCode = code
        case .clipboardCopied: loginCodeCopied = true
        case let .verificationURL(url):
            guard host.validatesDeviceURL(url) else { return }
            loginURL = url
        case .authenticationComplete, .plaintextStorageWarning, .nonExpiringTokenWarning: return
        }
        loginState = .waiting(code: loginCode, url: loginURL)
        if loginCode != nil, let url = loginURL, !loginOpenedBrowser {
            loginOpenedBrowser = true
            gitHubAuth.openURL(url)
        }
    }

    func openLoginBrowser() {
        guard isShowingLogin, case let .waiting(_, loginURL?) = loginState else { return }
        loginOpenedBrowser = true
        gitHubAuth.openURL(loginURL)
    }

    func copyLoginDeviceCode() {
        guard isShowingLogin, case let .waiting(loginCode?, _) = loginState else { return }
        gitHubAuth.copyCode(loginCode)
    }
}
