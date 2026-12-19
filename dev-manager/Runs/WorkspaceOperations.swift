import Combine
import Foundation

/// Single owner of live workspace claims and their recovery records. Process
/// supervision and install execution decide when cleanup has actually finished.
@MainActor
final class WorkspaceOperations: ObservableObject {
    private enum Work {
        case setup
        case run(ProcessIdentity?) // No journaled child until spawn succeeds.
        case dependencyInstall(RunJournalEntry)
    }

    private struct Claim {
        let owner: UUID
        let scope: WorkspaceScope
        var work: Work
    }

    private let journal: RunJournal
    private let leases = WorkspaceLeaseRegistry()
    @Published private var active: [UUID: Claim] = [:] // project ID → live claim
    private var retained: [UUID: RunJournalEntry] = [:] // lease owner → unresolved record
    private var pendingGit: [UUID: RunJournalEntry] = [:] // lease owner → not yet persisted
    private var recoveryTask: Task<Void, Never>?
    private var recoveryReadFailed = false
    @Published private(set) var isRecovering = true
    @Published private(set) var recoveryIssue: String?
    @Published private(set) var isTerminating = false

    init(journal: RunJournal) { self.journal = journal }

    private func permitsWork(_ id: UUID) -> Bool {
        guard !isRecovering, !isTerminating, !recoveryReadFailed else { return false }
        return !retained.values.contains { entry in
            entry.scope?.hasPhysicalIdentity != true || ((entry.marker != nil || entry.isGitInitialization) && !entry.isReservation)
                || UUID(uuidString: entry.projectID) == id
        }
    }

    var hasExclusiveInstall: Bool { leases.hasExclusiveClaim }

    func canClaim(projectID: UUID, scope: WorkspaceScope? = nil) -> Bool {
        guard active[projectID] == nil, pendingGit.isEmpty, permitsWork(projectID) else { return false }
        if let scope { return !leases.conflicts(with: scope) }
        return !hasExclusiveInstall
    }

    /// Setup and install ownership comes from claims, not from UI progress.
    /// Live runs are joined separately by the process supervisor on Quit.
    var mutationProjectIDs: Set<UUID> {
        var ids = Set(active.compactMap { id, claim -> UUID? in
            if case .run = claim.work { return nil }
            return id
        })
        for entry in retained.values where entry.dependencyInstall != nil {
            if let id = UUID(uuidString: entry.projectID) { ids.insert(id) }
        }
        return ids
    }

    func hasDependencyOwnership(projectID: UUID) -> Bool {
        if case .dependencyInstall = active[projectID]?.work { return true }
        return retained.values.contains { $0.dependencyInstall != nil && UUID(uuidString: $0.projectID) == projectID }
    }

    private func acquire(_ id: UUID, scope: WorkspaceScope, owner: UUID, work: () throws -> Work) throws {
        guard canClaim(projectID: id) else { throw WorkspaceLeaseError.conflict }
        try leases.acquire(scope, owner: owner)
        do {
            active[id] = Claim(owner: owner, scope: scope, work: try work())
        } catch {
            leases.release(owner: owner)
            throw error
        }
    }

    func check(projectID: UUID, scope: WorkspaceScope, owner: UUID) async throws {
        try await leases.check(scope, owner: owner)
        try Task.checkCancellation()
        guard permitsWork(projectID), let claim = active[projectID], claim.owner == owner else {
            throw WorkspaceLeaseError.conflict
        }
        guard claim.scope == scope else { throw WorkspaceLeaseError.changed }
    }

    private func release(_ id: UUID, owner: UUID) {
        leases.release(owner: owner)
        active[id] = nil
    }

    /// Transfer the existing lease to recovery without ever making it available.
    private func retain(_ entry: RunJournalEntry, projectID: UUID, owner: UUID) {
        retained[owner] = entry
        active[projectID] = nil
        updateRecoveryIssue()
    }

    func claimSetup(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        try acquire(projectID, scope: scope, owner: owner) { .setup }
    }

    func releaseSetup(projectID: UUID, owner: UUID) {
        guard let claim = active[projectID], claim.owner == owner, case .setup = claim.work else { return }
        release(projectID, owner: owner)
    }

    /// The task has settled, but its process cleanup is uncertain. Keep the
    /// lease continuously held, including while a journal write needs retrying.
    func retainUnconfirmedGitInitialization(projectID: UUID, owner: UUID) {
        guard let claim = active[projectID], claim.owner == owner, case .setup = claim.work else { return }
        pendingGit[owner] = journal.gitInitializationReservation(projectID: projectID, scope: claim.scope, owner: owner)
        active[projectID] = nil
        persistPendingGit()
        updateRecoveryIssue()
    }

    private func persistPendingGit() {
        for (owner, var entry) in pendingGit {
            if journal.recordGitInitialization(&entry, owner: owner,
                                               requireJournal: recoveryReadFailed || !retained.isEmpty) {
                retained[owner] = entry
                pendingGit[owner] = nil
            } else {
                pendingGit[owner] = entry
            }
        }
    }

