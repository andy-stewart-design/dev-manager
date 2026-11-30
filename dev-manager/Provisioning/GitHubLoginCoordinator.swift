import Combine
import Foundation

/// Owns the complete local login lifetime independently of any provisioning sheet.
@MainActor
final class GitHubLoginCoordinator: ObservableObject {
    @Published private(set) var isBusy = false
    @Published private(set) var isTerminating = false
    @Published private(set) var cleanupUnconfirmed = false
    private(set) var terminating = false
    private var cleanupLatched = false
    private var publishing = false
    private var token: UUID?
    private var operationTask: Task<Void, Never>?
    private var reconciliationTask: Task<GitHubAuthStatus, Never>?

    private var managedReadTasks: [UUID: Task<Void, Never>] = [:]

    static let cleanupMessage = "Dev Manager could not confirm that its GitHub CLI subprocesses stopped. Sign-in and normal quit are blocked for this session. Check for and stop leftover GitHub CLI processes in Activity Monitor before force-quitting and reopening Dev Manager."

    var rejectionMessage: String? {
        if cleanupLatched { return Self.cleanupMessage }
        if terminating { return "Dev Manager is preparing to quit. Try again if quit is cancelled." }
        if token != nil { return "Another sign-in is in progress" }
        return nil
    }

    // @Published emits before storing. Never use its values for authorization,
    // and serialize notifications so nested mutations cannot overwrite newer state.
    private func publishState() {
        guard !publishing else { return }
        publishing = true
        defer { publishing = false }
        while true {
            if isBusy != (token != nil) { isBusy = token != nil }
            else if isTerminating != terminating { isTerminating = terminating }
            else if cleanupUnconfirmed != cleanupLatched { cleanupUnconfirmed = cleanupLatched }
            else { break }
        }
    }

    private func latchCleanupFailure() {
        cleanupLatched = true
        publishState()
    }

    func startRead<Value: Sendable>(operation: @escaping @Sendable () async -> Value,
                                    cleanupFailed: @escaping @MainActor (Value) -> Bool = { _ in false },
                                    update: @escaping @MainActor (Value) -> Void,
                                    cancelled: @escaping @MainActor () -> Void = {}) -> Task<Void, Never>? {
        guard !terminating, !cleanupLatched else { return nil }
        let id = UUID()
        let task = Task { [self] in
            defer { managedReadTasks[id] = nil }
            guard !Task.isCancelled, !terminating, !cleanupLatched else { cancelled(); return }
            let value = await operation()
            if cleanupFailed(value) { latchCleanupFailure() }
            guard !Task.isCancelled, !terminating else { cancelled(); return }
            update(value)
        }
        managedReadTasks[id] = task
        return task
    }

    /// Track discovery through quit just like account reads, but let its caller
    /// retain inspection/installer ownership until the subprocess has drained.
    func discover<Value: Sendable>(operation: @escaping @Sendable () async -> Value,
                                   cleanupFailed: @escaping @MainActor (Value) -> Bool) async -> Value? {
        guard !Task.isCancelled, !terminating else { return nil }
        let id = UUID()
        let task = Task { await operation() }
        let monitor = Task { [self] in
            defer { managedReadTasks[id] = nil }
            let value = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            if cleanupFailed(value) { latchCleanupFailure() }
        }
        managedReadTasks[id] = monitor
        await withTaskCancellationHandler { await monitor.value } onCancel: { task.cancel() }
        guard !task.isCancelled, !Task.isCancelled, !terminating else { return nil }
        return await task.value
    }

    enum Update {
        case preflight(GitHubAuthStatus)
        case blocked(String)
        case waiting
        case event(GitHubDeviceFlowEvent)
        case reportedWarnings(plaintext: Bool, nonExpiring: Bool)
        case verifying
        case completed(GitHubAuthStatus, GitHubAuthOperationResult, Bool)
        case finished
    }

