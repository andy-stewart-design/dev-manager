import Combine
import Darwin
import Darwin.membership
import Foundation
import AppKit

nonisolated enum ProvisioningAdminEligibility: Sendable {
    case checking, administrator, notAdministrator, unverified

    static func lookup() async -> Self {
        await Task.detached(priority: .userInitiated) {
            // Query macOS membership for the app account, not the inherited
            // process groups or the user currently at the console.
            let adminGID: gid_t = 80 // macOS built-in admin group
            var user = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            var group = user
            var isMember: Int32 = 0
            guard mbr_uid_to_uuid(geteuid(), &user) == 0,
                  mbr_gid_to_uuid(adminGID, &group) == 0,
                  mbr_check_membership(&user, &group, &isMember) == 0 else { return Self.unverified }
            return isMember == 1 ? Self.administrator : Self.notAdministrator
        }.value
    }
}

/// Host-facing work is kept behind small closures so model operation tests can
/// control completion without launching installers or probing the machine.
struct ProvisioningModelDependencies {
    typealias CommandLineToolsRequester = @Sendable (@escaping @Sendable (Int32) -> Void) throws -> Void
    typealias HomebrewDownloader = @Sendable (@escaping @Sendable @MainActor () -> Void) async throws -> URL
    typealias InstallationRecorder = @Sendable (String, ProvisioningProcessResult) -> ProvisioningInstallationLog.AppendResult

    let runGitHubLogin: @Sendable (ProvisioningGitHubCLIContext, GitHubHostname, @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) async -> GitHubAuthOperationResult
    let openLoginURL: @MainActor @Sendable (URL) -> Void
    let copyLoginCode: @MainActor @Sendable (String) -> Void
    let inspectGitHubAuth: @Sendable (ProvisioningGitHubCLIContext, String) async -> GitHubAuthStatus
    let inspectGitHubAuthSummary: @Sendable (ProvisioningGitHubCLIContext) async -> GitHubAuthSummary
    let adminEligibility: @Sendable () async -> ProvisioningAdminEligibility
    let inspect: @Sendable () async -> ProvisioningInspection
    let inspectTarget: @Sendable (ProvisioningCheck.ID) async -> ProvisioningTargetedInspection
    let requestCommandLineTools: CommandLineToolsRequester
    let downloadHomebrew: HomebrewDownloader
    let openHomebrewPackage: @MainActor @Sendable (URL) -> Bool
    let installGitHubCLI: @Sendable () async -> ProvisioningProcessResult
    let installGitHubDesktop: @Sendable () async -> ProvisioningProcessResult
    let recordInstallation: InstallationRecorder

    @MainActor
    init(
        runGitHubLogin: @escaping @Sendable (ProvisioningGitHubCLIContext, GitHubHostname, @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) async -> GitHubAuthOperationResult = { _, _, _ in .init(completion: .failed(.unavailable), warnedAboutPlaintextStorage: false) },
        openLoginURL: @escaping @MainActor @Sendable (URL) -> Void = { _ in },
        copyLoginCode: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        inspectGitHubAuth: (@Sendable (ProvisioningGitHubCLIContext, String) async -> GitHubAuthStatus)? = nil,
        inspectGitHubAuthSummary: @escaping @Sendable (ProvisioningGitHubCLIContext) async -> GitHubAuthSummary = { _ in .unsupported },
        adminEligibility: @escaping @Sendable () async -> ProvisioningAdminEligibility = { await ProvisioningAdminEligibility.lookup() },
        inspect: @escaping @Sendable () async -> ProvisioningInspection = { await ProvisioningInspector.inspect() },
        inspectTarget: @escaping @Sendable (ProvisioningCheck.ID) async -> ProvisioningTargetedInspection = { await ProvisioningInspector.inspect(target: $0) },
        requestCommandLineTools: CommandLineToolsRequester? = nil,
        downloadHomebrew: @escaping HomebrewDownloader = { try await HomebrewPackageInstaller.downloadPackage(onDownloadReady: $0) },
        openHomebrewPackage: @escaping @MainActor @Sendable (URL) -> Bool = { HomebrewPackageInstaller.openPackage($0) },
        installGitHubCLI: @escaping @Sendable () async -> ProvisioningProcessResult = { await ProvisioningGitHubCLIInstaller.install() },
        installGitHubDesktop: @escaping @Sendable () async -> ProvisioningProcessResult = { await ProvisioningGitHubDesktopInstaller.install() },
        recordInstallation: @escaping InstallationRecorder = { label, result in
            ProvisioningInstallationLog.append(commandLabel: label, result: result)
        }
    ) {
        self.runGitHubLogin = runGitHubLogin
        self.openLoginURL = openLoginURL
        self.copyLoginCode = copyLoginCode
        self.inspectGitHubAuth = inspectGitHubAuth ?? { _, host in
            GitHubAuthStatus(host: host, outcome: .unverified(reason: .unknownState), environmentCredential: nil)
        }
        self.inspectGitHubAuthSummary = inspectGitHubAuthSummary
        self.adminEligibility = adminEligibility
        self.inspect = inspect
        self.inspectTarget = inspectTarget
        self.requestCommandLineTools = requestCommandLineTools ?? Self.defaultCommandLineToolsRequester
        self.downloadHomebrew = downloadHomebrew
        self.openHomebrewPackage = openHomebrewPackage
        self.installGitHubCLI = installGitHubCLI
        self.installGitHubDesktop = installGitHubDesktop
        self.recordInstallation = recordInstallation
    }

