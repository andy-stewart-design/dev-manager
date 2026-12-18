import Combine
import Foundation

/// App-owned state. Only explicit confirmation can start setup or dependency installation.
@MainActor
final class ProjectWorkflow: ObservableObject {
    typealias Tools = ManagedToolchain
    typealias Store = ManagedStoreOperations

    struct Draft {
        let inspection: ProjectInspection
        let suggestions: ProjectSuggestions
        let inventory: Tools.Snapshot
        let original: Project?
        var nodeVersion: String
        var managerTool: Tools.Tool?
        var managerVersion: String

        var canRegister: Bool { inspection.metadata.recognized && selection != nil }
        var scripts: [String] { inspection.metadata.scripts }
        var suggestedScript: String? { scripts.contains("dev") ? "dev" : (scripts.count == 1 ? scripts.first : nil) }

        init(inspection: ProjectInspection, inventory: Tools.Snapshot, original: Project? = nil) {
            self.inspection = inspection
            self.inventory = inventory
            self.original = original
            let hints = ProjectSuggestions(inspection.metadata)
            suggestions = hints
            let saved = original?.guidedVersions
            nodeVersion = (saved?.nodeChoice ?? hints.node)?.value ?? ""
            let manager = saved?.managerChoice ?? hints.manager
            managerTool = manager?.tool
            managerVersion = manager?.value ?? ""
        }

        var versionError: String? {
            if (try? GuidedVersions.decodeNode(nodeVersion)) == nil {
                return "Use a Node version like 22, 22.1 or 22.1.0."
            }
            guard let tool = managerTool else { return "Choose npm or pnpm." }
            if selection == nil {
                if tool == .npm { return "Enter a full npm version, like 11.19.0." }
                let majors = Tools.supportedPnpmMajors.sorted().map(String.init).joined(separator: ", ")
                return "Enter a full pnpm version. Supported majors: \(majors)."
            }
            return nil
        }

        var selection: GuidedVersions? {
            guard let node = try? GuidedVersions.decodeNode(nodeVersion),
                  let tool = managerTool, tool != .node else { return nil }
            let manager: GuidedVersions.Manager
            if tool == .npm && managerVersion == "bundled" { manager = .bundledNpm }
            else if tool == .pnpm && managerVersion == "latest" { manager = .latestPnpm }
            else if let pin = Tools.Pin(tool: tool, version: managerVersion) { manager = .exact(pin) }
            else { return nil }
            return try? GuidedVersions(nodeChoice: node, managerChoice: manager)
        }
    }

    struct Summary {
        let versions: GuidedVersions
        let observations: [Tools.Pin: Tools.Observation]
        /// A current offline effective-version check, never merely cached resolution readiness.
        let verified: VerifiedProject?
        var pairing: Tools.Selection? { verified?.pairing }
        var missing: Set<Tools.Pin> { Set(observations.filter { $0.value == .missing }.keys) }
    }

    enum Phase: Equatable {
        case unchecked, inspecting, discovering, developmentSetup, deferred, approval, missing, ready
        case waiting, working, reinspecting, attention(String), failed(String), cancelled, unresolved(String)
    }

    struct State {
        let phase: Phase
        let summary: Summary?
        /// UI must echo the ID of the review it actually displayed, not confirm the latest review implicitly.
        let approvalID: UUID?
        var readyProject: VerifiedProject? { phase == .ready ? summary?.verified : nil }
    }

    struct DependencyDisclosure {
        let id: UUID
        let command: Tools.DependencyInstallCommand
        let folder: URL
        let scope: WorkspaceScope
    }

    enum DependencyPhase: Equatable {
        case reviewing, approval, pending, working, cancelling
        case succeeded(String), failed(String), cancelled, unresolved(String)
    }

    struct DependencyState {
        let phase: DependencyPhase
        let disclosure: DependencyDisclosure?
        /// The confirmed scope while owned or after dispatch.
        let scope: WorkspaceScope?
        var terminalInput: ProvisioningTerminalInput? = nil
    }

