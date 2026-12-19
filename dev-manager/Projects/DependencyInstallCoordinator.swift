import Combine
import Foundation

/// Owns the install lifecycle. ProjectWorkflow keeps the returned tasks in the
/// same per-project slot as setup and Git operations so Quit can join all work.
@MainActor
final class DependencyInstallCoordinator: ObservableObject {
    struct Disclosure {
        let id = UUID()
        fileprivate let review: DependencyInstall.Review
        var command: ManagedToolchain.DependencyInstallCommand { review.command }
        var folder: URL { review.folder }
        var scope: WorkspaceScope { review.scope }
    }

    enum State {
        case reviewing
        case approval(Disclosure)
        case preparing
        case installing(ProvisioningTerminalInput)
        case cancelling
        case cancelledBeforeStart
        case notStarted(String)
        case completed(DependencyInstall.Result, message: String)
        case unresolved(String, scope: WorkspaceScope)

        static func finished(_ outcome: DependencyInstall.Outcome) -> Self {
            if outcome.requiresRetainedClaim { return .unresolved(outcome.message, scope: outcome.scope) }
            guard outcome.process.didStart else {
                return outcome.cancelled ? .cancelledBeforeStart : .notStarted(outcome.message)
            }
            if outcome.cancelled { return .completed(.cancelled, message: outcome.message) }
            return .completed(outcome.succeeded ? .succeeded : .failed, message: outcome.message)
        }

        var requiresRetainedClaim: Bool {
            if case .unresolved = self { return true }
            return false
        }

        var terminalInput: ProvisioningTerminalInput? {
            guard case .installing(let input) = self else { return nil }
            return input
        }

        /// Only a process that actually started and finished cleanup belongs in history.
        var completedResult: DependencyInstall.Result? {
            guard case .completed(let result, _) = self else { return nil }
            return result
        }
    }

    enum FollowUp {
        case none
        case refreshTools
        case invalidateTools
    }

    @Published private(set) var states: [UUID: State] = [:]
    private let backend: DependencyInstall?
    private let workspaces: WorkspaceOperations
    private let output: ProjectOutputHistory
    private var history: DependencyInstallHistory

    init(backend: DependencyInstall?, workspaces: WorkspaceOperations, output: ProjectOutputHistory, settingsURL: URL) {
        self.backend = backend
        self.workspaces = workspaces
        self.output = output
        history = DependencyInstallHistory(settingsURL: settingsURL)
    }

    func canReview(_ project: VerifiedProject) -> Bool {
        backend != nil && project.snapshot.inspection.metadata.recognized
    }

    func hasApproval(for id: UUID) -> Bool {
        if case .approval = states[id] { return true }
        return false
    }

    func requestReview(_ project: VerifiedProject, completion: @escaping (FollowUp) -> Void) -> Task<Void, Never>? {
        guard let backend else { return nil }
        let id = project.snapshot.project.id
        states[id] = .reviewing
        return Task {
            do {
                let review = try await backend.review(project)
                try Task.checkCancellation()
                states[id] = .approval(Disclosure(review: review))
                completion(.none)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                states[id] = cancelled ? .cancelledBeforeStart : .notStarted(error.localizedDescription)
                completion(cancelled ? .none : .refreshTools)
            }
        }
    }

    func decline(projectID id: UUID, approvalID: UUID) {
        guard case .approval(let disclosure) = states[id], disclosure.id == approvalID else { return }
        states[id] = .cancelledBeforeStart
    }

    /// Match the displayed approval and claim the workspace before yielding.
    func confirm(projectID id: UUID, approvalID: UUID,
                 completion: @escaping (FollowUp) -> Void) -> Task<Void, Never>? {
        guard let backend, case .approval(let disclosure) = states[id], disclosure.id == approvalID else { return nil }
        let review = disclosure.review
        let owner = UUID()
        do {
            try backend.validateApproval(review)
            try workspaces.claimDependencyInstall(projectID: id, scope: review.scope, owner: owner)
        } catch {
            states[id] = .notStarted(error.localizedDescription)
            if (error as? ManagedStoreError) == .stale { completion(.refreshTools) }
            return nil
        }
        states[id] = .preparing
        return Task {
            let result = await execute(review, backend: backend, owner: owner)
            let followUp = finish(result, review: review, owner: owner)
            completion(followUp)
        }
    }