    private static let defaultCommandLineToolsRequester: CommandLineToolsRequester = { completion in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["--install"]
        process.terminationHandler = { process in completion(process.terminationStatus) }
        try process.run()
    }
}

@MainActor
final class ProvisioningModel: ObservableObject {
    enum ToolPhase: Equatable {
        case preflight(UUID)
        case installing
        case reinspecting(UUID)
        case handoff
    }

    private enum InspectionPhase {
        case preflight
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

    let dependencies: ProvisioningModelDependencies
    @Published private(set) var gitHubAuthStatus: GitHubAuthStatus?
    @Published private(set) var isCheckingGitHubAuth = false
    @Published private(set) var gitHubAuthSummary: GitHubAuthSummary?
    private var gitHubAuthSummaryTask: Task<Void, Never>?
    @Published private(set) var isCheckingGitHubAuthSummary = false
    private var gitHubAuthSummaryGeneration = UUID()
    private var gitHubAuthTask: Task<Void, Never>?
    private var gitHubAuthGeneration = UUID()
    @Published private(set) var selectedAuthHost = "github.com"
    @Published var isShowingLogin = false
    @Published var loginHostInput = "github.com"
    enum LoginState: Equatable {
        case entry(error: Bool), preflight, waiting(code: String?, url: URL?), verifying
        case blocked(String), success(login: String), error(String), cancelled
        case verifiedAfterAttempt(login: String, source: GitHubCredentialSource, reason: String)
    }
    @Published private(set) var loginState: LoginState = .entry(error: false)
    @Published private(set) var loginCodeCopied = false
    @Published private(set) var plaintextWarningHosts: Set<String> = []
    @Published private(set) var nonExpiringWarningHosts: Set<String> = []
    let loginCoordinator: GitHubLoginCoordinator
    private let homebrewInstalls: HomebrewInstallCoordinator
    private var loginCoordinatorSubscription: AnyCancellable?
    private var loginCode: String?
    private var loginURL: URL?
    private var loginOpenedBrowser = false

    @Published private(set) var operationState: OperationState?
    @Published private(set) var checks: [ProvisioningCheck] = []
    @Published private(set) var installationLogURL: URL? = ProvisioningInstallationLog.existingLogURL()
    @Published private(set) var installationFailureLogURL: URL?
    @Published private(set) var installationLogWarning: String?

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

    @Published private(set) var messagePresentation: MessagePresentation?
    @Published var isShowingToolConsent = false

    @Published private(set) var hasCompletedCheck = false
    @Published private(set) var hasLoadedInitialInspection = false
    @Published private(set) var commandLineToolsRequestNeedsCheck = false
    @Published private(set) var homebrewHandoffNeedsCheck = false

    // These computed properties preserve the view-facing API while deriving
    // status from the single operation state above.
    var activeToolID: ProvisioningCheck.ID? {
        guard case let .tool(_, target, _) = operationState else { return nil }
        return target
    }

    var activeInspectionID: UUID? {
        switch operationState {
        case let .inspection(token, _): return token
        case let .tool(_, _, phase):
            switch phase {
            case let .preflight(token), let .reinspecting(token): return token
            case .installing, .handoff: return nil
            }
        case .githubLogin, nil: return nil
        }
    }

    var activeInspectionTargetID: ProvisioningCheck.ID? {
        switch operationState {
        case let .inspection(_, target): return target
        case let .tool(_, target, phase):
            switch phase {
            case .preflight, .reinspecting: return target
            case .installing, .handoff: return nil
            }
        case .githubLogin, nil: return nil
        }
    }

    var isChecking: Bool { activeInspectionID != nil }
    var isRequestingCommandLineTools: Bool {
        if case .tool(_, target: .developerTools, _) = operationState { return true }
        return false
    }
    var isDownloadingHomebrew: Bool {
        if case .tool(_, target: .homebrew, _) = operationState { return true }
        return false
    }
    var isInstallingGitHubCLI: Bool {
        guard case let .tool(_, target, _) = operationState else { return false }
        return target == .githubCLI
    }
    private(set) var githubCLIContext: ProvisioningGitHubCLIContext? = nil