    @Published private(set) var dependencyStates: [UUID: DependencyState] = [:]
    private let dependencyInstall: DependencyInstall?
    private var dependencyHistory: DependencyInstallHistory
    private var dependencyReviews: [UUID: DependencyInstall.Review] = [:]


    private final class Verification { var pairing: Tools.Selection? }

    private struct Review {
        let id: UUID
        var binding: ProjectSnapshot
        let summary: Summary
        let approval: Store.Approval
        let verification: Verification
    }

    private struct Job {
        let id: UUID
        let lease: UUID
        let review: Review
    }

    @Published private(set) var states: [UUID: State] = [:]
    private let projects: ProjectStore
    private let runner: ProjectRunner
    private var workspaces: WorkspaceOperations { runner.workspaces }
    private let store: Store?
    private let storeIssue: String?
    private var reviews: [UUID: Review] = [:]
    private var jobs: [UUID: Job] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var retainedUncertain: Set<UUID> = []
    private var unopenedGuidedProjects: Set<UUID>
    private var inventoryWarm: Task<Void, Never>?
    private var stopping = false
    private var subscription: AnyCancellable?

    init(projects: ProjectStore, runner: ProjectRunner, store: Store?, storeIssue: String? = nil, dependencyInstall: DependencyInstall? = nil) {
        self.projects = projects
        unopenedGuidedProjects = Set(projects.projects.filter(\.isGuided).map(\.id))
        dependencyHistory = DependencyInstallHistory(settingsURL: projects.settingsURL)
        self.runner = runner
        self.store = store
        self.storeIssue = storeIssue
        self.dependencyInstall = dependencyInstall ?? store.map { DependencyInstall(projects: projects, store: $0) }
        subscription = store?.$states.sink { [weak self] snapshot in self?.storeChanged(snapshot) }
    }

    /// Only join an app-owned refresh already in progress. Preview never dispatches one.
    private func previewSnapshot() async throws -> Tools.Snapshot {
        await inventoryWarm?.value
        try Task.checkCancellation()
        return await store?.projectSnapshot() ?? .init()
    }

    func previewAdd(folder: URL) async throws -> Draft {
        let folder = folder.standardizedFileURL
        let snapshot = try await previewSnapshot()
        let inspection = try ProjectInspection(folder)
        return Draft(inspection: inspection, inventory: snapshot)
    }

    @discardableResult
    func save(_ draft: Draft, guidedScript: String?) throws -> Project {
        guard !stopping else { throw ManagedStoreError.stopping }
        let folder = draft.inspection.metadata.registeredFolder
        guard draft.original == nil, draft.inspection.metadata.recognized,
              let selection = draft.selection else { throw ManagedStoreError.stale }
        let current = try ProjectInspection(folder)
        guard draft.inspection.scope == current.scope, current.metadata.recognized else { throw ManagedStoreError.stale }
        if let guidedScript { try draft.inspection.validateScript(guidedScript, against: current) }
        let project = try projects.addProject(folderURL: folder, guidedScript: guidedScript, selection: selection)
        seed(project.id, selection)
        return project
    }

    func previewSettings(projectID: UUID) async throws -> Draft {
        let snapshot = try await previewSnapshot()
        let current = try binding(projectID)
        return Draft(inspection: current.inspection, inventory: snapshot, original: current.project)
    }

    func saveSettings(_ draft: Draft, script: String?) throws {
        guard let project = draft.original, let selection = draft.selection else { throw ManagedStoreError.stale }
        let id = project.id
        try checkProjectEdit(id)
        let current = try binding(id)
        guard current.project == project, draft.inspection.scope == current.inspection.scope else {
            throw ManagedStoreError.stale
        }
        if let script { try draft.inspection.validateScript(script, against: current.inspection) }
        try projects.saveSelection(selection, script: script, for: id)
        resetDependencyState(id)
        reviews[id] = nil
        seed(id, selection)
    }

    func canChangeProject(projectID: UUID) -> Bool {
        !stopping && tasks[projectID] == nil && jobs[projectID] == nil && !workspaces.hasDependencyOwnership(projectID: projectID)
    }

