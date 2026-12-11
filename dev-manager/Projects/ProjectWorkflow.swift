import Combine
import Foundation

/// App-owned state. Only explicit confirmation can start setup or dependency installation.
@MainActor
final class ProjectWorkflow: ObservableObject {
    typealias Tools = ManagedToolchain
    typealias Store = ManagedStoreOperations

    struct Draft {
        let resolution: ProjectResolution
        let guidedVersions: GuidedVersions
        fileprivate let inspection: Inspection
        fileprivate let snapshot: Tools.Snapshot
    }

    struct Adoption {
        let resolution: ProjectResolution
        let guidedVersions: GuidedVersions
        fileprivate let binding: Binding
        fileprivate let snapshot: Tools.Snapshot
    }

    struct Summary {
        let resolution: ProjectResolution
        let observations: [Tools.Pin: Tools.Observation]
        /// A current offline effective-version check, never merely cached resolution readiness.
        let pairing: Tools.Selection?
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
    }

    struct DependencyDisclosure {
        let id: UUID
        let command: Tools.DependencyInstallCommand
        let folder: URL
        let effectRoot: String
        let workingFolderIsEffectRoot: Bool
        let affectsWorkspace: Bool
        let lockfile: String?
        let lifecycleWarning: String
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
    }

    @Published private(set) var dependencyStates: [UUID: DependencyState] = [:]
    private let dependencyInstall: DependencyInstall?
    private var dependencyHistory: DependencyInstallHistory
    private var dependencyReviews: [UUID: DependencyInstall.Review] = [:]
    private var dependencyOutput: [UUID: DependencyOutput] = [:]
    private var verifiedBindings: [UUID: Binding] = [:]

    fileprivate struct Inspection: Equatable {
        let metadata: ProjectMetadata
        let scope: WorkspaceScope
    }

    fileprivate struct Binding: Equatable {
        let project: Project
        let inspection: Inspection
    }

    private final class Verification { var pairing: Tools.Selection? }

    private struct Review {
        let id: UUID
        let binding: Binding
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
        unopenedGuidedProjects = Set(projects.projects.filter { $0.guidedScript != nil }.map(\.id))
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
        let inspection = try inspect(folder)
        let resolution = ProjectResolution.resolve(inspection.metadata, using: snapshot, policy: .installedOnly)
        return Draft(resolution: resolution, guidedVersions: try choices(in: resolution), inspection: inspection, snapshot: snapshot)
    }

    func choosingVersions(_ versions: GuidedVersions, in draft: Draft) throws -> Draft {
        let resolution = try staged(draft.inspection.metadata, snapshot: draft.snapshot, versions: versions)
        return Draft(resolution: resolution, guidedVersions: try choices(in: resolution), inspection: draft.inspection, snapshot: draft.snapshot)
    }

    @discardableResult
    func save(_ draft: Draft, command: String = Project.defaultCommand, guidedScript: String? = nil) throws -> Project {
        guard !stopping else { throw ManagedStoreError.stopping }
        let folder = draft.inspection.metadata.registeredFolder
        let current = try inspect(folder)
        guard current.scope.target == draft.inspection.scope.target else { throw ManagedStoreError.stale }
        if let guidedScript {
            guard current == draft.inspection, draft.resolution.command(for: guidedScript) != nil else {
                throw ManagedStoreError.stale
            }
        }
        let project = try projects.addProject(folderURL: folder, command: command, guidedScript: guidedScript,
                                              guidedVersions: guidedScript == nil ? nil : draft.guidedVersions)
        if guidedScript != nil { seed(project.id, draft.resolution) }
        return project
    }

    func previewAdoption(projectID: UUID) async throws -> Adoption {
        let snapshot = try await previewSnapshot()
        let current = try binding(projectID)
        let resolution = try staged(current.inspection.metadata, snapshot: snapshot, retaining: current.project.guidedVersions)
        return Adoption(resolution: resolution, guidedVersions: try choices(in: resolution), binding: current, snapshot: snapshot)
    }

    func choosingVersions(_ versions: GuidedVersions, in adoption: Adoption) throws -> Adoption {
        let resolution = try staged(adoption.binding.inspection.metadata, snapshot: adoption.snapshot,
                                    retaining: adoption.binding.project.guidedVersions, versions: versions)
        return Adoption(resolution: resolution, guidedVersions: try choices(in: resolution), binding: adoption.binding, snapshot: adoption.snapshot)
    }