    let managedStore: ManagedStoreOperations?
    let managedStoreIssue: String?

    @MainActor
    init(dependencies: ProvisioningModelDependencies? = nil, loginCoordinator: GitHubLoginCoordinator? = nil,
         homebrewInstalls: HomebrewInstallCoordinator? = nil,
         managedStore: ManagedStoreOperations? = nil, managedStoreIssue: String? = nil) {
        self.managedStore = managedStore
        self.managedStoreIssue = managedStoreIssue
        self.loginCoordinator = loginCoordinator ?? GitHubLoginCoordinator()
        self.homebrewInstalls = homebrewInstalls ?? HomebrewInstallCoordinator()
        self.dependencies = dependencies ?? ProvisioningModelDependencies(runGitHubLogin: { context, host, event in
            await GitHubAuthOperation.run(using: context, hostname: host, onEvent: event)
        }, openLoginURL: { _ = NSWorkspace.shared.open($0) }, copyLoginCode: { code in
            NSPasteboard.general.clearContents()
            _ = NSPasteboard.general.setString(code, forType: .string)
        }, inspectGitHubAuth: { context, host in
            await GitHubAuthService.status(using: context, hostname: host)
        }, inspectGitHubAuthSummary: { context in
            await GitHubAuthService.summary(using: context)
        })
        loginCoordinatorSubscription = self.loginCoordinator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    @Published private var adminEligibility: ProvisioningAdminEligibility = .checking
    private var adminEligibilityRequest: UUID?

    func refreshAdminEligibilityOnOpen() async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        adminEligibilityRequest = request
        adminEligibility = .checking
        let eligibility = await dependencies.adminEligibility()
        guard !Task.isCancelled, adminEligibilityRequest == request else { return }
        adminEligibility = eligibility
    }