    func removeProject(_ project: Project) throws {
        try checkProjectEdit(project.id)
        guard runner.canRemove(projectID: project.id) else { throw ProjectRunnerError.projectBusy }
        guard projects.currentProjectForLaunch(project.id) == project else { throw ManagedStoreError.stale }
        try projects.removeProject(id: project.id)
        dependencyHistory.remove(project.id)
        runner.output.remove(projectID: project.id)
        unopenedGuidedProjects.remove(project.id)
        reviews[project.id] = nil
        resetDependencyState(project.id)
        publishCleared(project.id)
    }

    private func checkProjectEdit(_ id: UUID) throws {
        guard !stopping else { throw ManagedStoreError.stopping }
        guard canChangeProject(projectID: id) else {
            throw ProjectWorkflowError.attention("Wait for the current project check, setup, or dependency installation to finish before changing this project.")
        }
    }

    /// Only the selected, previously saved Guided project receives an automatic check.
    func openSelectedProject(projectID id: UUID) async {
        await seedIfNeeded(projectID: id)
        guard unopenedGuidedProjects.contains(id) else { return }
        await inventoryWarm?.value
        guard !Task.isCancelled, !stopping, projects.currentProjectForLaunch(id)?.isGuided == true,
              unopenedGuidedProjects.remove(id) != nil,
              tasks[id] == nil, jobs[id] == nil, reviews[id] == nil, dependencyStates[id] == nil,
              !workspaces.hasDependencyOwnership(projectID: id), states[id]?.phase == .unchecked else { return }
        refresh(projectID: id)
        await tasks[id]?.value
    }

    /// Cache-only advisory display, without starting provider processes.
    func seedIfNeeded(projectID id: UUID) async {
        guard !stopping, states[id] == nil,
              let versions = projects.currentProjectForLaunch(id)?.guidedVersions else { return }
        seed(id, versions)
    }

    private func seed(_ id: UUID, _ selection: GuidedVersions) {
        publish(id, .unchecked, Summary(versions: selection, observations: [:], verified: nil))
    }

    func warmInstalledVersions() {
        guard !stopping, inventoryWarm == nil, let store else { return }
        inventoryWarm = Task {
            defer { inventoryWarm = nil }
            _ = try? await store.refreshInstalledVersions()
        }
    }

    /// Local inventory and effective-version checks only. Does not run a project command.
    func refresh(projectID: UUID) { inspectProject(projectID, setupRequested: false) }

    /// The only path allowed to query deferred version choices. Never installs anything.
    func requestSetup(projectID: UUID) { inspectProject(projectID, setupRequested: true) }

    /// The displayed versions become authoritative before any installation is queued.
    func confirmSetup(projectID: UUID, approvalID: UUID) {
        guard !stopping, tasks[projectID] == nil, jobs[projectID] == nil, let store,
              var review = reviews[projectID], review.id == approvalID else { return }
        reviews[projectID] = nil
        let lease = UUID()
        do {
            try validate(review.binding)
            try workspaces.claimSetup(projectID: projectID, scope: review.binding.inspection.scope, owner: lease)
            defer { if jobs[projectID] == nil { workspaces.releaseSetup(projectID: projectID, owner: lease) } }
            let project = review.binding.project
            if project.guidedVersions != review.summary.versions {
                try projects.saveSelection(review.summary.versions, script: project.guidedScript, for: projectID)
                var expected = project
                expected.guidedVersions = review.summary.versions
                let saved = try binding(projectID)
                guard saved.inspection.scope == review.binding.inspection.scope, saved.project == expected else {
                    throw ManagedStoreError.stale
                }
                review.binding = saved
            }
            if review.summary.missing.isEmpty {
                refresh(projectID: projectID)
                return
            }
            guard let id = store.approve(review.approval) else { throw ManagedStoreError.stopping }
            jobs[projectID] = Job(id: id, lease: lease, review: review)
            storeChanged(store.states)
        } catch {
            publish(projectID, .attention(error.localizedDescription))
        }
    }

    private func canUseTools(_ id: UUID) -> Bool {
        !stopping && tasks[id] == nil && jobs[id] == nil && reviews[id] == nil && dependencyReviews[id] == nil
            && states[id]?.readyProject != nil && runner.canStart(projectID: id)
    }