    func tryStart(context: ProvisioningGitHubCLIContext, host: GitHubHostname,
                  inspect: @escaping @Sendable (ProvisioningGitHubCLIContext, String) async -> GitHubAuthStatus,
                  run: @escaping @Sendable (ProvisioningGitHubCLIContext, GitHubHostname, @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) async -> GitHubAuthOperationResult,
                  update: @escaping @MainActor (UUID, Update) -> Void) -> UUID? {
        guard rejectionMessage == nil else { return nil }
        let id = UUID()
        token = id
        operationTask = Task { [self] in
            defer {
                reconciliationTask = nil
                update(id, .finished)
                operationTask = nil
                token = nil
                publishState()
            }
            guard !Task.isCancelled, !terminating else { return }
            guard !cleanupLatched else { update(id, .blocked(Self.cleanupMessage)); return }
            let preflight = await inspect(context, host.value)
            if preflight.outcome == .unavailable(reason: .cleanupUnconfirmed) { latchCleanupFailure() }
            guard !Task.isCancelled, !terminating else { return }
            guard !cleanupLatched else { update(id, .blocked(Self.cleanupMessage)); return }
            guard preflight.host == host.value else {
                update(id, .blocked("Authentication status could not be verified.")); return
            }
            update(id, .preflight(preflight))
            guard !Task.isCancelled, !terminating else { return }
            var environment = preflight.environmentCredential
            if case let .authenticated(_, .environment(name)) = preflight.outcome { environment = name }
            if let environment {
                update(id, .blocked("The \(environment.rawValue) environment credential takes precedence. Sign-in is blocked; it was not changed.")); return
            }
            switch preflight.outcome {
            case let .authenticated(login, _):
                update(id, .blocked("Already signed in to \(host.value) as \(login). Existing credentials were not replaced.")); return
            case .notSignedIn, .invalidCredentials: break
            default:
                update(id, .blocked("Authentication status could not be verified. Check connectivity and try again.")); return
            }
            guard !cleanupLatched else { update(id, .blocked(Self.cleanupMessage)); return }
            update(id, .waiting)
            guard !Task.isCancelled, !terminating else { return }
            let result = await run(context, host) { event in
                Task { @MainActor [weak self] in
                    guard self?.token == id, self?.terminating == false else { return }
                    update(id, .event(event))
                }
            }
            if result.completion == .cleanupUnconfirmed { latchCleanupFailure() }
            guard !terminating else { return }
            update(id, .reportedWarnings(plaintext: result.warnedAboutPlaintextStorage,
                                         nonExpiring: result.warnedAboutNonExpiringToken))
            guard !terminating else { return }
            guard !cleanupLatched else { update(id, .blocked(Self.cleanupMessage)); return }
            update(id, .verifying)
            guard !terminating else { return }
            guard !cleanupLatched else { update(id, .blocked(Self.cleanupMessage)); return }
            // Unstructured but retained: dismiss must not cancel this read; quit must.
            let postTask = Task.detached { await inspect(context, host.value) }
            reconciliationTask = postTask
            let post = await postTask.value
            reconciliationTask = nil
            if post.outcome == .unavailable(reason: .cleanupUnconfirmed) { latchCleanupFailure() }
            guard !terminating else { return }
            guard !cleanupLatched else { update(id, .blocked(Self.cleanupMessage)); return }
            update(id, .completed(post, result, Task.isCancelled || result.completion == .cancelled))
        }
        publishState()
        return id
    }

    func cancelForOwnerToken(_ id: UUID) {
        guard token == id else { return }
        operationTask?.cancel()
    }

    func beginTermination() {
        guard !terminating else { return }
        terminating = true
        operationTask?.cancel()
        reconciliationTask?.cancel()
        for task in Array(managedReadTasks.values) { task.cancel() }
        publishState()
    }

    @discardableResult
    func cancelAndWait() async -> Bool {
        beginTermination()
        let reads = Array(managedReadTasks.values)
        await operationTask?.value
        for task in reads { await task.value }
        return !cleanupLatched
    }

    func resume() {
        guard !publishing, token == nil, managedReadTasks.isEmpty else { return }
        terminating = false
        publishState()
    }
}