    /// Missing saved choices may be retained; replacements must come from the inventory shown in this preview.
    /// An existing preference container preserves deferred fields; only new choices get defaults.
    private func staged(_ metadata: ProjectMetadata, snapshot: Tools.Snapshot,
                        retaining saved: GuidedVersions? = nil, versions: GuidedVersions? = nil) throws -> ProjectResolution {
        let defaults = ProjectResolution.resolve(metadata, using: snapshot, policy: .installedOnly)
        func select(_ desired: Tools.Pin?, _ retained: Tools.Pin?, _ choice: ProjectResolution.VersionChoice?,
                    _ requirement: ProjectResolution.Requirement?) throws -> Tools.Pin? {
            guard case .flexible(let installed, _) = choice else {
                guard desired == nil else { throw ManagedStoreError.stale }
                return nil
            }
            let compatible = retained.flatMap { requirement?.matches($0) == true ? $0 : nil }
            if let desired {
                guard desired == compatible || installed.contains(desired) else { throw ManagedStoreError.stale }
                return desired
            }
            return compatible ?? (saved == nil ? installed.first : nil)
        }
        let node = try select(versions?.node, saved?.node, defaults.nodeVersionChoice, defaults.nodeRequirement)
        let pnpm = try select(versions?.pnpm, saved?.pnpm, defaults.managerVersionChoice, defaults.managerRequirement)
        return .resolve(metadata, using: snapshot, preferences: try GuidedVersions(node: node, pnpm: pnpm), policy: .exactOnly)
    }

    private func choices(in resolution: ProjectResolution) throws -> GuidedVersions {
        var node: Tools.Pin?
        var pnpm: Tools.Pin?
        if case .flexible = resolution.nodeVersionChoice { node = resolution.node }
        if case .flexible = resolution.managerVersionChoice, case .exact(let pin) = resolution.manager { pnpm = pin }
        return try GuidedVersions(node: node, pnpm: pnpm)
    }

    func selectGuidedScript(_ script: String, from adoption: Adoption) throws {
        guard !stopping else { throw ManagedStoreError.stopping }
        let id = adoption.binding.project.id
        try checkModeEdit(id)
        try validate(adoption.binding)
        guard adoption.resolution.command(for: script) != nil else { throw ManagedStoreError.stale }
        try projects.selectGuidedScript(script, for: id, guidedVersions: adoption.guidedVersions)
        resetDependencyState(id)
        reviews[id] = nil
        seed(id, adoption.resolution)
    }

    func canEditMode(projectID: UUID) -> Bool {
        !stopping && tasks[projectID] == nil && jobs[projectID] == nil && !runner.hasDependencyOwnership(projectID: projectID)
    }

    func saveCustomCommand(for project: Project, command: String) throws {
        let projectID = project.id
        try checkModeEdit(projectID)
        guard projects.currentProjectForLaunch(projectID) == project else { throw ManagedStoreError.stale }
        try projects.updateCommand(for: projectID, command: command)
        reviews[projectID] = nil
        resetDependencyState(projectID)
        publishCleared(projectID)
    }

    func removeProject(_ project: Project) throws {
        try checkModeEdit(project.id)
        guard runner.canRemove(projectID: project.id) else { throw ProjectRunnerError.projectBusy }
        guard projects.currentProjectForLaunch(project.id) == project else { throw ManagedStoreError.stale }
        try projects.removeProject(id: project.id)
        dependencyHistory.remove(project.id)
        unopenedGuidedProjects.remove(project.id)
        reviews[project.id] = nil
        resetDependencyState(project.id)
        publishCleared(project.id)
    }

    private func checkModeEdit(_ id: UUID) throws {
        guard !stopping else { throw ManagedStoreError.stopping }
        guard canEditMode(projectID: id) else {
            throw ProjectWorkflowError.attention("Wait for the current project check, setup, or dependency installation to finish before changing this project.")
        }
    }