    func canStart(projectID id: UUID) -> Bool {
        canUseTools(id) && states[id]?.readyProject?.scriptAvailable == true
    }

    @discardableResult
    func start(projectID id: UUID) -> UUID? {
        guard canStart(projectID: id), let verified = states[id]?.readyProject else { return nil }
        return runner.start(verified) { [weak self] in
            // A delayed failure must not invalidate a newer verification.
            guard let self, self.states[id]?.readyProject === verified else { return }
            self.refresh(projectID: id)
        }
    }

    /// Eligibility is advisory; review and confirmation recheck the actual inputs.
    func canReviewDependencies(projectID id: UUID) -> Bool {
        dependencyInstall != nil && canUseTools(id) && states[id]?.readyProject?.snapshot.inspection.metadata.recognized == true
    }

    func requestDependencyReview(projectID id: UUID) {
        guard canReviewDependencies(projectID: id), let backend = dependencyInstall,
              let verified = states[id]?.readyProject else { return }
        tasks[id] = Task {
            var refreshAfter = false
            defer {
                tasks[id] = nil
                if refreshAfter { refresh(projectID: id) }
            }
            do {
                let review = try await backend.review(verified)
                try Task.checkCancellation()
                let disclosure = DependencyDisclosure(id: UUID(), command: review.command, folder: review.folder,
                                                      scope: review.scope)
                dependencyReviews[id] = review
                dependencyStates[id] = .init(phase: .approval, disclosure: disclosure, scope: nil)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                dependencyStates[id] = .init(phase: cancelled ? .cancelled : .failed(error.localizedDescription),
                                             disclosure: nil, scope: nil)
                refreshAfter = !cancelled
            }
        }
        dependencyStates[id] = .init(phase: .reviewing, disclosure: nil, scope: nil)
    }

    func declineDependencyInstall(projectID id: UUID, approvalID: UUID) {
        guard dependencyStates[id]?.disclosure?.id == approvalID, dependencyReviews.removeValue(forKey: id) != nil else { return }
        dependencyStates[id] = .init(phase: .cancelled, disclosure: nil, scope: nil)
    }

    /// Own the mutation through completion, even if the presenting view goes away.
    func confirmGitInitialization(_ review: GitRepositoryReview, desktop: GitHubDesktop,
                                  initialize: @escaping @Sendable (URL, WorkspaceScope) async throws -> Void = GitRepositoryInitialization.initialize,
                                  completion: @escaping (Result<Void, Error>) -> Void) {
        let project = review.project
        let id = project.id
        do {
            try checkProjectEdit(id)
            guard projects.currentProjectForLaunch(id) == project else { throw ManagedStoreError.stale }
            guard desktop.isInstalled else { throw GitHubDesktop.OpenError.notInstalled }
            try workspaces.claimSetup(projectID: id, scope: review.scope, owner: review.id)
        } catch {
            completion(.failure(error))
            return
        }

        tasks[id] = Task {
            var created = false
            var cleanupConfirmed = true
            defer {
                tasks[id] = nil
                if cleanupConfirmed { workspaces.releaseSetup(projectID: id, owner: review.id) }
                if created, project.isGuided, !stopping { refresh(projectID: id) }
            }
            do {
                try await initialize(project.folderURL, review.scope)
                created = true
                try Task.checkCancellation()
                guard projects.currentProjectForLaunch(id) == project,
                      try WorkspaceScope.Directory(project.folderURL) == review.scope.target else {
                    throw WorkspaceLeaseError.changed
                }
                try await desktop.open(repositoryURL: project.folderURL)
                completion(.success(()))
            } catch {
                cleanupConfirmed = (error as? GitRepositoryInitialization.Failure) != .cleanupUnconfirmed
                if !cleanupConfirmed {
                    workspaces.retainUnconfirmedGitInitialization(projectID: id, owner: review.id)
                }
                if created {
                    completion(.failure(ProjectWorkflowError.attention(
                        "The local repository was created, but GitHub Desktop couldn’t open it. \(error.localizedDescription)")))
                } else {
                    completion(.failure(error))
                }
            }
        }
    }

