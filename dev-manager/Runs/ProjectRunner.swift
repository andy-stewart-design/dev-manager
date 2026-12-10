import AppKit
import Combine
import Foundation

@MainActor
final class ProjectRunner: ObservableObject {
    @Published private(set) var states: [UUID: RunState] = [:]
    @Published private(set) var isTerminating = false
    @Published private(set) var isRecovering = true
    private let journal: RunJournal
    private var supervisor: ProcessSupervisor!
    private var recoveryTask: Task<Void, Never>?
    private var recoveredLeaseIDs: [UUID] = []
    private var unresolvedEntries: [RunJournalEntry] = []
    private var recoveredProjectIDs: Set<UUID> = []
    @Published private(set) var recoveryIssue: String?
    private var setupLeases: [UUID: UUID] = [:]
    private var recoveryReadFailed = false
    private var recoveryBlocked: Bool { recoveryReadFailed || unresolvedEntries.contains { $0.scope == nil } }

    init(shellEnvironment: ShellEnvironment? = nil, journal: RunJournal = .init(), prepareGuided: ProcessSupervisor.GuidedPreparation? = nil,
         currentProject: (@MainActor (UUID) -> Project?)? = nil) {
        self.journal = journal
        self.supervisor = ProcessSupervisor(shellEnvironment: shellEnvironment, journal: journal, prepareGuided: prepareGuided, currentProject: currentProject) { [weak self] projectID, state in
            self?.states[projectID] = state
        }
    }

    func state(for projectID: UUID) -> RunState? { states[projectID] }
    var activeProjectIDs: Set<UUID> { supervisor.activeProjectIDs }
    func canStart(projectID: UUID) -> Bool { !isTerminating && !isRecovering && !recoveryBlocked && !recoveredProjectIDs.contains(projectID) && setupLeases[projectID] == nil && supervisor.canStart(projectID: projectID) }
    func canStop(projectID: UUID) -> Bool { supervisor.canStop(projectID: projectID) }
    func canRemove(projectID: UUID) -> Bool { !isTerminating && !isRecovering && !recoveryBlocked && !recoveredProjectIDs.contains(projectID) && setupLeases[projectID] == nil && supervisor.canRemove(projectID: projectID) }

    func claimSetup(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        guard canStart(projectID: projectID) else { throw WorkspaceLeaseError.conflict }
        try supervisor.leases.acquire(scope, owner: owner)
        setupLeases[projectID] = owner
    }

    func checkSetup(projectID: UUID, scope: WorkspaceScope, owner: UUID) throws {
        guard !isTerminating, !isRecovering, !recoveryBlocked, !recoveredProjectIDs.contains(projectID),
              setupLeases[projectID] == owner else { throw WorkspaceLeaseError.conflict }
        try supervisor.leases.check(scope, owner: owner)
    }

    func releaseSetup(projectID: UUID, owner: UUID) {
        guard setupLeases[projectID] == owner else { return }
        supervisor.leases.release(owner: owner)
        setupLeases[projectID] = nil
    }

    func recoverStaleRuns() async {
        if let recoveryTask {
            await recoveryTask.value
            return
        }
        // Recovery and live runs share the same journal. Never inspect or
        // rewrite it from recovery while a supervised run can update it.
        guard isRecovering || recoveryIssue != nil, supervisor.activeProjectIDs.isEmpty else { return }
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
            recoveryIssue = recoveryBlocked || !unresolvedEntries.isEmpty
                ? "A previous run could not be verified as stopped. Conflicting starts are blocked. Verify cleanup and retry Quit; do not discard the run record while any process may remain."
                : nil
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
    func start(project: Project, preferredPairing: ManagedToolchain.Selection? = nil) -> UUID? {
        guard !isTerminating, !isRecovering, !recoveryBlocked, !recoveredProjectIDs.contains(project.id), setupLeases[project.id] == nil else { return nil }
        return supervisor.start(project: project, preferredPairing: preferredPairing)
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

    func stopAll() async -> Bool {
        guard await supervisor.stopAll() else { return false }
        await recoverStaleRuns()
        return supervisor.activeProjectIDs.isEmpty && recoveryIssue == nil
    }
}

enum ProjectRunnerError: LocalizedError, Sendable {
    case projectBusy

    var errorDescription: String? {
        switch self {
        case .projectBusy: return "This project still has an owned process run. Stop it and wait for cleanup before removing the project."
        }
    }
}
