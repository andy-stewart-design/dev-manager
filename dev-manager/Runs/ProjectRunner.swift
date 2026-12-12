import AppKit
import Combine
import Foundation

@MainActor
final class ProjectRunner: ObservableObject {
    @Published private(set) var states: [UUID: RunState] = [:]
    @Published private(set) var isTerminating = false
    @Published private(set) var isRecovering = true
    let output = ProjectOutputHistory()
    private let journal: RunJournal
    private var supervisor: ProcessSupervisor!
    private var recoveryTask: Task<Void, Never>?
    private var recoveredLeaseIDs: [UUID] = []
    private var unresolvedEntries: [RunJournalEntry] = []
    private var recoveredProjectIDs: Set<UUID> = []
    @Published private(set) var recoveryIssue: String?
    private var setupLeases: [UUID: UUID] = [:]
    private var dependencyInstalls: [UUID: RunJournalEntry] = [:]
    private var recoveryReadFailed = false
    private var recoveryBlocked: Bool { recoveryReadFailed || unresolvedEntries.contains { $0.scope == nil || ($0.dependencyInstall != nil && !$0.hasValidDependencyOwnership) } }

    init(journal: RunJournal = .init(), prepareGuided: ProcessSupervisor.GuidedPreparation? = nil,
         currentProject: (@MainActor (UUID) -> Project?)? = nil) {
        self.journal = journal
        self.supervisor = ProcessSupervisor(journal: journal, output: output, prepareGuided: prepareGuided, currentProject: currentProject) { [weak self] projectID, state in
            self?.states[projectID] = state
        }
    }

    func state(for projectID: UUID) -> RunState? { states[projectID] }
    var activeProjectIDs: Set<UUID> { supervisor.activeProjectIDs }
    func canStart(projectID: UUID) -> Bool { !isTerminating && !isRecovering && !recoveryBlocked && !recoveredProjectIDs.contains(projectID) && setupLeases[projectID] == nil && supervisor.canStart(projectID: projectID) }
    func canStop(projectID: UUID) -> Bool { supervisor.canStop(projectID: projectID) }
    func canRemove(projectID: UUID) -> Bool { !isTerminating && !isRecovering && !recoveryBlocked && !recoveredProjectIDs.contains(projectID) && setupLeases[projectID] == nil && supervisor.canRemove(projectID: projectID) }

    func hasDependencyOwnership(projectID: UUID) -> Bool {
        dependencyInstalls[projectID] != nil || unresolvedEntries.contains {
            $0.dependencyInstall != nil && UUID(uuidString: $0.projectID) == projectID
        }
    }

    func claimSetup(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        guard canStart(projectID: projectID) else { throw WorkspaceLeaseError.conflict }
        try supervisor.leases.acquire(scope, owner: owner)
        setupLeases[projectID] = owner
    }

    func checkSetup(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        guard !isTerminating, !isRecovering, !recoveryBlocked, !recoveredProjectIDs.contains(projectID),
              setupLeases[projectID] == owner else { throw WorkspaceLeaseError.conflict }
        if let install = dependencyInstalls[projectID], install.scope != scope { throw WorkspaceLeaseError.changed }
        try supervisor.leases.check(scope, owner: owner)
    }

    func releaseSetup(projectID: UUID, owner: UUID) {
        guard setupLeases[projectID] == owner, dependencyInstalls[projectID] == nil else { return }
        supervisor.leases.release(owner: owner)
        setupLeases[projectID] = nil
    }

    /// Claim before calling DependencyInstall.execute, and use checkSetup for
    /// its final checks. A failed claim must not dispatch the command.
    func claimDependencyInstall(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        try claimSetup(projectID: projectID, scope: scope, owner: owner)
        guard let entry = journal.dependencyEntry(projectID: projectID, scope: scope, owner: owner),
              journal.recordDependencyInstall(entry) else {
            releaseSetup(projectID: projectID, owner: owner)
            throw ProjectRunnerError.dependencyOwnershipNotRecorded
        }
        dependencyInstalls[projectID] = entry
    }

    /// Call once execution has returned. Pass true only for known no-launch
    /// or confirmed cleanup, not merely command exit. False means the caller
    /// did not clear ownership (including a journal failure or stale token).
    @discardableResult
    func finishDependencyInstall(projectID: UUID, owner: UUID, cleanupConfirmed: Bool) -> Bool {
        guard setupLeases[projectID] == owner, let entry = dependencyInstalls[projectID],
              entry.dependencyInstall?.owner == owner else { return false }
        dependencyInstalls[projectID] = nil
        if cleanupConfirmed, journal.removeDependencyInstall(entry) {
            releaseSetup(projectID: projectID, owner: owner)
            return true
        }
        // Keep the existing claim, but hand it to recovery, not to a caller
        // that might release it through the ordinary setup path.
        recoveredLeaseIDs.append(owner)
        recoveredProjectIDs.insert(projectID)
        unresolvedEntries.append(entry)
        setupLeases[projectID] = nil
        updateRecoveryIssue()
        return false
    }