    /// The displayed token is single-use. Acquire durable ownership before yielding.
    func confirmDependencyInstall(projectID id: UUID, approvalID: UUID) {
        guard !stopping, tasks[id] == nil, jobs[id] == nil, let backend = dependencyInstall,
              let disclosure = dependencyStates[id]?.disclosure, disclosure.id == approvalID,
              let review = dependencyReviews.removeValue(forKey: id) else { return }
        let owner = UUID()
        do {
            try backend.validateApproval(review)
            try workspaces.claimDependencyInstall(projectID: id, scope: review.scope, owner: owner)
        } catch {
            dependencyStates[id] = .init(phase: .failed(error.localizedDescription), disclosure: disclosure, scope: nil)
            if (error as? ManagedStoreError) == .stale { refresh(projectID: id) }
            return
        }
        let output = runner.output.buffer(for: id)
        let accumulator = RunOutputAccumulator()
        var terminalText = TerminalText()
        let inbox = OutputInbox { stream, data, eof, droppedBytes in
            if droppedBytes > 0 {
                terminalText = TerminalText()
                output.append(runID: owner, stream: stream,
                              text: "[Dev Manager dropped \(droppedBytes) bytes of pending output to keep controls responsive.]\n")
            }
            let text = terminalText.consume(data)
            if !text.isEmpty { accumulator.consume(data: text, stream: stream, runID: owner, logBuffer: output) }
            if eof { accumulator.finish(stream: stream, runID: owner, logBuffer: output) }
            output.publish()
        }
        tasks[id] = Task {
            var phase: DependencyPhase
            var cleanupConfirmed = true
            var unresolvedDetail: String?
            var dispatched = false
            var completedResult: DependencyInstallHistory.Record.Result?
            let noRollback = " Changes may remain; nothing was rolled back."
            do {
                try Task.checkCancellation()
                let result = try await backend.execute(approved: review, checkClaim: { projectID, scope in
                    try self.workspaces.check(projectID: projectID, scope: scope, owner: owner)
                }, onDispatch: {
                    dispatched = true
                    output.begin("[INSTALL] \(disclosure.command.outputCommand)", operationID: owner)
                    dependencyStates[id] = .init(phase: .working, disclosure: disclosure, scope: review.scope,
                                                 terminalInput: review.terminalInput)
                }, onOutput: { stream, data in
                    inbox.enqueue(stream: stream == .stdout ? .stdout : .stderr, data: data, eof: false)
                })
                cleanupConfirmed = !result.requiresRetainedClaim
                if !cleanupConfirmed { unresolvedDetail = result.message }
                if result.process.didStart {
                    completedResult = result.cancelled ? .cancelled : result.succeeded ? .succeeded : .failed
                }
                if result.cancelled { phase = .cancelled }
                else { phase = result.succeeded ? .succeeded(result.message) : .failed(result.message + noRollback) }
            } catch {
                cleanupConfirmed = (error as? ManagedStoreError) != .cleanupUnconfirmed
                if !cleanupConfirmed { unresolvedDetail = error.localizedDescription }
                phase = Task.isCancelled || error is CancellationError ? .cancelled : .failed(error.localizedDescription)
            }
            // Complete the display before releasing the lease to another operation.
            if dispatched { inbox.finish() }
            let cleared = workspaces.finishDependencyInstall(projectID: id, owner: owner, cleanupConfirmed: cleanupConfirmed)
            if cleared, let completedResult { dependencyHistory.record(completedResult, for: id) }
            if !cleared {
                let message = unresolvedDetail ?? "Dependency installation ownership could not be cleared from the operation journal."
                phase = .unresolved(message + (dispatched ? noRollback : ""))
            }
            // Nothing about this result establishes current tools or dependencies.
            publish(id, .unchecked)
            tasks[id] = nil
            dependencyStates[id] = .init(phase: phase, disclosure: disclosure, scope: dispatched || !cleared ? review.scope : nil)
            if cleared { inspectProject(id, setupRequested: false) }
        }
        dependencyStates[id] = .init(phase: .pending, disclosure: disclosure, scope: review.scope)
    }