    var supportedEnvironmentIssue: String? {
        var issues: [String] = []
        if !Self.isAppleSilicon { issues.append("this is not an Apple Silicon process") }
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15 { issues.append("macOS 15 or later is required") }
        switch adminEligibility {
        case .checking: issues.append("administrator membership is being checked")
        case .administrator: break
        case .notAdministrator: issues.append("the app’s user account is not an administrator")
        case .unverified: issues.append("administrator membership could not be verified")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }

    private func showProgress(_ text: String) { messagePresentation = .progress(text) }
    private func showError(_ text: String) { messagePresentation = .error(text) }
    private func clearMessage() { messagePresentation = nil }

    var isSupportedEnvironment: Bool { supportedEnvironmentIssue == nil }
    var isBusy: Bool {
        operationState != nil || isShowingLogin || isShowingToolConsent
    }

    enum ToolRowAction: Equatable {
        case none
        case install(label: String, reason: String, enabled: Bool)
        case check(label: String, reason: String, enabled: Bool)
        case progress(String)

        var label: String? {
            switch self {
            case .none, .progress: return nil
            case let .install(label, _, _), let .check(label, _, _): return label
            }
        }

        var reason: String? {
            switch self {
            case .none: return nil
            case let .install(_, reason, _), let .check(_, reason, _), let .progress(reason): return reason
            }
        }

        var isEnabled: Bool {
            switch self {
            case let .install(_, _, enabled): return enabled
            case let .check(_, _, enabled): return enabled
            case .none, .progress: return false
            }
        }
    }

    var developerToolsReady: Bool {
        checks.first(where: { $0.id == .developerTools })?.state.isReady == true
    }

    func rowAction(for id: ProvisioningCheck.ID) -> ToolRowAction {
        if let activeToolID {
            if activeToolID == id { return .progress(progressLabel(for: id)) }
            return disabledAction(for: id)
        }
        if let target = activeInspectionTargetID {
            if target == id { return .progress("Checking \(id.title)…") }
            return disabledAction(for: id)
        }
        if isChecking || activeInspectionID != nil {
            return disabledAction(for: id)
        }
        if isBusy {
            return disabledAction(for: id)
        }
        if id == .developerTools, commandLineToolsRequestNeedsCheck {
            return .check(label: "Check installation", reason: "Apple's installer was opened. Finish or cancel it, then verify the actual installation.", enabled: true)
        }
        if id == .homebrew, homebrewHandoffNeedsCheck {
            return .check(label: "Check installation", reason: "Homebrew Installer was opened. Finish or cancel it, then verify the actual installation.", enabled: true)
        }

        guard let state = state(for: id) else {
            return .install(label: "Install", reason: "Check the machine before installing this tool.", enabled: false)
        }
        switch state {
        case .ready:
            return .none
        case let .attention(detail):
            return .check(label: "Check again", reason: detail, enabled: true)
        case let .waiting(detail):
            return .check(label: "Check installation", reason: detail, enabled: true)
        case .checking:
            return .progress("Checking the current machine state…")
        case let .missing(detail), let .unverified(detail):
            let prerequisite = prerequisiteReason(for: id)
            let eligible = isSupportedEnvironment && hasCompletedCheck && prerequisite == nil && isInstallableMissing(id)
            return .install(label: "Install", reason: eligible ? detail : (prerequisite ?? detail), enabled: eligible)
        }
    }

    private func disabledAction(for id: ProvisioningCheck.ID) -> ToolRowAction {
        guard let state = state(for: id) else {
            return .install(label: "Install", reason: "Another setup operation is in progress.", enabled: false)
        }
        switch state {
        case .ready:
            return .none
        case let .attention(detail):
            return .check(label: "Check again", reason: "Another setup operation is in progress. \(detail)", enabled: false)
        case let .waiting(detail):
            return .check(label: "Check installation", reason: "Another setup operation is in progress. \(detail)", enabled: false)
        default:
            return .install(label: "Install", reason: "Another setup operation is in progress.", enabled: false)
        }
    }

    private func progressLabel(for id: ProvisioningCheck.ID) -> String {
        switch id {
        case .developerTools: return "Requesting Apple's installer…"
        case .homebrew: return "Opening Homebrew Installer…"
        case .githubCLI, .githubDesktop: return "Installing \(id.title)…"
        }
    }

    private func isInstallableMissing(_ id: ProvisioningCheck.ID) -> Bool {
        switch id {
        case .developerTools: return state(for: id)?.isMissing == true && !commandLineToolsRequestNeedsCheck
        case .homebrew: return state(for: id)?.isMissing == true && !homebrewHandoffNeedsCheck && developerToolsReady
        case .githubCLI, .githubDesktop: return state(for: id)?.isMissing == true
        }
    }

    private func prerequisiteReason(for id: ProvisioningCheck.ID) -> String? {
        guard isSupportedEnvironment else { return supportedEnvironmentIssue.map { "This action is unavailable: \($0)." } }
        guard hasCompletedCheck else { return "Check installation before installing a tool." }
        switch id {
        case .githubCLI, .githubDesktop:
            guard !homebrewInstalls.terminating else { return "Dev Manager is preparing to quit." }
            guard developerToolsReady, state(for: .homebrew)?.isReady == true else {
                return "Install and verify Apple developer tools and Homebrew first."
            }
        case .developerTools:
            break
        case .homebrew:
            if !developerToolsReady { return "Install and verify Apple developer tools first." }
        }
        return nil
    }

    var canRequestCommandLineTools: Bool {
        hasCompletedCheck && isSupportedEnvironment && !isBusy && !commandLineToolsRequestNeedsCheck &&
            checks.first(where: { $0.id == .developerTools })?.state.isMissing == true
    }

    var canRequestHomebrew: Bool {
        hasCompletedCheck && isSupportedEnvironment && !isBusy && developerToolsReady &&
            !homebrewHandoffNeedsCheck && homebrewMissing
    }

    var canInstallGitHubCLI: Bool {
        canInstallGitHubTool(.githubCLI)
    }

    var canInstallGitHubDesktop: Bool {
        canInstallGitHubTool(.githubDesktop)
    }

    private func canInstallGitHubTool(_ id: ProvisioningCheck.ID) -> Bool {
        !isBusy && prerequisiteReason(for: id) == nil && isInstallableMissing(id)
    }

    private var homebrewMissing: Bool { homebrewState?.isMissing == true }
    private var homebrewState: ProvisioningCheck.State? { state(for: .homebrew) }
    private func state(for id: ProvisioningCheck.ID) -> ProvisioningCheck.State? {
        checks.first(where: { $0.id == id })?.state
    }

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
        guard let inspection = await loginCoordinator.discover(operation: dependencies.inspect, cleanupFailed: { $0.githubCLICleanupUnconfirmed }) else { return }
        guard !Task.isCancelled, ownsInspection(operationID, target: nil) else { return }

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
        guard hasLoadedInitialInspection, operationState == nil, !isBusy else { return }

        let operationID = UUID()
        operationState = .inspection(token: operationID, target: id)
        defer { finishInspection(operationID) }
        showProgress("Checking \(id.title)…")

        // Cancellation does not release ownership until the inspection drains.
        guard let inspection = await inspectToolSnapshot(id) else { return }
        guard !Task.isCancelled, ownsInspection(operationID, target: id) else { return }
        apply(inspection, for: id)
        if id == .developerTools { commandLineToolsRequestNeedsCheck = false }
        if id == .homebrew { homebrewHandoffNeedsCheck = false }
        clearMessage()
    }

    var canRefreshGitHubAuth: Bool {
        hasLoadedInitialInspection && !isBusy && loginCoordinator.rejectionMessage == nil
    }