    private func updateRecoveryIssue() {
        var issues: [String] = []
        if recoveryReadFailed {
            issues.append("The operation journal could not be verified. Starts are blocked until the journal can be checked.")
        }
        if unresolvedEntries.contains(where: { $0.dependencyInstall != nil }) {
            issues.append("A dependency installation's cleanup or ownership record could not be confirmed. Conflicting work remains blocked. A restart of this Mac can clear verified stale ownership, but does not confirm installation success or undo changes.")
        }
        if unresolvedEntries.contains(where: { $0.dependencyInstall == nil }) {
            issues.append("A previous run could not be verified as stopped. Conflicting starts are blocked. Verify cleanup and retry Quit; do not discard the run record while any process may remain.")
        }
        recoveryIssue = issues.isEmpty ? nil : issues.joined(separator: " ")
    }

    func recoverStaleRuns() async {
        if let recoveryTask {
            await recoveryTask.value
            return
        }
        // Detached recovery is the journal's only off-actor writer. Do not
        // run it while a live run or install can update the journal.
        guard isRecovering || recoveryIssue != nil, supervisor.activeProjectIDs.isEmpty,
              dependencyInstalls.isEmpty else { return }
        isRecovering = true
        let journal = self.journal
        let retained = unresolvedEntries
        let requireJournal = recoveryReadFailed
        let task = Task {
            let unresolved = await Task.detached(priority: .utility) {
                journal.recover(retaining: retained, requireJournal: requireJournal)
            }.value
            recoveryReadFailed = unresolved == nil
            if let unresolved {
                for owner in recoveredLeaseIDs { supervisor.leases.release(owner: owner) }
                recoveredLeaseIDs.removeAll()
                recoveredProjectIDs.removeAll()
                unresolvedEntries = unresolved
                for entry in unresolved {
                    if let scope = entry.scope {
                        let owner = UUID()
                        supervisor.leases.retainRecovered(scope, owner: owner)
                        recoveredLeaseIDs.append(owner)
                        if let id = UUID(uuidString: entry.projectID) { recoveredProjectIDs.insert(id) }
                    }
                }
            }
            updateRecoveryIssue()
            isRecovering = false
            recoveryTask = nil
        }
        recoveryTask = task
        await task.value
    }

    func beginTermination() -> Bool {
        guard !isTerminating else { return false }
        isTerminating = true
        return true
    }

    func finishTermination(success: Bool) { if !success { isTerminating = false } }

    @discardableResult
    func start(_ verified: VerifiedProject, onInvalidated: @escaping @MainActor () -> Void = {}) -> UUID? {
        let id = verified.snapshot.project.id
        guard !isTerminating, !isRecovering, !recoveryBlocked, !recoveredProjectIDs.contains(id), setupLeases[id] == nil else { return nil }
        return supervisor.start(verified, onInvalidated: onInvalidated)
    }

    func stop(projectID: UUID) { supervisor.stop(projectID: projectID) }

    /// The view supplies only the currently displayed ready site. All freshness,
    /// ownership, and run-identity checks happen again in the facade/supervisor
    /// before this synchronous AppKit call.
    func openWebsite(projectID: UUID, site: LocalSite) async {
        guard !isTerminating,
              let initial = states[projectID], initial.phase == .running,
              initial.siteState.phase == .responding,
              initial.siteState.sites.contains(site), !initial.isOpeningWebsite else { return }
        let runID = initial.id
        let preparation = await supervisor.prepareWebsiteOpening(projectID: projectID, runID: runID, site: site)
        guard case .ready = preparation else {
            supervisor.finishWebsiteOpening(projectID: projectID, runID: runID, error: nil)
            return
        }

        // No await occurs between this last current-run check and NSWorkspace.
        guard !isTerminating,
              let current = states[projectID], current.id == runID,
              current.phase == .running, current.isOpeningWebsite,
              current.siteState.phase == .responding,
              current.siteState.sites.contains(site) else {
            supervisor.finishWebsiteOpening(projectID: projectID, runID: runID, error: nil)
            return
        }
        let opened = NSWorkspace.shared.open(site.candidate.url)
        supervisor.finishWebsiteOpening(
            projectID: projectID,
            runID: runID,
            error: opened ? nil : "The default browser could not open \(site.candidate.absoluteString)."
        )
    }

    func stopLiveRuns() async -> Bool { await supervisor.stopAll() }

    func stopAll() async -> Bool {
        guard await stopLiveRuns() else { return false }
        return await finishStoppingRuns()
    }

    func finishStoppingRuns() async -> Bool {
        await recoverStaleRuns()
        return supervisor.activeProjectIDs.isEmpty && dependencyInstalls.isEmpty && recoveryIssue == nil
    }
}

enum ProjectRunnerError: LocalizedError, Sendable {
    case projectBusy
    case dependencyOwnershipNotRecorded

    var errorDescription: String? {
        switch self {
        case .dependencyOwnershipNotRecorded: return "Dependency installation did not start because its workspace ownership could not be saved."
        case .projectBusy: return "This project still has an owned process run. Stop it and wait for cleanup before removing the project."
        }
    }
}
