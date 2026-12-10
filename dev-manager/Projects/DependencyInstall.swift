import Foundation

/// Separate from Run and setup. Holds no queue or workspace claim; the caller
/// must keep its claim through the result and retain it on unresolved cleanup.
@MainActor
final class DependencyInstall {
    final class Review {
        let projectID: UUID
        let command: ManagedToolchain.DependencyInstallCommand
        let folder: URL
        let scope: WorkspaceScope
        let lockfile: String?
        let effectRoot: String
        var workingFolderIsEffectRoot: Bool { binding.metadata.package?.folder == effectRoot }
        var affectsWorkspace: Bool { !workingFolderIsEffectRoot || !binding.inputs.members.isEmpty }
        let lifecycleWarning = "Installation can run project and dependency lifecycle scripts with your privileges. Changes are not rolled back. Deliberately detached or external processes may escape cleanup."

        fileprivate weak var issuer: DependencyInstall?
        fileprivate let binding: Binding
        fileprivate let tools: [DependencyFileStamp]
        fileprivate let manager: ManagedToolchain.Manager
        fileprivate let requirement: ProjectResolution.Requirement

        fileprivate init(issuer: DependencyInstall, binding: Binding, command: ManagedToolchain.DependencyInstallCommand,
                         tools: [DependencyFileStamp], manager: ManagedToolchain.Manager, requirement: ProjectResolution.Requirement) {
            self.issuer = issuer
            self.binding = binding
            self.command = command
            self.tools = tools
            self.manager = manager
            self.requirement = requirement
            projectID = binding.project.id
            folder = binding.project.folderURL
            scope = binding.scope
            lockfile = binding.inputs.lockfile
            effectRoot = binding.inputs.root
        }
    }

    struct Outcome {
        let process: ProvisioningProcessResult
        let cancelled: Bool
        /// Changes may come from an approved lifecycle script or from outside the app.
        let inputsChanged: Bool
        let scope: WorkspaceScope

        var succeeded: Bool { process.succeeded && !cancelled && !inputsChanged }
        var requiresRetainedClaim: Bool { process.cleanupUnconfirmed }

        var message: String {
            let detail: String
            if cancelled { detail = "Dependency installation was cancelled." }
            else if process.succeeded { detail = "The approved dependency command exited successfully." }
            else if process.timedOut { detail = "Dependency installation exceeded its time limit." }
            else if process.cleanupUnconfirmed { detail = "Dependency installation could not be confirmed." }
            else { detail = process.failureDescription(for: "Dependency installation", timeout: 0) + ". Interactive input is unavailable." }
            return detail + (process.cleanupUnconfirmed ? " Owned cleanup is unconfirmed; keep the workspace reserved." : "")
                + (inputsChanged ? " Reviewed inputs changed; inspect the project again." : "")
        }
    }

    fileprivate struct Binding: Equatable {
        let project: Project
        let metadata: ProjectMetadata
        let scope: WorkspaceScope
        let inputs: DependencyInputs

        func ignoringExpectedNewLock(tool: ManagedToolchain.Tool) -> Self {
            let path = inputs.root + (tool == .npm ? "/package-lock.json" : "/pnpm-lock.yaml")
            let marker = ProjectMetadata.Declaration(value: tool.rawValue, source: path)
            guard inputs.locks.count == 1, inputs.locks[path] != nil, inputs.lockfile == path else { return self }
            var metadata = metadata
            if metadata.workspace?.folder == inputs.root, metadata.workspace?.managerEvidence.contains(marker) == true {
                metadata.workspace?.managerEvidence.removeAll { $0 == marker }
            } else if metadata.package?.folder == inputs.root, metadata.package?.managerEvidence.contains(marker) == true {
                metadata.package?.managerEvidence.removeAll { $0 == marker }
            } else {
                return self
            }
            var inputs = inputs
            inputs.locks.removeValue(forKey: path)
            inputs.lockfile = nil
            return .init(project: project, metadata: metadata, scope: scope, inputs: inputs)
        }
    }

    typealias Select = (ManagedToolchain.Pin, ManagedToolchain.Manager) async throws -> ManagedToolchain.Selection
    typealias Prepare = (Review, WorkspaceScope.Directory.Identity) async throws -> PreparedDependencyInstall
    typealias Dispatch = (PreparedDependencyInstall, TimeInterval, ProvisioningOutputCallback?) async -> ProvisioningProcessResult
    typealias CheckClaim = (UUID, WorkspaceScope) throws -> Void

    private let projects: ProjectStore
    private let select: Select
    private let prepare: Prepare
    private let dispatch: Dispatch
    private let timeout: TimeInterval

    convenience init(projects: ProjectStore, store: ManagedStoreOperations,
                     dispatch: @escaping Dispatch = { await $0.run(timeout: $1, onOutput: $2) }) {
        self.init(projects: projects, select: { node, manager in
            try await store.withProjectInspection { try await $0.preflight(node: node, manager: manager) }
        }, prepare: { review, target in
            try await store.withProjectInspection {
                try await $0.prepareDependencyInstall(review.command, manager: review.manager, registeredFolder: review.folder,
                                                       target: target, managerRequirement: review.requirement)
            }
        }, dispatch: dispatch)
    }

    init(projects: ProjectStore, select: @escaping Select, prepare: @escaping Prepare,
         timeout: TimeInterval = 600, dispatch: @escaping Dispatch = { await $0.run(timeout: $1, onOutput: $2) }) {
        self.projects = projects
        self.select = select
        self.prepare = prepare
        self.timeout = timeout
        self.dispatch = dispatch
    }