    func claimDependencyInstall(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        try acquire(projectID, scope: scope, owner: owner) {
            guard let entry = journal.recordDependencyInstall(projectID: projectID, scope: scope, owner: owner) else {
                throw WorkspaceLeaseError.dependencyOwnershipNotRecorded
            }
            return .dependencyInstall(entry)
        }
    }

    func finishDependencyInstall(projectID: UUID, owner: UUID, cleanupConfirmed: Bool) -> Bool {
        guard let claim = active[projectID], claim.owner == owner,
              case .dependencyInstall(let entry) = claim.work else { return false }
        guard cleanupConfirmed, journal.removeDependencyInstall(entry) else {
            retain(entry, projectID: projectID, owner: owner)
            return false
        }
        release(projectID, owner: owner)
        return true
    }

    func claimRun(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        try acquire(projectID, scope: scope, owner: owner) { .run(nil) }
    }

    func recordRun(projectID: UUID, owner: UUID, identity: ProcessIdentity) -> Bool {
        guard let claim = active[projectID], claim.owner == owner, case .run(nil) = claim.work,
              journal.record(projectID: projectID, identity: identity, scope: claim.scope) else { return false }
        active[projectID]?.work = .run(identity)
        return true
    }

    /// An unverified launch has no process identity that Stop could safely use.
    func retainUnconfirmedLaunch(projectID: UUID, owner: UUID) -> Bool {
        guard let claim = active[projectID], claim.owner == owner, case .run(nil) = claim.work else { return false }
        let result = journal.recordUnconfirmed(projectID: projectID, scope: claim.scope, owner: owner)
        retain(result.entry, projectID: projectID, owner: owner)
        return result.recorded
    }

    /// Only after confirmed cleanup or a known no-launch. Keep the live claim
    /// on a journal failure so the supervisor can retry finalization.
    func finishRun(projectID: UUID, owner: UUID) -> Bool {
        guard let claim = active[projectID], claim.owner == owner, case .run(let identity) = claim.work else { return false }
        if let identity, !journal.remove(projectID: projectID, identity: identity) { return false }
        release(projectID, owner: owner)
        return true
    }

    private func updateRecoveryIssue() {
        var issues: [String] = []
        if recoveryReadFailed {
            issues.append("The operation journal could not be verified. Starts are blocked until the journal can be checked.")
        }
        if retained.values.contains(where: { $0.dependencyInstall != nil }) {
            issues.append("A dependency installation's cleanup or ownership record could not be confirmed. Conflicting work remains blocked. A restart of this Mac can clear verified stale ownership, but does not confirm installation success or undo changes.")
        }
        if !pendingGit.isEmpty || retained.values.contains(where: \.isGitInitialization) {
            issues.append("Git initialization cleanup could not be verified. The repository may be partial. Conflicting work remains blocked. Restart this Mac to clear verified stale ownership; this does not repair the repository.")
        }
        if !pendingGit.isEmpty {
            issues.append("The Git initialization reservation could not be saved. Verify the operation journal is intact and writable, then retry Quit.")
        }
        if retained.values.contains(where: { $0.isReservation && $0.dependencyInstall == nil && !$0.isGitInitialization }) {
            issues.append("A launch could not be verified as stopped. Conflicting work remains blocked. Restart this Mac to confirm cleanup.")
        }
        if retained.values.contains(where: { !$0.isReservation }) {
            issues.append("A previous run could not be verified as stopped. Conflicting starts are blocked. Verify cleanup and retry Quit; do not discard the run record while any process may remain.")
        }
        recoveryIssue = issues.isEmpty ? nil : issues.joined(separator: " ")
    }

    func recover() async {
        if let recoveryTask { await recoveryTask.value; return }
        // Recovery is the only off-actor writer. Exclude all live claim owners.
        guard active.isEmpty, isRecovering || recoveryIssue != nil else { return }
        persistPendingGit()
        guard pendingGit.isEmpty else {
            updateRecoveryIssue()
            isRecovering = false
            return
        }
        isRecovering = true
        let journal = self.journal
        let previous = Array(retained.values)
        let requireJournal = recoveryReadFailed || previous.contains(where: \.isGitInitialization)
        let task = Task {
            let unresolved = await Task.detached(priority: .utility) {
                journal.recover(retaining: previous, requireJournal: requireJournal)
            }.value
            recoveryReadFailed = unresolved == nil
            if let unresolved {
                for owner in retained.keys { leases.release(owner: owner) }
                retained.removeAll()
                for entry in unresolved {
                    let owner = UUID()
                    retained[owner] = entry
                    if let scope = entry.scope { leases.retainRecovered(scope, owner: owner) }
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

    func finishStopping() async -> Bool {
        await recover()
        guard active.isEmpty, pendingGit.isEmpty, !recoveryReadFailed else { return false }
        // Only well-formed, uniquely owned Git reservations may survive normal Quit.
        let owners = retained.values.compactMap { $0.unconfirmedLaunch?.owner }
        return retained.values.allSatisfy { $0.isGitInitialization && $0.isReservation }
            && Set(owners).count == retained.count
    }
}
