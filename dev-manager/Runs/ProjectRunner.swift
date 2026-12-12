import AppKit
import Combine
import Foundation

@MainActor
final class ProjectRunner: ObservableObject {
    @Published private(set) var states: [UUID: RunState] = [:]
    let output = ProjectOutputHistory()
    let workspaces: WorkspaceOperations
    private var supervisor: ProcessSupervisor!
    private var workspaceChanges: AnyCancellable?

    var isTerminating: Bool { workspaces.isTerminating }
    var recoveryIssue: String? { workspaces.recoveryIssue }

    init(journal: RunJournal = .init(), prepareGuided: ProcessSupervisor.GuidedPreparation? = nil,
         currentProject: (@MainActor (UUID) -> Project?)? = nil) {
        workspaces = WorkspaceOperations(journal: journal)
        workspaceChanges = workspaces.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        supervisor = ProcessSupervisor(workspaces: workspaces, output: output, prepareGuided: prepareGuided,
                                       currentProject: currentProject) { [weak self] projectID, state in
            self?.states[projectID] = state
        }
    }

    func state(for projectID: UUID) -> RunState? { states[projectID] }
    var activeProjectIDs: Set<UUID> { supervisor.activeProjectIDs }
    func canStart(projectID: UUID) -> Bool { supervisor.canStart(projectID: projectID) }
    func canStop(projectID: UUID) -> Bool { supervisor.canStop(projectID: projectID) }
    func canRemove(projectID: UUID) -> Bool { canStart(projectID: projectID) }

    func recoverStaleRuns() async { await workspaces.recover() }
    func beginTermination() -> Bool { workspaces.beginTermination() }
    func finishTermination(success: Bool) { workspaces.finishTermination(success: success) }

    @discardableResult
    func start(_ verified: VerifiedProject, onInvalidated: @escaping @MainActor () -> Void = {}) -> UUID? {
        supervisor.start(verified, onInvalidated: onInvalidated)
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
        guard supervisor.activeProjectIDs.isEmpty else { return false }
        return await workspaces.finishStopping()
    }
}

enum ProjectRunnerError: LocalizedError, Sendable {
    case projectBusy

    var errorDescription: String? {
        "This project still has an owned process run. Stop it and wait for cleanup before removing the project."
    }
}
