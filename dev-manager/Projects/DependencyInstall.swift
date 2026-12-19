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
        let terminalInput = ProvisioningTerminalInput()
        fileprivate weak var issuer: DependencyInstall?
        fileprivate let binding: Binding
        fileprivate let tools: [ExecutableStamp]

        fileprivate init(issuer: DependencyInstall, binding: Binding, command: ManagedToolchain.DependencyInstallCommand,
                         tools: [ExecutableStamp]) {
            self.issuer = issuer
            self.binding = binding
            self.command = command
            self.tools = tools
            projectID = binding.project.id
            folder = binding.project.folderURL
            scope = binding.scope
        }
    }

    /// A history entry describes a command that ran, not an attempt to launch one.
    enum Result: String, Codable { case succeeded, failed, cancelled }

    struct Outcome {
        let process: ProvisioningProcessResult
        let cancelled: Bool
        /// Changes may come from an approved lifecycle script or from outside the app.
        let inputsChanged: Bool
        let scope: WorkspaceScope

        var succeeded: Bool { process.succeeded && !cancelled }
        var requiresRetainedClaim: Bool { process.cleanupUnconfirmed }

        var message: String {
            let detail: String
            if cancelled { detail = "Dependency installation was cancelled." }
            else if process.succeeded { detail = "The approved dependency command exited successfully." }
            else if process.timedOut { detail = "Dependency installation exceeded its time limit." }
            else if process.cleanupUnconfirmed { detail = "Dependency installation could not be confirmed." }
            else { detail = process.failureDescription(for: "Dependency installation", timeout: 0) + "." }
            return detail + (process.cleanupUnconfirmed ? " Owned cleanup is unconfirmed; keep the workspace reserved." : "")
                + (inputsChanged ? " Reviewed inputs changed during installation." : "")
        }
    }

    fileprivate struct Binding: Equatable {
        let project: Project
        let inputs: DependencyInputs
        var scope: WorkspaceScope { inputs.scope }
    }

    typealias Select = (ManagedToolchain.Pin, ManagedToolchain.Manager) async throws -> ManagedToolchain.Selection
    typealias Prepare = (Review, WorkspaceScope.Directory.Identity) async throws -> PreparedDependencyInstall
    typealias Dispatch = (PreparedDependencyInstall, TimeInterval?, ProvisioningOutputCallback?) async -> ProvisioningProcessResult
    typealias CheckClaim = @MainActor (UUID, WorkspaceScope) async throws -> Void

    private let projects: ProjectStore
    private let select: Select
    private let prepare: Prepare
    private let dispatch: Dispatch
    private let timeout: TimeInterval?

    convenience init(projects: ProjectStore, store: ManagedStoreOperations,
                     dispatch: @escaping Dispatch = { await $0.run(timeout: $1, onOutput: $2) }) {
        self.init(projects: projects, select: { node, manager in
            try await store.withProjectInspection { try await $0.preflight(node: node, manager: manager) }
        }, prepare: { review, target in
            try await store.withProjectInspection {
                try await $0.prepareDependencyInstall(review.command, registeredFolder: review.folder, target: target)
            }
        }, dispatch: dispatch)
    }

    init(projects: ProjectStore, select: @escaping Select, prepare: @escaping Prepare,
         timeout: TimeInterval? = nil, dispatch: @escaping Dispatch = { await $0.run(timeout: $1, onOutput: $2) }) {
        self.projects = projects
        self.select = select
        self.prepare = prepare
        self.timeout = timeout
        self.dispatch = dispatch
    }

    func review(_ verified: VerifiedProject) async throws -> Review {
        try Task.checkCancellation()
        let snapshot = verified.snapshot
        _ = try await snapshot.refreshed()
        let expected = verified.pairing
        let initial = try await binding(snapshot.project, tool: expected.manager.tool)
        guard initial.scope.target == snapshot.inspection.scope.target else { throw ManagedStoreError.stale }
        try Task.checkCancellation()
        let tools = try ExecutableStamp.capture(expected)
        let selection = try await select(expected.node, expected.managerChoice)
        try Task.checkCancellation()
        guard selection == expected else { throw ManagedStoreError.stale }
        try await validate(initial, tool: expected.manager.tool)
        guard try ExecutableStamp.capture(selection) == tools else { throw ManagedStoreError.stale }
        let command = try ManagedToolchain.dependencyInstallCommand(for: selection)
        return Review(issuer: self, binding: initial, command: command, tools: tools)
    }

    /// Cheap checks before reserving the workspace. Execution checks the file
    /// fingerprints again under the claim, both before and after preparation.
    func validateApproval(_ review: Review) throws {
        guard review.issuer === self, projects.currentProjectForLaunch(review.projectID) == review.binding.project,
              try ExecutableStamp.capture(review.command.selection) == review.tools else { throw ManagedStoreError.stale }
    }

    /// A nil, foreign or already used review cannot dispatch. The caller supplies
    /// a check of its already-held claim (including stop/shutdown).
    func execute(approved review: Review?, interactive: Bool = true, checkClaim: CheckClaim,
                 onDispatch: () -> Void = {}, onOutput: ProvisioningOutputCallback? = nil) async throws -> Outcome {
        guard let review, review.issuer === self else { throw ManagedStoreError.stale }
        review.issuer = nil // Consume before the first suspension, even if validation fails.
        try Task.checkCancellation()
        let selection = review.command.selection
        let tool = selection.manager.tool
        guard let target = review.scope.target.ancestry.last else { throw ManagedStoreError.stale }
        try await checkClaim(review.projectID, review.scope)
        try await validate(review.binding, tool: tool)
        guard try ExecutableStamp.capture(selection) == review.tools else { throw ManagedStoreError.stale }
        var prepared = try await prepare(review, target)
        var dispatched = false
        defer { if !dispatched { try? prepared.prepared.removeLaunchDirectory() } }
        let invocation = prepared.prepared.invocation
        guard invocation.isValid, invocation.executable == review.command.executable, invocation.arguments == review.command.arguments,
              invocation.folder.path == review.folder.path, prepared.target == target else { throw ManagedStoreError.stale }
        try await checkClaim(review.projectID, review.scope)
        try await validate(review.binding, tool: tool)
        // No suspension between the final registration/tool checks and handoff.
        // The runner also checks the selected cwd descriptor.
        guard try ExecutableStamp.capture(selection) == review.tools else { throw ManagedStoreError.stale }
        try Task.checkCancellation()
        prepared.terminalInput = interactive ? review.terminalInput : nil
        dispatched = true
        onDispatch()
        let process = await dispatch(prepared, timeout, onOutput)
        let fresh = try? await binding(review.binding.project, tool: tool)
        let cancelled = process.cancelled || Task.isCancelled
        return .init(process: process, cancelled: cancelled,
                     inputsChanged: fresh != review.binding || (try? ExecutableStamp.capture(selection)) != review.tools,
                     scope: review.scope)
    }

    private func binding(_ project: Project, tool: ManagedToolchain.Tool) async throws -> Binding {
        let inputs = try await Self.readInputs(project.folderURL, tool: tool)
        guard projects.currentProjectForLaunch(project.id) == project else { throw ManagedStoreError.stale }
        return Binding(project: project, inputs: inputs)
    }

    @concurrent
    private static func readInputs(_ folder: URL, tool: ManagedToolchain.Tool) async throws -> DependencyInputs {
        try ProjectMetadataReader.dependencyInputs(folder, tool: tool)
    }

    private func validate(_ expected: Binding, tool: ManagedToolchain.Tool) async throws {
        let current = try? await binding(expected.project, tool: tool)
        try Task.checkCancellation()
        guard current == expected else { throw ManagedStoreError.stale }
    }
}