    func cancelDependencyInstall(projectID id: UUID) {
        guard let state = dependencyStates[id] else { return }
        switch state.phase {
        case .approval:
            if let token = state.disclosure?.id { declineDependencyInstall(projectID: id, approvalID: token) }
        case .reviewing, .pending, .working:
            tasks[id]?.cancel()
            dependencyStates[id] = .init(phase: .cancelling, disclosure: state.disclosure, scope: state.scope)
        default: break
        }
    }

    /// Historical display only. It never supplies live state, output, or approval.
    func lastDependencyInstall(projectID id: UUID) -> DependencyInstallHistory.Record? {
        guard dependencyStates[id] == nil, !workspaces.isRecovering, !workspaces.hasDependencyOwnership(projectID: id) else { return nil }
        return dependencyHistory[id]
    }

    private func resetDependencyState(_ id: UUID) {
        dependencyReviews[id] = nil
        dependencyStates[id] = nil
    }

    private func publishCleared(_ id: UUID) {
        states[id] = nil
    }

    /// Dismissing a sheet must not affect a replacement review or an approved install.
    func declineSetup(projectID: UUID, approvalID: UUID) {
        guard let review = reviews[projectID], review.id == approvalID else { return }
        reviews[projectID] = nil
        let saved = review.binding.project.guidedVersions.map {
            Summary(versions: $0, observations: [:], verified: nil)
        }
        publish(projectID, .cancelled, saved)
    }

    func cancel(projectID: UUID) {
        cancelDependencyInstall(projectID: projectID)
        reviews[projectID] = nil
        if let job = jobs[projectID] {
            store?.cancel(job.id)
            return
        }
        if let task = tasks[projectID] {
            task.cancel()
        } else if jobs[projectID] == nil, states[projectID]?.phase == .approval {
            publish(projectID, .cancelled, states[projectID]?.summary)
        }
    }

    var ownedProjectIDs: Set<UUID> { workspaces.mutationProjectIDs }

    func beginTermination() {
        guard !stopping else { return }
        stopping = true
        inventoryWarm?.cancel()
        store?.beginTermination()
        for id in Set(tasks.keys).union(jobs.keys).union(reviews.keys).union(dependencyReviews.keys) { cancel(projectID: id) }
    }

    /// Settles both this workflow and the shared store at app quit. False retains uncertain ownership.
    func cancelAndWait() async -> Bool {
        beginTermination()
        let settled = await store?.cancelAndWait() ?? true
        await inventoryWarm?.value
        while !tasks.isEmpty {
            for task in Array(tasks.values) { await task.value }
        }
        if let store { storeChanged(store.states) }
        return settled && ownedProjectIDs.isEmpty && store?.hasUnconfirmedCleanup != true
    }

    func resume() { store?.resume(); stopping = false }

    private func binding(_ id: UUID) throws -> ProjectSnapshot {
        guard let project = projects.currentProjectForLaunch(id) else { throw ManagedStoreError.stale }
        guard project.isGuided else { throw ProjectWorkflowError.attention(Project.legacySetupMessage) }
        return try ProjectSnapshot(project)
    }

    private func validate(_ expected: ProjectSnapshot) throws {
        try expected.validate(current: projects.currentProjectForLaunch(expected.project.id))
    }

    private func publish(_ id: UUID, _ phase: Phase, _ summary: Summary? = nil, approvalID: UUID? = nil) {
        states[id] = State(phase: phase, summary: summary, approvalID: approvalID)
    }