    /// Only the selected, previously saved Guided project receives an automatic check.
    func openSelectedProject(projectID id: UUID) async {
        await seedIfNeeded(projectID: id)
        guard unopenedGuidedProjects.contains(id) else { return }
        await inventoryWarm?.value
        guard !Task.isCancelled, !stopping, projects.currentProjectForLaunch(id)?.guidedScript != nil,
              unopenedGuidedProjects.remove(id) != nil,
              tasks[id] == nil, jobs[id] == nil, reviews[id] == nil, dependencyStates[id] == nil,
              !runner.hasDependencyOwnership(projectID: id), states[id]?.phase == .unchecked else { return }
        refresh(projectID: id)
        await tasks[id]?.value
    }

    /// Cache-only advisory display, without starting provider processes.
    func seedIfNeeded(projectID id: UUID) async {
        guard !stopping, states[id] == nil,
              let project = projects.currentProjectForLaunch(id), project.guidedScript != nil else { return }
        do {
            let snapshot = await store?.projectSnapshot() ?? .init()
            let inspection = try inspect(project.folderURL)
            let resolution = ProjectResolution.resolve(inspection.metadata, using: snapshot, preferences: project.guidedVersions)
            guard !Task.isCancelled, !stopping, states[id] == nil,
                  projects.currentProjectForLaunch(id) == project else { return }
            seed(id, resolution)
        } catch {
            guard !Task.isCancelled, !stopping, states[id] == nil,
                  projects.currentProjectForLaunch(id) == project else { return }
            publish(id, .attention(error.localizedDescription))
        }
    }

    private func seed(_ id: UUID, _ resolution: ProjectResolution) {
        publish(id, .unchecked, Summary(resolution: resolution, observations: [:], pairing: nil))
    }

    /// App-owned, coalesced offline inventory read. Add never calls this.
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

    /// An empty or already consumed review never takes a lease or starts an install job.
    func confirmSetup(projectID: UUID, approvalID: UUID) {
        guard !stopping, tasks[projectID] == nil, jobs[projectID] == nil, let store,
              let review = reviews[projectID], review.id == approvalID, !review.summary.missing.isEmpty else { return }
        reviews[projectID] = nil
        let lease = UUID()
        do {
            try validate(review.binding)
            try runner.claimSetup(projectID: projectID, scope: review.binding.inspection.scope, owner: lease)
            guard let id = store.approve(review.approval) else {
                runner.releaseSetup(projectID: projectID, owner: lease)
                throw ManagedStoreError.stopping
            }
            jobs[projectID] = Job(id: id, lease: lease, review: review)
            storeChanged(store.states)
        } catch {
            publish(projectID, .attention(error.localizedDescription))
        }
    }

    /// Eligibility is advisory; review and confirmation recheck the actual inputs.
    func canReviewDependencies(projectID id: UUID) -> Bool {
        !stopping && dependencyInstall != nil && tasks[id] == nil && jobs[id] == nil
            && reviews[id] == nil && dependencyReviews[id] == nil && verifiedBindings[id] != nil
            && states[id]?.phase == .ready && states[id]?.summary?.pairing != nil && runner.canStart(projectID: id)
    }

    func requestDependencyReview(projectID id: UUID) {
        guard canReviewDependencies(projectID: id), let backend = dependencyInstall,
              let expected = verifiedBindings[id], let pairing = states[id]?.summary?.pairing else { return }
        tasks[id] = Task {
            var refreshAfter = false
            defer {
                tasks[id] = nil
                if refreshAfter { refresh(projectID: id) }
            }
            do {
                try validate(expected)
                let review = try await backend.review(projectID: id, verifiedPairing: pairing)
                try Task.checkCancellation()
                try validate(expected)
                let disclosure = DependencyDisclosure(id: UUID(), command: review.command, folder: review.folder,
                                                      effectRoot: review.effectRoot, workingFolderIsEffectRoot: review.workingFolderIsEffectRoot,
                                                      affectsWorkspace: review.affectsWorkspace,
                                                      lockfile: review.lockfile,
                                                      lifecycleWarning: review.lifecycleWarning)
                dependencyReviews[id] = review
                dependencyStates[id] = .init(phase: .approval, disclosure: disclosure, scope: nil)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                dependencyStates[id] = .init(phase: cancelled ? .cancelled : .failed(error.localizedDescription),
                                             disclosure: nil, scope: nil)
                refreshAfter = !cancelled
            }
        }
        dependencyOutput[id] = nil
        dependencyStates[id] = .init(phase: .reviewing, disclosure: nil, scope: nil)
    }

