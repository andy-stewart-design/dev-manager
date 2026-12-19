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

    private let installs: DependencyInstallCoordinator
    var dependencyStates: [UUID: DependencyInstallCoordinator.State] { installs.states }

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
    private var subscriptions: Set<AnyCancellable> = []

    init(projects: ProjectStore, runner: ProjectRunner, store: Store?, storeIssue: String? = nil, dependencyInstall: DependencyInstall? = nil) {
        self.projects = projects
        unopenedGuidedProjects = Set(projects.projects.filter(\.isGuided).map(\.id))
        self.runner = runner
        self.store = store
        self.storeIssue = storeIssue
        installs = DependencyInstallCoordinator(
            backend: dependencyInstall ?? store.map { DependencyInstall(projects: projects, store: $0) },
            workspaces: runner.workspaces, output: runner.output, settingsURL: projects.settingsURL
        )
        installs.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        store?.$states.sink { [weak self] snapshot in self?.storeChanged(snapshot) }.store(in: &subscriptions)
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
        let inspection = try await ProjectInspection.read(folder)
        try Task.checkCancellation()
        return Draft(inspection: inspection, inventory: snapshot)
    }

    @discardableResult
    func save(_ draft: Draft, guidedScript: String?) async throws -> Project {
        guard !stopping else { throw ManagedStoreError.stopping }
        let folder = draft.inspection.metadata.registeredFolder
        guard draft.original == nil, draft.inspection.metadata.recognized,
              let selection = draft.selection else { throw ManagedStoreError.stale }
        let current = try await ProjectInspection.read(folder)
        try Task.checkCancellation()
        guard !stopping else { throw ManagedStoreError.stopping }
        guard draft.inspection.scope == current.scope, current.metadata.recognized else { throw ManagedStoreError.stale }
        if let guidedScript { try draft.inspection.validateScript(guidedScript, against: current) }
        let project = try projects.addProject(inspection: current, guidedScript: guidedScript, selection: selection)
        seed(project.id, selection)
        return project
    }

    func previewSettings(projectID: UUID) async throws -> Draft {
        let snapshot = try await previewSnapshot()
        let current = try await binding(projectID)
        return Draft(inspection: current.inspection, inventory: snapshot, original: current.project)
    }

    func saveSettings(_ draft: Draft, script: String?) async throws {
        guard let project = draft.original, let selection = draft.selection else { throw ManagedStoreError.stale }
        let id = project.id
        try checkProjectEdit(id)
        let current = try await binding(id)
        try checkProjectEdit(id)
        guard current.project == project, draft.inspection.scope == current.inspection.scope else {
            throw ManagedStoreError.stale
        }
        if let script { try draft.inspection.validateScript(script, against: current.inspection) }
        try projects.saveSelection(selection, script: script, for: id)
        installs.reset(projectID: id)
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
        installs.removeProject(project.id)
        runner.output.remove(projectID: project.id)
        unopenedGuidedProjects.remove(project.id)
        reviews[project.id] = nil
        states[project.id] = nil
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
              !workspaces.hasDependencyOwnership(projectID: id), case .unchecked = states[id] else { return }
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
        states[id] = .unchecked(Summary(versions: selection, observations: [:]))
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
              let review = reviews[projectID], review.id == approvalID else { return }
        reviews[projectID] = nil
        let lease = UUID()
        do {
            guard projects.currentProjectForLaunch(projectID) == review.binding.project else { throw ManagedStoreError.stale }
            try workspaces.claimSetup(projectID: projectID, scope: review.binding.inspection.scope, owner: lease)
        } catch {
            states[projectID] = .attention(error.localizedDescription)
            return
        }
        tasks[projectID] = Task { await queueSetup(review, lease: lease, store: store) }
        states[projectID] = .inspecting(review.summary)
    }

    private func queueSetup(_ approval: Review, lease: UUID, store: Store) async {
        var review = approval
        let project = review.binding.project
        let id = project.id
        do {
            try await workspaces.check(projectID: id, scope: review.binding.inspection.scope, owner: lease)
            try await validate(review.binding)
            if project.guidedVersions != review.summary.versions {
                try projects.saveSelection(review.summary.versions, script: project.guidedScript, for: id)
                var expected = project
                expected.guidedVersions = review.summary.versions
                let saved = try await binding(id)
                guard saved.inspection.scope == review.binding.inspection.scope, saved.project == expected else {
                    throw ManagedStoreError.stale
                }
                review.binding = saved
            }
            tasks[id] = nil
            if review.summary.missing.isEmpty {
                workspaces.releaseSetup(projectID: id, owner: lease)
                refresh(projectID: id)
                return
            }
            guard let jobID = store.approve(review.approval) else { throw ManagedStoreError.stopping }
            jobs[id] = Job(id: jobID, lease: lease, review: review)
            storeChanged(store.states)
        } catch {
            tasks[id] = nil
            workspaces.releaseSetup(projectID: id, owner: lease)
            states[id] = inspectionFailure(error, summary: nil)
        }
    }

    private func canUseTools(_ id: UUID) -> Bool {
        !stopping && tasks[id] == nil && jobs[id] == nil && reviews[id] == nil && !installs.hasApproval(for: id)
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
        guard canUseTools(id), let verified = states[id]?.readyProject else { return false }
        return installs.canReview(verified)
    }

    func requestDependencyReview(projectID id: UUID) {
        guard canReviewDependencies(projectID: id), let verified = states[id]?.readyProject else { return }
        tasks[id] = installs.requestReview(verified) { [weak self] in self?.installFinished(id, $0) }
    }

    func declineDependencyInstall(projectID id: UUID, approvalID: UUID) {
        installs.decline(projectID: id, approvalID: approvalID)
    }

    func confirmDependencyInstall(projectID id: UUID, approvalID: UUID) {
        guard !stopping, tasks[id] == nil, jobs[id] == nil else { return }
        if let task = installs.confirm(projectID: id, approvalID: approvalID, completion: { [weak self] in
            self?.installFinished(id, $0)
        }) {
            tasks[id] = task
        }
    }

    private func installFinished(_ id: UUID, _ followUp: DependencyInstallCoordinator.FollowUp) {
        tasks[id] = nil
        switch followUp {
        case .none: break
        case .invalidateTools: states[id] = .unchecked(nil)
        case .refreshTools:
            states[id] = .unchecked(nil)
            refresh(projectID: id)
        }
    }

    func cancelDependencyInstall(projectID id: UUID) {
        installs.cancel(projectID: id, task: tasks[id])
    }

    func lastDependencyInstall(projectID id: UUID) -> DependencyInstallHistory.Record? {
        installs.lastInstall(projectID: id)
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
                try await workspaces.check(projectID: id, scope: review.scope, owner: review.id)
                guard projects.currentProjectForLaunch(id) == project else { throw ManagedStoreError.stale }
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

    /// Dismissing a sheet must not affect a replacement review or an approved install.
    func declineSetup(projectID: UUID, approvalID: UUID) {
        guard let review = reviews[projectID], review.id == approvalID else { return }
        reviews[projectID] = nil
        let saved = review.binding.project.guidedVersions.map {
            Summary(versions: $0, observations: [:])
        }
        states[projectID] = .cancelled(saved)
    }

    func cancel(projectID: UUID) {
        cancelDependencyInstall(projectID: projectID)
        reviews[projectID] = nil
        if let job = jobs[projectID], tasks[projectID] == nil {
            store?.cancel(job.id)
            return
        }
        if let task = tasks[projectID] {
            task.cancel()
        } else if case .approval(_, let summary) = states[projectID] {
            states[projectID] = .cancelled(summary)
        }
    }

    var ownedProjectIDs: Set<UUID> { workspaces.mutationProjectIDs }

    func beginTermination() {
        guard !stopping else { return }
        stopping = true
        inventoryWarm?.cancel()
        store?.beginTermination()
        installs.declineAllApprovals()
        for id in Set(tasks.keys).union(jobs.keys).union(reviews.keys) { cancel(projectID: id) }
    }

    /// Settles both this workflow and the shared store at app quit. False retains uncertain ownership.
    func cancelAndWait() async -> Bool {
        beginTermination()
        let settled = await store?.cancelAndWait() ?? true
        await inventoryWarm?.value
        if let store { storeChanged(store.states) }
        while !tasks.isEmpty {
            for task in Array(tasks.values) { await task.value }
        }
        return settled && ownedProjectIDs.isEmpty && store?.hasUnconfirmedCleanup != true
    }

    func resume() { store?.resume(); stopping = false }

    private func binding(_ id: UUID) async throws -> ProjectSnapshot {
        guard let project = projects.projects.first(where: { $0.id == id }) else { throw ManagedStoreError.stale }
        guard project.isGuided else { throw ProjectWorkflowError.attention(Project.legacySetupMessage) }
        let inspection = try await ProjectInspection.read(project.folderURL)
        try Task.checkCancellation()
        guard projects.currentProjectForLaunch(id) == project else { throw ManagedStoreError.stale }
        return ProjectSnapshot(project: project, inspection: inspection)
    }

    @discardableResult
    private func validate(_ expected: ProjectSnapshot) async throws -> ProjectSnapshot {
        let fresh = try await expected.refreshed()
        try Task.checkCancellation()
        guard projects.currentProjectForLaunch(expected.project.id) == expected.project else { throw ManagedStoreError.stale }
        return fresh
    }

    private func inspectProject(_ id: UUID, setupRequested: Bool) {
        guard !stopping, tasks[id] == nil, jobs[id] == nil,
              projects.projects.contains(where: { $0.id == id && $0.isGuided }) else { return }
        if setupRequested, reviews[id] != nil || installs.hasApproval(for: id) || workspaces.hasDependencyOwnership(projectID: id) { return }
        if case .approval(let disclosure) = dependencyStates[id] {
            installs.decline(projectID: id, approvalID: disclosure.id)
        }
        reviews[id] = nil
        tasks[id] = Task {
            defer { tasks[id] = nil }
            do {
                let initial = try await binding(id)
                guard let saved = initial.project.guidedVersions else { throw ManagedStoreError.stale }
                let advisory = Summary(versions: saved, observations: [:])
                let pending = saved.node == nil || saved.manager == nil
                if pending && !setupRequested {
                    states[id] = .deferred(advisory)
                    return
                }
                guard let store else {
                    states[id] = .attention(storeIssue ?? "The private tool store is unavailable.", advisory)
                    return
                }
                states[id] = .inspecting(advisory)
                switch try await store.inspectProjectProvider() {
                case .ready: break
                case .missing, .needsRepair:
                    try await validate(initial)
                    states[id] = .developmentSetup(advisory)
                    return
                case .failed(let detail): throw ProjectWorkflowError.attention(detail)
                case .unresolved(let detail):
                    try await validate(initial)
                    states[id] = .unresolved(detail, advisory)
                    return
                case .downloading, .verifying, .cancelled:
                    throw ProjectWorkflowError.attention("Check the private provider in Development Setup, then retry.")
                }
                try await validate(initial)
                var versions = saved
                if pending {
                    states[id] = .discovering(advisory)
                    versions = try await store.withProjectInspection { try await $0.resolveForSetup(saved) }
                    try Task.checkCancellation()
                    try await validate(initial)
                }
                let proposed = Summary(versions: versions, observations: [:])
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
                let observed = Summary(versions: versions, observations: observations)
                try await validate(initial)
                states[id] = .inspecting(observed)
                if observations[node] == .unverified || (observations.values.contains(.unverified) && observed.missing.isEmpty) {
                    states[id] = .attention("Dev Manager could not verify the selected tools. Check the versions in Project Settings. Setup will not replace installed tools.", observed)
                } else if observed.missing.isEmpty && !pending {
                    let lease = setupRequested ? UUID() : nil
                    if let lease { try workspaces.claimSetup(projectID: id, scope: initial.inspection.scope, owner: lease) }
                    defer { if let lease { workspaces.releaseSetup(projectID: id, owner: lease) } }
                    if let lease {
                        try await workspaces.check(projectID: id, scope: initial.inspection.scope, owner: lease)
                    }
                    let pairing = try await verify(observed, store: store)
                    if let lease {
                        try await workspaces.check(projectID: id, scope: initial.inspection.scope, owner: lease)
                    }
                    try await publishReady(observed, pairing: pairing, input: initial)
                } else if let approval {
                    let review = Review(id: UUID(), binding: initial, summary: observed, approval: approval, verification: verification)
                    reviews[id] = review
                    states[id] = .approval(id: review.id, summary: observed)
                } else {
                    states[id] = .missing(observed)
                }
            } catch {
                let summary = (error as? ManagedStoreError) == .stale ? nil : states[id]?.summary
                states[id] = inspectionFailure(error, summary: summary)
            }
        }
        states[id] = .inspecting(nil)
    }

    private func requests(_ node: Tools.Pin, _ manager: Tools.Manager) -> [Store.Request] {
        var result: [Store.Request] = [.init(pin: node, node: node)]
        if case .exact(let pin) = manager { result.append(.init(pin: pin, node: node)) }
        return result
    }

    private func revalidation(for initial: ProjectSnapshot, inputs: Store.Inputs) -> @MainActor @Sendable () async throws -> Store.Inputs {
        { [weak self] in
            guard let self else { throw ManagedStoreError.stale }
            let id = initial.project.id
            let job = self.jobs[id]
            if let job {
                try await self.workspaces.check(projectID: id, scope: initial.inspection.scope, owner: job.lease)
            }
            try await self.validate(job?.review.binding ?? initial)
            return inputs
        }
    }

    private func completionCheck(for initial: ProjectSnapshot, proposed: Summary,
                                 verification: Verification) -> Store.CompletionCheck {
        { [weak self] in
            guard let self, let store = self.store, let job = self.jobs[initial.project.id] else { throw ManagedStoreError.stale }
            self.states[initial.project.id] = .reinspecting(job.review.summary)
            verification.pairing = try await self.verify(proposed, store: store)
        }
    }

    private func verify(_ summary: Summary, store: Store) async throws -> Tools.Selection {
        guard let node = summary.versions.node, let manager = summary.versions.manager else { throw ManagedStoreError.invalid }
        return try await store.withProjectInspection { try await $0.preflight(node: node, manager: manager) }
    }

    private func publishReady(_ observed: Summary, pairing: Tools.Selection, input: ProjectSnapshot) async throws {
        let current = try await validate(input)
        let verified = try VerifiedProject(snapshot: current, pairing: pairing)
        states[input.project.id] = .ready(observed, verified)
    }

    private func storeChanged(_ snapshot: [UUID: Store.State]) {
        for (id, job) in jobs where tasks[id] == nil && !retainedUncertain.contains(id) {
            guard let state = snapshot[job.id] else { continue }
            switch state {
            case .waiting: states[id] = .waiting(job.review.summary)
            case .working:
                if case .reinspecting = states[id] { continue }
                states[id] = .working(job.review.summary)
            case .unresolved(let detail):
                if store?.unconfirmedToolJob == job.id { retainedUncertain.insert(id) }
                else { release(job, projectID: id) }
                states[id] = .unresolved(detail, job.review.summary)
            case .ready, .failed, .cancelled:
                // Store publication is synchronous. Keep the job and lease until
                // the final project scan settles; Quit joins this task too.
                tasks[id] = Task {
                    defer { tasks[id] = nil; release(job, projectID: id) }
                    await finish(job, projectID: id, result: state)
                }
            }
        }
    }

    private func finish(_ job: Job, projectID id: UUID, result: Store.State) async {
        let original = job.review.summary
        func currentSummary(_ observations: [Tools.Pin: Tools.Observation]) async -> Summary? {
            guard (try? await validate(job.review.binding)) != nil else { return nil }
            return Summary(versions: original.versions, observations: observations)
        }
        switch result {
        case .ready:
            guard let pairing = job.review.verification.pairing else {
                states[id] = .failed(ManagedStoreError.stale.localizedDescription)
                return
            }
            let pins = pairing.bundledNpm ? [pairing.node] : [pairing.node, pairing.manager]
            let verified = Summary(versions: original.versions,
                                   observations: Dictionary(uniqueKeysWithValues: pins.map { ($0, .verified) }))
            do {
                try await workspaces.check(projectID: id, scope: job.review.binding.inspection.scope, owner: job.lease)
                try await publishReady(verified, pairing: pairing, input: job.review.binding)
            } catch {
                states[id] = error is CancellationError ? .cancelled(nil) : .failed(error.localizedDescription)
            }
        case .failed(let detail, let observed):
            states[id] = .failed(detail, await currentSummary(observed))
        case .cancelled(let observed):
            states[id] = .cancelled(await currentSummary(observed))
        default: break
        }
    }

    private func inspectionFailure(_ error: Error, summary: Summary?) -> State {
        if let storeError = error as? ManagedStoreError, storeError == .unresolved || storeError == .cleanupUnconfirmed {
            return .unresolved(error.localizedDescription, summary)
        }
        if error is CancellationError || Task.isCancelled { return .cancelled(summary) }
        return .attention(error.localizedDescription, summary)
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