    private func inspectProject(_ id: UUID, setupRequested: Bool) {
        guard !stopping, tasks[id] == nil, jobs[id] == nil,
              projects.projects.contains(where: { $0.id == id && $0.isGuided }) else { return }
        if setupRequested, reviews[id] != nil || dependencyReviews[id] != nil || workspaces.hasDependencyOwnership(projectID: id) { return }
        if let token = dependencyStates[id]?.disclosure?.id { declineDependencyInstall(projectID: id, approvalID: token) }
        reviews[id] = nil
        tasks[id] = Task {
            defer { tasks[id] = nil }
            do {
                let initial = try binding(id)
                guard let saved = initial.project.guidedVersions else { throw ManagedStoreError.stale }
                let advisory = Summary(versions: saved, observations: [:], verified: nil)
                let pending = saved.node == nil || saved.manager == nil
                if pending && !setupRequested {
                    publish(id, .deferred, advisory)
                    return
                }
                guard let store else {
                    publish(id, .attention(storeIssue ?? "The private tool store is unavailable."), advisory)
                    return
                }
                publish(id, .inspecting, advisory)
                switch try await store.inspectProjectProvider() {
                case .ready: break
                case .missing, .needsRepair:
                    try validate(initial)
                    try Task.checkCancellation()
                    publish(id, .developmentSetup, advisory)
                    return
                case .failed(let detail): throw ProjectWorkflowError.attention(detail)
                case .unresolved(let detail):
                    try validate(initial)
                    publish(id, .unresolved(detail), advisory)
                    return
                case .downloading, .verifying, .cancelled:
                    throw ProjectWorkflowError.attention("Check the private provider in Development Setup, then retry.")
                }
                try validate(initial)
                try Task.checkCancellation()
                var versions = saved
                if pending {
                    publish(id, .discovering, advisory)
                    versions = try await store.withProjectInspection { try await $0.resolveForSetup(saved) }
                    try Task.checkCancellation()
                    try validate(initial)
                }
                let proposed = Summary(versions: versions, observations: [:], verified: nil)
                guard let node = versions.node, let manager = versions.manager else { throw ManagedStoreError.invalid }
                let inputs = Store.Inputs(target: id.uuidString, revision: UUID().uuidString,
                                          requests: requests(node, manager))
                let verification = Verification()
                let approval: Store.Approval?
                let observations: [Tools.Pin: Tools.Observation]
                if setupRequested {
                    let check = completionCheck(for: initial, proposed: proposed, verification: verification)
                    let review = try await store.reviewTools(inputs, completionCheck: check,
                                                             current: revalidation(for: initial, inputs: inputs))
                    approval = review
                    observations = review.observations
                } else {
                    approval = nil
                    observations = try await store.withProjectInspection { try await $0.review(inputs.requests) }
                }
                let observed = Summary(versions: versions, observations: observations, verified: nil)
                try validate(initial)
                try Task.checkCancellation()
                publish(id, .inspecting, observed)
                if observations[node] == .unverified || (observations.values.contains(.unverified) && observed.missing.isEmpty) {
                    publish(id, .attention("Dev Manager could not verify the selected tools. Check the versions in Project Settings. Setup will not replace installed tools."), observed)
                } else if observed.missing.isEmpty && !pending {
                    let lease = setupRequested ? UUID() : nil
                    if let lease { try workspaces.claimSetup(projectID: id, scope: initial.inspection.scope, owner: lease) }
                    defer { if let lease { workspaces.releaseSetup(projectID: id, owner: lease) } }
                    let pairing = try await verify(observed, store: store)
                    if let lease {
                        try workspaces.check(projectID: id, scope: initial.inspection.scope, owner: lease)
                    }
                    try Task.checkCancellation()
                    try publishReady(observed, pairing: pairing, input: initial)
                } else if let approval {
                    let review = Review(id: UUID(), binding: initial, summary: observed, approval: approval, verification: verification)
                    reviews[id] = review
                    publish(id, .approval, observed, approvalID: review.id)
                } else {
                    publish(id, .missing, observed)
                }
            } catch {
                publish(id, phase(for: error), (error as? ManagedStoreError) == .stale ? nil : states[id]?.summary)
            }
        }
        publish(id, .inspecting)
    }

    private func requests(_ node: Tools.Pin, _ manager: Tools.Manager) -> [Store.Request] {
        var result: [Store.Request] = [.init(pin: node, node: node)]
        if case .exact(let pin) = manager { result.append(.init(pin: pin, node: node)) }
        return result
    }