    func review(projectID: UUID, verifiedPairing: ManagedToolchain.Selection? = nil) async throws -> Review {
        try Task.checkCancellation()
        guard let project = projects.currentProjectForLaunch(projectID), let script = project.guidedScript else {
            throw attention("Dependency installation requires a Guided project with verified tools.")
        }
        let target = try WorkspaceScope.Directory(project.folderURL)
        let metadata = ProjectMetadataReader.inspect(project.folderURL)
        // Legacy Guided rows may use only the pairing already verified for display.
        // Never fill a deferred field in an actual saved preference container.
        let preferences = try project.guidedVersions ?? verifiedPairing.map {
            try GuidedVersions(node: $0.node, pnpm: $0.manager.tool == .pnpm ? $0.manager : nil)
        }
        let resolution = ProjectResolution.resolve(metadata, using: .init(), preferences: preferences, policy: .exactOnly)
        guard resolution.command(for: script) != nil, let node = resolution.node,
              let manager = resolution.manager, let requirement = resolution.managerRequirement else {
            throw resolution.diagnostics.last(where: { $0.level == .attention }) ?? attention("Set up compatible exact tool choices before reviewing an install.")
        }
        let initial = try binding(project, metadata: metadata, tool: requirement.tool)
        guard initial.scope.target == target else { throw ManagedStoreError.stale }
        let selection = try await select(node, manager)
        try Task.checkCancellation()
        guard verifiedPairing == nil || verifiedPairing == selection else { throw ManagedStoreError.stale }
        guard selection.node == node, requirement.matches(selection.manager),
              (manager == .bundledNpm ? selection.bundledNpm : manager == .exact(selection.manager) && !selection.bundledNpm) else {
            throw attention("The verified package manager does not match the project requirements.")
        }
        try validate(initial, tool: requirement.tool)
        let tools = try DependencyFileStamp.executables(selection)
        let command = try ManagedToolchain.dependencyInstallCommand(for: selection, locked: initial.inputs.lockfile != nil)
        return Review(issuer: self, binding: initial, command: command, tools: tools, manager: manager, requirement: requirement)
    }

    func validateApproval(_ review: Review) throws {
        guard review.issuer === self else { throw ManagedStoreError.stale }
        try validate(review.binding, tool: review.command.selection.manager.tool)
        guard try DependencyFileStamp.executables(review.command.selection) == review.tools else { throw ManagedStoreError.stale }
    }

    /// A nil, foreign or already used review cannot dispatch. The caller supplies
    /// a synchronous check of its already-held claim (including stop/shutdown).
    func execute(approved review: Review?, checkClaim: CheckClaim,
                 onDispatch: () -> Void = {}, onOutput: ProvisioningOutputCallback? = nil) async throws -> Outcome {
        guard let review else { throw ManagedStoreError.stale }
        guard review.issuer === self else { throw ManagedStoreError.stale }
        do {
            defer { review.issuer = nil }
            try validateApproval(review)
        }
        try Task.checkCancellation()
        let selection = review.command.selection
        let tool = selection.manager.tool
        guard let target = review.scope.target.ancestry.last else { throw ManagedStoreError.stale }
        try checkClaim(review.projectID, review.scope)
        let prepared = try await prepare(review, target)
        var dispatched = false
        defer { if !dispatched { try? prepared.prepared.removeLaunchDirectory() } }
        let invocation = prepared.prepared.invocation
        guard invocation.isValid, invocation.executable == review.command.executable, invocation.arguments == review.command.arguments,
              invocation.folder.path == review.folder.path, prepared.target == target else { throw ManagedStoreError.stale }
        // No actor suspension between final checks and handing the literal command
        // to the owned runner. The runner also checks the selected cwd descriptor.
        try validate(review.binding, tool: tool)
        guard try DependencyFileStamp.executables(selection) == review.tools else { throw ManagedStoreError.stale }
        try checkClaim(review.projectID, review.scope)
        try Task.checkCancellation()
        dispatched = true
        onDispatch()
        let process = await dispatch(prepared, timeout, onOutput)
        let fresh = try? currentBinding(review.projectID, tool: tool)
        let old = review.binding
        let cancelled = process.cancelled || Task.isCancelled
        // Only a successful unlocked operation may add its expected root lock.
        // This is not a claim about who wrote the lock or its freshness.
        let comparable = process.succeeded && !cancelled && old.inputs.locks.isEmpty
            ? fresh?.ignoringExpectedNewLock(tool: tool) : fresh
        return .init(process: process, cancelled: cancelled,
                     inputsChanged: comparable != old || (try? DependencyFileStamp.executables(selection)) != review.tools,
                     scope: review.scope)
    }

    private func currentBinding(_ id: UUID, tool: ManagedToolchain.Tool) throws -> Binding {
        guard let project = projects.currentProjectForLaunch(id) else { throw ManagedStoreError.stale }
        let target = try WorkspaceScope.Directory(project.folderURL)
        let metadata = ProjectMetadataReader.inspect(project.folderURL)
        let result = try binding(project, metadata: metadata, tool: tool)
        guard result.scope.target == target else { throw ManagedStoreError.stale }
        return result
    }

    private func binding(_ project: Project, metadata: ProjectMetadata, tool: ManagedToolchain.Tool) throws -> Binding {
        let scope = try WorkspaceScope(folder: project.folderURL, metadata: metadata)
        let inputs = try ProjectMetadataReader.dependencyInputs(metadata, tool: tool)
        return .init(project: project, metadata: metadata, scope: scope, inputs: inputs)
    }

    private func validate(_ expected: Binding, tool: ManagedToolchain.Tool) throws {
        guard (try? currentBinding(expected.project.id, tool: tool)) == expected else { throw ManagedStoreError.stale }
    }

    private func attention(_ message: String) -> ProjectMetadata.Diagnostic { .init(level: .attention, message: message) }
}