    private func execute(_ review: DependencyInstall.Review, backend: DependencyInstall, owner: UUID) async -> State {
        let id = review.projectID
        let buffer = output.buffer(for: id)
        let inbox = makeInbox(buffer: buffer, owner: owner)
        var dispatched = false
        // Drain the display before releasing the workspace. Dispatch alone
        // doesn't establish that the command started or belongs in history.
        defer { if dispatched { inbox.finish() } }
        do {
            try Task.checkCancellation()
            let result = try await backend.execute(approved: review, checkClaim: { projectID, scope in
                try await self.workspaces.check(projectID: projectID, scope: scope, owner: owner)
            }, onDispatch: {
                dispatched = true
                buffer.begin("[INSTALL] \(review.command.outputCommand)", operationID: owner)
                states[id] = .installing(review.terminalInput)
            }, onOutput: { stream, data in
                inbox.enqueue(stream: stream == .stdout ? .stdout : .stderr, data: data, eof: false)
            })
            return .finished(result)
        } catch {
            if (error as? ManagedStoreError) == .cleanupUnconfirmed {
                return .unresolved(error.localizedDescription, scope: review.scope)
            }
            if Task.isCancelled || error is CancellationError { return .cancelledBeforeStart }
            return .notStarted(error.localizedDescription)
        }
    }

    private func makeInbox(buffer: LogBuffer, owner: UUID) -> OutputInbox {
        let accumulator = RunOutputAccumulator()
        var terminalText = TerminalText()
        return OutputInbox { stream, data, eof, droppedBytes in
            if droppedBytes > 0 {
                terminalText = TerminalText()
                buffer.append(runID: owner, stream: stream,
                              text: "[Dev Manager dropped \(droppedBytes) bytes of pending output to keep controls responsive.]\n")
            }
            let text = terminalText.consume(data)
            if !text.isEmpty { accumulator.consume(data: text, stream: stream, runID: owner, logBuffer: buffer) }
            if eof { accumulator.finish(stream: stream, runID: owner, logBuffer: buffer) }
            buffer.publish()
        }
    }

    private func finish(_ state: State, review: DependencyInstall.Review, owner: UUID) -> FollowUp {
        let id = review.projectID
        let cleared = workspaces.finishDependencyInstall(projectID: id, owner: owner,
                                                          cleanupConfirmed: !state.requiresRetainedClaim)
        guard cleared else {
            states[id] = state.requiresRetainedClaim ? state : .unresolved(
                "Dependency installation ownership could not be cleared from the operation journal.", scope: review.scope)
            return .invalidateTools
        }
        if let result = state.completedResult { history.record(result, for: id) }
        states[id] = state
        return .refreshTools
    }

    func cancel(projectID id: UUID, task: Task<Void, Never>?) {
        switch states[id] {
        case .approval:
            states[id] = .cancelledBeforeStart
        case .reviewing, .preparing, .installing:
            task?.cancel()
            states[id] = .cancelling
        default: break
        }
    }

    func declineAllApprovals() {
        for (id, state) in states {
            if case .approval = state { states[id] = .cancelledBeforeStart }
        }
    }

    func lastInstall(projectID id: UUID) -> DependencyInstallHistory.Record? {
        guard states[id] == nil, !workspaces.isRecovering, !workspaces.hasDependencyOwnership(projectID: id) else { return nil }
        return history[id]
    }

    func reset(projectID id: UUID) {
        states[id] = nil
    }

    func removeProject(_ id: UUID) {
        history.remove(id)
        reset(projectID: id)
    }
}