    private func revalidation(for initial: ProjectSnapshot, inputs: Store.Inputs) -> @MainActor @Sendable () throws -> Store.Inputs {
        { [weak self] in
            guard let self else { throw ManagedStoreError.stale }
            let id = initial.project.id
            let job = self.jobs[id]
            try self.validate(job?.review.binding ?? initial)
            if let job {
                try self.workspaces.check(projectID: id, scope: initial.inspection.scope, owner: job.lease)
            }
            return inputs
        }
    }

    private func completionCheck(for initial: ProjectSnapshot, proposed: Summary,
                                 verification: Verification) -> Store.CompletionCheck {
        { [weak self] in
            guard let self, let store = self.store, let job = self.jobs[initial.project.id] else { throw ManagedStoreError.stale }
            self.publish(initial.project.id, .reinspecting, job.review.summary)
            verification.pairing = try await self.verify(proposed, store: store)
        }
    }

    private func verify(_ summary: Summary, store: Store) async throws -> Tools.Selection {
        guard let node = summary.versions.node, let manager = summary.versions.manager else { throw ManagedStoreError.invalid }
        return try await store.withProjectInspection { try await $0.preflight(node: node, manager: manager) }
    }

    private func publishReady(_ observed: Summary, pairing: Tools.Selection, input: ProjectSnapshot) throws {
        let current = try input.validate(current: projects.currentProjectForLaunch(input.project.id))
        let verified = try VerifiedProject(snapshot: current, pairing: pairing)
        publish(input.project.id, .ready, Summary(versions: observed.versions,
                                                  observations: observed.observations, verified: verified))
    }

    private func storeChanged(_ snapshot: [UUID: Store.State]) {
        for (id, job) in jobs where tasks[id] == nil && !retainedUncertain.contains(id) {
            guard let state = snapshot[job.id] else { continue }
            switch state {
            case .waiting: publish(id, .waiting, job.review.summary)
            case .working:
                if states[id]?.phase != .reinspecting { publish(id, .working, job.review.summary) }
            case .unresolved(let detail):
                if store?.unconfirmedToolJob == job.id { retainedUncertain.insert(id) }
                else { release(job, projectID: id) }
                publish(id, .unresolved(detail), job.review.summary)
            case .ready, .failed, .cancelled:
                finish(job, projectID: id, result: state)
            }
        }
    }

    private func finish(_ job: Job, projectID id: UUID, result: Store.State) {
        defer { release(job, projectID: id) }
        let original = job.review.summary
        func currentSummary(_ observations: [Tools.Pin: Tools.Observation]) -> Summary? {
            guard (try? validate(job.review.binding)) != nil else { return nil }
            return Summary(versions: original.versions, observations: observations, verified: nil)
        }
        switch result {
        case .ready:
            guard let pairing = job.review.verification.pairing else {
                publish(id, .failed(ManagedStoreError.stale.localizedDescription))
                return
            }
            let pins = pairing.bundledNpm ? [pairing.node] : [pairing.node, pairing.manager]
            let verified = Summary(versions: original.versions,
                                   observations: Dictionary(uniqueKeysWithValues: pins.map { ($0, .verified) }), verified: nil)
            do {
                try workspaces.check(projectID: id, scope: job.review.binding.inspection.scope, owner: job.lease)
                try publishReady(verified, pairing: pairing, input: job.review.binding)
            } catch {
                publish(id, error is CancellationError ? .cancelled : .failed(error.localizedDescription))
            }
        case .failed(let detail, let observed):
            publish(id, .failed(detail), currentSummary(observed))
        case .cancelled(let observed):
            publish(id, .cancelled, currentSummary(observed))
        default: break
        }
    }

    private func phase(for error: Error) -> Phase {
        if let storeError = error as? ManagedStoreError, storeError == .unresolved || storeError == .cleanupUnconfirmed {
            return .unresolved(error.localizedDescription)
        }
        if error is CancellationError || Task.isCancelled { return .cancelled }
        return .attention(error.localizedDescription)
    }

    private func release(_ job: Job, projectID: UUID) {
        workspaces.releaseSetup(projectID: projectID, owner: job.lease)
        jobs[projectID] = nil
    }
}

private enum ProjectWorkflowError: LocalizedError {
    case attention(String)
    var errorDescription: String? { if case .attention(let detail) = self { return detail }; return nil }
}