    func rediscoverGitHubCLIAndRefreshAuth() async {
        guard canRefreshGitHubAuth else { return }
        await checkTool(.githubCLI)
    }

    private func inspectToolSnapshot(_ id: ProvisioningCheck.ID) async -> ProvisioningTargetedInspection? {
        let inspect = dependencies.inspectTarget
        guard id == .githubCLI else { return await inspect(id) }
        return await loginCoordinator.discover(operation: { await inspect(id) }, cleanupFailed: { $0.githubCLICleanupUnconfirmed })
    }

    /// Account inspection is independent of local readiness and installer ownership.
    func refreshGitHubAuthStatus() {
        if githubCLIContext == nil || state(for: .githubCLI)?.isReady != true {
            invalidateGitHubAuthSummary()
            gitHubAuthTask?.cancel()
            gitHubAuthGeneration = UUID()
            gitHubAuthStatus = nil
            isCheckingGitHubAuth = false
        }
        guard !isShowingLogin, operationState.map({ if case .githubLogin = $0 { return true }; return false }) != true else { return }
        invalidateGitHubAuthSummary()
        gitHubAuthTask?.cancel()
        let generation = UUID()
        gitHubAuthGeneration = generation
        guard let context = githubCLIContext, state(for: .githubCLI)?.isReady == true else {
            gitHubAuthStatus = nil
            isCheckingGitHubAuth = false
            return
        }
        let host = selectedAuthHost
        let inspect = dependencies.inspectGitHubAuth
        gitHubAuthStatus = GitHubAuthStatus(host: host, outcome: .checking, environmentCredential: nil)
        isCheckingGitHubAuth = true
        gitHubAuthTask = loginCoordinator.startRead(operation: { await inspect(context, host) }, cleanupFailed: { $0.outcome == .unavailable(reason: .cleanupUnconfirmed) }, update: { [weak self] status in
            guard let self,
                  self.gitHubAuthGeneration == generation,
                  self.githubCLIContext == context, self.selectedAuthHost == host, status.host == host else { return }
            self.gitHubAuthStatus = status
            self.isCheckingGitHubAuth = false
            self.gitHubAuthTask = nil
            self.startGitHubAuthSummary(context: context, host: host)
        }, cancelled: { [weak self] in
            guard let self, self.gitHubAuthGeneration == generation else { return }
            if self.selectedAuthHost == host, self.gitHubAuthStatus?.host == host,
               self.gitHubAuthStatus?.outcome == .checking {
                self.gitHubAuthStatus = GitHubAuthStatus(host: host, outcome: .unverified(reason: .unknownState), environmentCredential: nil)
            }
            self.isCheckingGitHubAuth = false
            self.gitHubAuthTask = nil
        })
        if gitHubAuthTask == nil {
            if gitHubAuthGeneration == generation, selectedAuthHost == host,
               gitHubAuthStatus?.host == host, gitHubAuthStatus?.outcome == .checking {
                gitHubAuthStatus = GitHubAuthStatus(host: host, outcome: .unverified(reason: .unknownState), environmentCredential: nil)
            }
            isCheckingGitHubAuth = false
        }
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
        let inspect = dependencies.inspectGitHubAuthSummary
        isCheckingGitHubAuthSummary = true
        gitHubAuthSummaryTask = loginCoordinator.startRead(operation: { await inspect(context) }, cleanupFailed: { $0 == .cleanupUnconfirmed }, update: { [weak self] summary in
            guard let self, self.gitHubAuthSummaryGeneration == generation,
                  self.githubCLIContext == context, self.selectedAuthHost == host,
                  self.state(for: .githubCLI)?.isReady == true else { return }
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

    var canPresentLogin: Bool {
        guard !isBusy, loginCoordinator.rejectionMessage == nil, let context = githubCLIContext,
              state(for: .githubCLI)?.isReady == true else { return false }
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
        loginCode = nil
        loginURL = nil
        if case let .githubLogin(token) = operationState { loginCoordinator.cancelForOwnerToken(token) }
    }

    func continueLogin() {
        guard isShowingLogin, operationState == nil, let context = githubCLIContext,
              state(for: .githubCLI)?.isReady == true else { return }
        guard let host = try? GitHubHostname(loginHostInput) else {
            loginState = .entry(error: true); return
        }
        guard let token = loginCoordinator.tryStart(context: context, host: host,
            inspect: dependencies.inspectGitHubAuth, run: dependencies.runGitHubLogin,
            update: { [weak self] token, update in
                self?.handleLoginUpdate(update, token: token, context: context, host: host)
            }) else {
            if isShowingLogin { loginState = .blocked(loginCoordinator.rejectionMessage ?? "Sign-in could not be started. Try again.") }
            return
        }
        invalidateGitHubAuthSummary()
        selectedAuthHost = host.value
        loginHostInput = host.value
        gitHubAuthTask?.cancel()
        gitHubAuthTask = nil
        gitHubAuthGeneration = UUID()
        isCheckingGitHubAuth = false
        gitHubAuthStatus = nil
        loginCode = nil; loginURL = nil; loginCodeCopied = false; loginOpenedBrowser = false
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
        case let .event(event): receiveLoginEvent(event, token: token, context: context, host: host)
        case .verifying:
            loginCodeCopied = false
            if isShowingLogin { loginState = .verifying }
        case let .reportedWarnings(plaintext, nonExpiring):
            if plaintext { plaintextWarningHosts.insert(host.value) }
            if nonExpiring { nonExpiringWarningHosts.insert(host.value) }
        case let .completed(post, result, cancelled):
            let reason: String?
            if cancelled { reason = GitHubLoginFailure.cancelled.localizedDescription }
            else {
                switch result.completion {
                case let .failed(failure): reason = failure.localizedDescription
                case .exited(0): reason = nil
                case .exited: reason = GitHubLoginFailure.processFailed.localizedDescription
                case .cleanupUnconfirmed: reason = GitHubLoginCoordinator.cleanupMessage
                case .cancelled: reason = GitHubLoginFailure.cancelled.localizedDescription
                }
            }
            if post.host == host.value { gitHubAuthStatus = post }
            guard isShowingLogin else { return }
            if post.host == host.value, case let .authenticated(login, source) = post.outcome {
                if let reason {
                    loginState = .verifiedAfterAttempt(login: login, source: source, reason: reason)
                } else if case .environment = source {
                    loginState = .verifiedAfterAttempt(login: login, source: source, reason: "The GitHub CLI sign-in command exited successfully.")
                } else {
                    loginState = .success(login: login)
                }
            } else if cancelled {
                loginState = .cancelled
            } else {
                loginState = .error([reason, "Authentication was not verified."].compactMap { $0 }.joined(separator: " "))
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
            loginCode = nil; loginURL = nil; loginCodeCopied = false
            if !loginCoordinator.terminating, state(for: .githubCLI)?.isReady == true {
                startGitHubAuthSummary(context: context, host: host.value)
            }
        }
    }

    private func ownsLogin(_ token: UUID, context: ProvisioningGitHubCLIContext, host: GitHubHostname) -> Bool {
        operationState == .githubLogin(token: token) && githubCLIContext == context && selectedAuthHost == host.value
    }

    private func receiveLoginEvent(_ event: GitHubDeviceFlowEvent, token: UUID, context: ProvisioningGitHubCLIContext, host: GitHubHostname) {
        guard ownsLogin(token, context: context, host: host), isShowingLogin,
              case .waiting = loginState else { return }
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
            dependencies.openLoginURL(url)
        }
    }

    func openLoginBrowser() {
        guard isShowingLogin, case .waiting = loginState, let loginURL else { return }
        loginOpenedBrowser = true
        dependencies.openLoginURL(loginURL)
    }
    func copyLoginDeviceCode() {
        guard isShowingLogin, case .waiting = loginState, let loginCode else { return }
        dependencies.copyLoginCode(loginCode)
    }

    private func apply(_ inspection: ProvisioningTargetedInspection, for target: ProvisioningCheck.ID) {
        let returned = Dictionary(uniqueKeysWithValues: inspection.checks.map { ($0.id, $0) })
        checks = checks.map { returned[$0.id] ?? $0 }
        if target == .githubCLI {
            githubCLIContext = inspection.githubCLIContext
            refreshGitHubAuthStatus()
        }
    }

    func requestCommandLineTools() async {
        guard canRequestCommandLineTools else { return }
        let operationID = UUID()
        operationState = .tool(token: operationID, target: .developerTools, phase: .preflight(UUID()))
        guard await inspectTarget(.developerTools, operationID: operationID, phase: .preflight) else {
            finishToolOperation(.developerTools, operationID: operationID)
            return
        }
        guard ownsTool(.developerTools, operationID: operationID), state(for: .developerTools)?.isMissing == true else {
            finishToolOperation(.developerTools, operationID: operationID)
            showError("Apple developer tools changed while setup was waiting; no installer was opened. Check installation again.")
            return
        }
        operationState = .tool(token: operationID, target: .developerTools, phase: .handoff)
        commandLineToolsRequestNeedsCheck = true
        setDeveloperToolsState(.waiting("Apple's installer dialog was requested. Finish or cancel it, then press Check installation; opening the dialog is not completion."))
        showProgress("Requesting Apple's Command Line Tools installer dialog…")

        do {
            try dependencies.requestCommandLineTools { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self, self.ownsTool(.developerTools, operationID: operationID) else { return }
                    self.finishToolOperation(.developerTools, operationID: operationID)
                    if status == 0 {
                        self.clearMessage()
                    } else {
                        self.showError("Could not request Apple's Command Line Tools installer (status \(status)). Press Check installation before retrying.")
                    }
                }
            }
        } catch {
            guard ownsTool(.developerTools, operationID: operationID) else { return }
            finishToolOperation(.developerTools, operationID: operationID)
            showError("Could not request Apple's Command Line Tools installer: \(error.localizedDescription)")
        }
    }

    func downloadAndOpenHomebrewPackage() async {
        guard canRequestHomebrew else { return }
        let operationID = UUID()
        operationState = .tool(token: operationID, target: .homebrew, phase: .preflight(UUID()))
        defer { finishToolOperation(.homebrew, operationID: operationID) }
        guard await inspectTarget(.homebrew, operationID: operationID, phase: .preflight) else {
            finishToolOperation(.homebrew, operationID: operationID)
            return
        }
        guard ownsTool(.homebrew, operationID: operationID), state(for: .homebrew)?.isMissing == true else {
            finishToolOperation(.homebrew, operationID: operationID)
            showError("Homebrew changed while setup was waiting; no package was opened. Check installation again.")
            return
        }
        operationState = .tool(token: operationID, target: .homebrew, phase: .handoff)
        homebrewHandoffNeedsCheck = true
        setHomebrewState(.waiting("Preparing the official Homebrew.pkg; installation is not complete."))
        showProgress("Looking up the latest official Homebrew.pkg…")

        do {
            let packageURL = try await withTaskCancellationHandler {
                try await dependencies.downloadHomebrew { [weak self] in
                    guard let self, self.ownsTool(.homebrew, operationID: operationID) else { return }
                    self.showProgress("Downloading Homebrew.pkg from Homebrew's official release…")
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.finishToolOperation(.homebrew, operationID: operationID)
                }
            }
            guard !Task.isCancelled, ownsTool(.homebrew, operationID: operationID), dependencies.openHomebrewPackage(packageURL) else {
                if ownsTool(.homebrew, operationID: operationID) { throw HomebrewProvisioningError.couldNotOpenInstaller }
                return
            }
            guard ownsTool(.homebrew, operationID: operationID) else { return }
            setHomebrewState(.waiting("Homebrew.pkg was opened in macOS Installer. Finish or cancel it, then press Check installation; opening it is not success."))
            clearMessage()
        } catch {
            guard !Task.isCancelled, ownsTool(.homebrew, operationID: operationID) else { return }
            setHomebrewState(.attention("Homebrew handoff failed: \(error.localizedDescription)"))
            showError("Homebrew handoff failed: \(error.localizedDescription) Press Check installation before retrying.")
        }
        finishToolOperation(.homebrew, operationID: operationID)
    }

    func installTool(_ id: ProvisioningCheck.ID) async {
        // The consent dialog owns this transition; release its UI lock before
        // the existing eligibility guards run.
        isShowingToolConsent = false
        switch id {
        case .developerTools:
            await requestCommandLineTools()
        case .homebrew:
            await downloadAndOpenHomebrewPackage()
        case .githubCLI:
            await installGitHubCLI()
        case .githubDesktop:
            await installGitHubDesktop()
        }
    }

    func installGitHubCLI() async {
        await installGitHubTool(.githubCLI, command: ProvisioningGitHubCLIInstaller.installLabel,
                                install: dependencies.installGitHubCLI)
    }

    func installGitHubDesktop() async {
        await installGitHubTool(.githubDesktop, command: ProvisioningGitHubDesktopInstaller.installLabel,
                                install: dependencies.installGitHubDesktop)
    }

    private func installGitHubTool(_ id: ProvisioningCheck.ID, command: String,
                                   install: @Sendable () async -> ProvisioningProcessResult) async {
        guard canInstallGitHubTool(id) else { return }
        guard homebrewInstalls.begin() else {
            showError("Another Homebrew install is in progress. Wait for it to finish, then try again.")
            return
        }
        defer { homebrewInstalls.finish() }
        let operationID = UUID()
        operationState = .tool(token: operationID, target: id, phase: .preflight(UUID()))
        installationFailureLogURL = nil
        defer { finishToolOperation(id, operationID: operationID) }

        guard await inspectTarget(id, operationID: operationID, phase: .preflight),
              ownsTool(id, operationID: operationID), let targetState = state(for: id) else { return }
        if targetState.isReady {
            showProgress("\(id.title) is already installed; no change was made.")
            return
        }
        if id == .githubDesktop, targetState.isMissing {
            // Recheck prerequisites without refreshing CLI discovery or auth.
            for prerequisite in [ProvisioningCheck.ID.developerTools, .homebrew] {
                if homebrewInstalls.terminating { break }
                guard await inspectTarget(id, operationID: operationID, phase: .preflight, checking: prerequisite) else { return }
            }
        }
        guard !homebrewInstalls.terminating, !Task.isCancelled else { clearMessage(); return }
        guard state(for: id)?.isMissing == true, prerequisiteReason(for: id) == nil else {
            showError("\(id.title) needs attention or Apple developer tools and Homebrew are not ready. No change was made.")
            return
        }

        operationState = .tool(token: operationID, target: id, phase: .installing)
        showProgress("Installing \(id.title) through /opt/homebrew/bin/brew…")
        let result = await install()
        guard !Task.isCancelled, ownsTool(id, operationID: operationID) else { return }
        recordInstallationResult(result, label: command)
        guard await inspectTarget(id, operationID: operationID, phase: .reinspecting),
              ownsTool(id, operationID: operationID) else { return }
        if result.succeeded, state(for: id)?.isReady == true {
            clearMessage()
        } else if result.succeeded {
            showError("\(id.title) did not become usable after installation. No further action was taken.")
        } else {
            showError("\(id.title) installation failed: \(result.failureDescription(for: command, timeout: ProvisioningConfiguration.installTimeout)). Review the installation log and Check again.")
        }
    }

    private func recordInstallationResult(_ result: ProvisioningProcessResult, label: String) {
        switch dependencies.recordInstallation(label, result) {
        case let .wrote(url):
            installationLogURL = url
            installationLogWarning = nil
            installationFailureLogURL = result.succeeded ? nil : url
        case let .failed(detail):
            installationLogWarning = "Installation diagnostics could not be written: \(detail)"
            installationFailureLogURL = nil
        }
    }

    private func inspectTarget(_ id: ProvisioningCheck.ID, operationID: UUID, phase: InspectionPhase,
                               checking checkID: ProvisioningCheck.ID? = nil) async -> Bool {
        guard ownsTool(id, operationID: operationID) else { return false }
        let inspectionToken = UUID()
        switch phase {
        case .preflight:
            operationState = .tool(token: operationID, target: id, phase: .preflight(inspectionToken))
        case .reinspecting:
            operationState = .tool(token: operationID, target: id, phase: .reinspecting(inspectionToken))
        }
        let inspectedID = checkID ?? id
        showProgress("Checking \(inspectedID.title)…")
        // Keep the parent tool operation while this inspection drains.
        guard let inspection = await inspectToolSnapshot(inspectedID) else { return false }
        guard !Task.isCancelled, ownsToolInspection(id, operationID: operationID, inspectionToken: inspectionToken) else { return false }
        if id == .githubDesktop, !inspection.checks.contains(where: { $0.id == inspectedID }) {
            showError("Could not verify \(inspectedID.title). Check installation again.")
            return false
        }
        apply(inspection, for: inspectedID)
        operationState = .tool(token: operationID, target: id, phase: .installing)
        return true
    }

    private func ownsTool(_ id: ProvisioningCheck.ID, operationID: UUID) -> Bool {
        guard case let .tool(token, target, _) = operationState else { return false }
        return token == operationID && target == id
    }

    private func ownsToolInspection(_ id: ProvisioningCheck.ID, operationID: UUID, inspectionToken: UUID) -> Bool {
        guard case let .tool(token, target, phase) = operationState else { return false }
        switch phase {
        case let .preflight(token: current), let .reinspecting(token: current):
            return token == operationID && target == id && current == inspectionToken
        case .installing, .handoff:
            return false
        }
    }

    private func ownsInspection(_ operationID: UUID, target: ProvisioningCheck.ID?) -> Bool {
        guard case let .inspection(token, currentTarget) = operationState else { return false }
        return token == operationID && currentTarget == target
    }

    private func finishInspection(_ operationID: UUID) {
        guard case let .inspection(token, _) = operationState, token == operationID else { return }
        operationState = nil
    }

    private func finishToolOperation(_ id: ProvisioningCheck.ID, operationID: UUID) {
        guard ownsTool(id, operationID: operationID) else { return }
        operationState = nil
    }

    private func setHomebrewState(_ state: ProvisioningCheck.State) {
        guard checks.contains(where: { $0.id == .homebrew }) else { return }
        checks = checks.map { $0.id == .homebrew ? ProvisioningCheck(id: .homebrew, state: state) : $0 }
    }

    private func setDeveloperToolsState(_ state: ProvisioningCheck.State) {
        guard checks.contains(where: { $0.id == .developerTools }) else { return }
        checks = checks.map { $0.id == .developerTools ? ProvisioningCheck(id: .developerTools, state: state) : $0 }
    }

    private static var isAppleSilicon: Bool {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { bytes in
            String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0")) == "arm64"
        }
    }
}