    func declineDependencyInstall(projectID id: UUID, approvalID: UUID) {
        guard dependencyStates[id]?.disclosure?.id == approvalID, dependencyReviews.removeValue(forKey: id) != nil else { return }
        dependencyStates[id] = .init(phase: .cancelled, disclosure: nil, scope: nil)
    }

    /// The displayed token is single-use. Acquire durable ownership before yielding.
    func confirmDependencyInstall(projectID id: UUID, approvalID: UUID) {
        guard !stopping, tasks[id] == nil, jobs[id] == nil, let backend = dependencyInstall,
              let disclosure = dependencyStates[id]?.disclosure, disclosure.id == approvalID,
              let review = dependencyReviews.removeValue(forKey: id) else { return }
        let owner = UUID()
        do {
            try backend.validateApproval(review)
            try runner.claimDependencyInstall(projectID: id, scope: review.scope, owner: owner)
        } catch {
            dependencyStates[id] = .init(phase: .failed(error.localizedDescription), disclosure: disclosure, scope: nil)
            if (error as? ManagedStoreError) == .stale { refresh(projectID: id) }
            return
        }
        let output = DependencyOutput()
        dependencyOutput[id] = output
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
                    try self.runner.checkSetup(projectID: projectID, scope: scope, owner: owner)
                }, onDispatch: {
                    dispatched = true
                    dependencyStates[id] = .init(phase: .working, disclosure: disclosure, scope: review.scope)
                }, onOutput: { stream, data in output.append(data, stream: stream) })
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
            let cleared = runner.finishDependencyInstall(projectID: id, owner: owner, cleanupConfirmed: cleanupConfirmed)
            if cleared, let completedResult { dependencyHistory.record(completedResult, for: id) }
            if !cleared {
                let message = unresolvedDetail ?? "Dependency installation ownership could not be cleared from the operation journal."
                phase = .unresolved(message + (dispatched ? noRollback : ""))
            }
            // Nothing about this result establishes current tools or dependencies.
            let previous = states[id]?.summary?.pairing
            publish(id, .unchecked)
            tasks[id] = nil
            dependencyStates[id] = .init(phase: phase, disclosure: disclosure, scope: dispatched || !cleared ? review.scope : nil)
            if cleared { inspectProject(id, setupRequested: false, retaining: previous) }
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
        guard dependencyStates[id] == nil, !runner.isRecovering, !runner.hasDependencyOwnership(projectID: id) else { return nil }
        return dependencyHistory[id]
    }

    /// Poll while pending/working for live output; final output remains readable until the next review.
    func dependencyOutputSnapshot(projectID id: UUID) -> (stdout: String, stderr: String) {
        dependencyOutput[id]?.snapshot() ?? ("", "")
    }

    private func resetDependencyState(_ id: UUID) {
        dependencyReviews[id] = nil
        dependencyStates[id] = nil
        dependencyOutput[id] = nil
    }

    private func publishCleared(_ id: UUID) {
        verifiedBindings[id] = nil
        states[id] = nil
    }

    /// Dismissing a sheet must not affect a replacement review or an approved install.
    func declineSetup(projectID: UUID, approvalID: UUID) {
        guard let review = reviews[projectID], review.id == approvalID else { return }
        reviews[projectID] = nil
        publish(projectID, .cancelled, review.summary)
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

    var ownedProjectIDs: Set<UUID> {
        Set(jobs.keys).union(dependencyStates.compactMap { id, state in
            switch state.phase {
            case .pending, .working, .unresolved: return id
            case .cancelling: return state.scope == nil ? nil : id
            default: return nil
            }
        })
    }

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

    private func inspect(_ folder: URL) throws -> Inspection {
        try Project.validate(folderURL: folder, command: Project.defaultCommand)
        let target = try WorkspaceScope.Directory(folder)
        let metadata = ProjectMetadataReader.inspect(folder)
        let scope = try WorkspaceScope(folder: folder, metadata: metadata)
        guard target == scope.target else { throw ManagedStoreError.stale }
        return Inspection(metadata: metadata, scope: scope)
    }

    private func binding(_ id: UUID) throws -> Binding {
        guard let project = projects.currentProjectForLaunch(id) else { throw ManagedStoreError.stale }
        return Binding(project: project, inspection: try inspect(project.folderURL))
    }

    private func validate(_ expected: Binding) throws {
        guard (try? binding(expected.project.id)) == expected else { throw ManagedStoreError.stale }
    }

    private func publish(_ id: UUID, _ phase: Phase, _ summary: Summary? = nil, approvalID: UUID? = nil, verified: Binding? = nil) {
        verifiedBindings[id] = verified
        states[id] = State(phase: phase, summary: summary, approvalID: approvalID)
    }

    private func inspectProject(_ id: UUID, setupRequested: Bool, retaining pairing: Tools.Selection? = nil) {
        guard !stopping, tasks[id] == nil, jobs[id] == nil else { return }
        if setupRequested, reviews[id] != nil || dependencyReviews[id] != nil || runner.hasDependencyOwnership(projectID: id) { return }
        if let token = dependencyStates[id]?.disclosure?.id { declineDependencyInstall(projectID: id, approvalID: token) }
        let previous = pairing ?? states[id]?.summary?.pairing
        reviews[id] = nil
        tasks[id] = Task {
            defer { tasks[id] = nil }
            do {
                let initial = try binding(id)
                guard let script = initial.project.guidedScript else { publishCleared(id); return }
                let snapshot = await store?.projectSnapshot() ?? .init()
                let metadata = initial.inspection.metadata
                let local = ProjectResolution.resolve(metadata, using: snapshot, preferences: initial.project.guidedVersions)
                let advisory = Summary(resolution: local, observations: [:], pairing: nil)
                try validate(initial)
                try Task.checkCancellation()
                guard local.command(for: script) != nil else {
                    let detail = local.diagnostics.last { $0.level == .attention }?.message
                    publish(id, .attention(detail ?? "The selected script is no longer declared."), advisory)
                    return
                }
                guard let store else {
                    publish(id, .attention(storeIssue ?? "The private tool store is unavailable."), advisory)
                    return
                }
                publish(id, .inspecting, advisory)
                switch try await store.inspectProjectProvider() {
                case .ready: break
                case .missing:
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
                let resolution = try await store.withProjectInspection { tools in
                    try await resolve(initial, tools: tools, previous: previous, discover: setupRequested)
                }
                try Task.checkCancellation()
                try validate(initial)
                let proposed = Summary(resolution: resolution, observations: [:], pairing: nil)
                guard resolution.command(for: script) != nil else {
                    publish(id, .attention(resolution.diagnostics.last?.message ?? "Review the selected script and requirements."), proposed)
                    return
                }
                guard let node = resolution.node, let manager = resolution.manager else {
                    publish(id, .deferred, proposed)
                    return
                }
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
                let observed = Summary(resolution: resolution, observations: observations, pairing: nil)
                try validate(initial)
                try Task.checkCancellation()
                publish(id, .inspecting, observed)
                if observations[node] == .unverified || (observations.values.contains(.unverified) && observed.missing.isEmpty) {
                    publish(id, .attention("Installed tools could not be verified. Setup will not replace them."), observed)
                } else if observed.missing.isEmpty {
                    let lease = setupRequested ? UUID() : nil
                    if let lease { try runner.claimSetup(projectID: id, scope: initial.inspection.scope, owner: lease) }
                    defer { if let lease { runner.releaseSetup(projectID: id, owner: lease) } }
                    let pairing = try await verify(observed, store: store)
                    if let lease {
                        try runner.checkSetup(projectID: id, scope: initial.inspection.scope, owner: lease)
                    }
                    try validate(initial)
                    try Task.checkCancellation()
                    let summary = try verifiedSummary(observed, pairing: pairing, input: initial)
                    if setupRequested { try persistDeferredChoices(from: observed.resolution, input: initial) }
                    publish(id, .ready, summary, verified: verifiedBinding(after: initial))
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

    private func resolve(_ input: Binding, tools: Tools, previous: Tools.Selection?, discover: Bool) async throws -> ProjectResolution {
        let metadata = input.inspection.metadata
        let id = input.project.id
        if let saved = input.project.guidedVersions {
            var resolution = ProjectResolution.resolve(metadata, using: await tools.snapshot(), preferences: saved)
            guard discover, resolution.status == .deferredDiscovery else { return resolution }
            let inventory = try await tools.refreshInstalledVersions()
            resolution = .resolve(metadata, using: inventory, preferences: saved, policy: .installedOnly)
            guard resolution.status == .deferredDiscovery else { return resolution }
            var node = resolution.node
            var pnpm = try choices(in: resolution).pnpm
            for requirement in resolution.deferred {
                try validate(input)
                try Task.checkCancellation()
                publish(id, .discovering, Summary(resolution: resolution, observations: [:], pairing: nil))
                if requirement.tool == .node {
                    if case .flexible(_, .latestLTS) = resolution.nodeVersionChoice {
                        let pin = try await tools.discoverLatestNodeLTSForSetup()
                        guard requirement.matches(pin) else {
                            throw ProjectWorkflowError.attention("The latest Node LTS does not satisfy the current requirements.")
                        }
                        node = pin
                    } else {
                        node = try await tools.discoverForSetup(.node, fresh: true, matching: requirement.matches)
                    }
                } else {
                    pnpm = try await tools.discoverForSetup(requirement.tool, on: node, fresh: true, matching: requirement.matches)
                }
            }
            // Do not turn a repository declaration into a preference.
            if case .fixed = resolution.nodeVersionChoice { node = nil }
            return .resolve(metadata, using: inventory, preferences: try GuidedVersions(node: node, pnpm: pnpm))
        }
        let prior = await tools.snapshot()
        let cached = ProjectResolution.resolve(metadata, using: prior)
        func proposal() async -> ProjectResolution {
            .resolve(metadata, using: await tools.snapshot(), retainingDefaultNode: previous?.node ?? cached.node,
                     retainingDefaultManager: previous?.manager)
        }
        let declarations = ProjectResolution.resolve(metadata, using: .init())
        if declarations.node == nil { try await refreshInventory(.node, tools: tools) }
        var result = await proposal()
        if discover, result.node == nil, let requirement = result.deferred.first(where: { $0.tool == .node }) {
            try validate(input)
            try Task.checkCancellation()
            publish(id, .discovering, Summary(resolution: result, observations: [:], pairing: nil))
            _ = try await tools.discoverForSetup(.node, matching: requirement.matches)
            result = await proposal()
        }
        if let node = result.node, let requirement = result.managerRequirement,
           result.status != .attention, declarations.manager == nil {
            try await refreshInventory(requirement.tool, on: node, tools: tools)
            result = await proposal()
            if discover, result.deferred.contains(where: { $0.tool == requirement.tool }) {
                try validate(input)
                try Task.checkCancellation()
                publish(id, .discovering, Summary(resolution: result, observations: [:], pairing: nil))
                _ = try await tools.discoverForSetup(requirement.tool, on: node, matching: requirement.matches)
                result = await proposal()
            }
        }
        return result
    }

    private func refreshInventory(_ tool: Tools.Tool, on node: Tools.Pin? = nil, tools: Tools) async throws {
        do { try await tools.refreshOffline(tool, on: node) }
        catch Tools.Attention.missing { /* The context or the selected Node is not installed. */ }
    }

    private func requests(_ node: Tools.Pin, _ manager: Tools.Manager) -> [Store.Request] {
        var result: [Store.Request] = [.init(pin: node, node: node)]
        if case .exact(let pin) = manager { result.append(.init(pin: pin, node: node)) }
        return result
    }

    private func revalidation(for initial: Binding, inputs: Store.Inputs) -> @MainActor @Sendable () throws -> Store.Inputs {
        { [weak self] in
            guard let self else { throw ManagedStoreError.stale }
            try self.validate(initial)
            let id = initial.project.id
            if let job = self.jobs[id] {
                try self.runner.checkSetup(projectID: id, scope: initial.inspection.scope, owner: job.lease)
            }
            return inputs
        }
    }

    private func completionCheck(for initial: Binding, proposed: Summary,
                                 verification: Verification) -> Store.CompletionCheck {
        { [weak self] in
            guard let self, let store = self.store, let job = self.jobs[initial.project.id] else { throw ManagedStoreError.stale }
            self.publish(initial.project.id, .reinspecting, job.review.summary)
            verification.pairing = try await self.verify(proposed, store: store)
        }
    }

    private func verify(_ summary: Summary, store: Store) async throws -> Tools.Selection {
        guard let node = summary.resolution.node, let manager = summary.resolution.manager else { throw ManagedStoreError.invalid }
        let pairing = try await store.withProjectInspection { try await $0.preflight(node: node, manager: manager) }
        guard summary.resolution.managerRequirement?.matches(pairing.manager) == true else {
            throw ProjectWorkflowError.attention("\(pairing.manager.name) does not satisfy the declared manager requirements. No substitute was selected.")
        }
        return pairing
    }

    private func persistDeferredChoices(from resolution: ProjectResolution, input: Binding) throws {
        guard !stopping else { throw CancellationError() }
        guard let saved = input.project.guidedVersions else { return }
        let proposed = try choices(in: resolution)
        let updated = try GuidedVersions(node: saved.node ?? proposed.node, pnpm: saved.pnpm ?? proposed.pnpm)
        if saved != updated { try projects.updateGuidedVersions(updated, for: input.project.id) }
    }

    private func verifiedBinding(after input: Binding) -> Binding? {
        projects.currentProjectForLaunch(input.project.id).map { Binding(project: $0, inspection: input.inspection) }
    }

    private func verifiedSummary(_ observed: Summary, pairing: Tools.Selection, input: Binding) throws -> Summary {
        let facts = Tools.Snapshot(nodes: [pairing.node], selections: [pairing])
        return Summary(resolution: .resolve(input.inspection.metadata, using: facts, preferences: try choices(in: observed.resolution)),
                       observations: observed.observations, pairing: pairing)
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
        let current = (try? binding(id)) == job.review.binding
        switch result {
        case .ready:
            guard current, let pairing = job.review.verification.pairing else {
                publish(id, .failed(ManagedStoreError.stale.localizedDescription))
                return
            }
            let pins = pairing.bundledNpm ? [pairing.node] : [pairing.node, pairing.manager]
            let verified = Summary(resolution: original.resolution,
                                   observations: Dictionary(uniqueKeysWithValues: pins.map { ($0, .verified) }), pairing: nil)
            do {
                try runner.checkSetup(projectID: id, scope: job.review.binding.inspection.scope, owner: job.lease)
                let summary = try verifiedSummary(verified, pairing: pairing, input: job.review.binding)
                try persistDeferredChoices(from: original.resolution, input: job.review.binding)
                publish(id, .ready, summary, verified: verifiedBinding(after: job.review.binding))
            } catch {
                publish(id, error is CancellationError ? .cancelled : .failed(error.localizedDescription))
            }
        case .failed(let detail, let observed):
            publish(id, .failed(detail), current ? Summary(resolution: original.resolution, observations: observed, pairing: nil) : nil)
        case .cancelled(let observed):
            publish(id, .cancelled, current ? Summary(resolution: original.resolution, observations: observed, pairing: nil) : nil)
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
        runner.releaseSetup(projectID: projectID, owner: job.lease)
        jobs[projectID] = nil
    }
}

private enum ProjectWorkflowError: LocalizedError {
    case attention(String)
    var errorDescription: String? { if case .attention(let detail) = self { return detail }; return nil }
}

/// A single bounded preview per project; pipe drain workers never enqueue actor work.
nonisolated private final class DependencyOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func append(_ data: Data, stream: ProvisioningOwnedProcess.Stream) {
        lock.lock(); defer { lock.unlock() }
        switch stream {
        case .stdout: Self.append(data, to: &stdout)
        case .stderr: Self.append(data, to: &stderr)
        }
    }

    private static func append(_ data: Data, to buffer: inout Data) {
        buffer.append(contentsOf: data.prefix(64 * 1024 - buffer.count))
    }

    func snapshot() -> (stdout: String, stderr: String) {
        lock.lock()
        let bytes = (stdout, stderr)
        lock.unlock()
        return (String(decoding: bytes.0, as: UTF8.self), String(decoding: bytes.1, as: UTF8.self))
    }
}
