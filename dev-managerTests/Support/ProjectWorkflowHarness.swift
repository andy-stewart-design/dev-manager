import Foundation
import Testing
@testable import dev_manager

@MainActor final class ProjectWorkflowHarness {
    let fixture: ManagedToolchainFixture
    let tools: ManagedToolchain
    let store: ManagedStoreOperations
    let projects: ProjectStore
    let runner: ProjectRunner
    let journal: RunJournal
    let workflow: ProjectWorkflow

    init(providerReady: Bool = true, boot: (@Sendable () throws -> UUID)? = nil,
         dependencyBackend: ((ProjectStore, ManagedStoreOperations) -> DependencyInstall)? = nil,
         beforeInstall: @escaping @Sendable (String) async -> ProvisioningProcessResult? = { _ in nil }) async throws {
        let fixture = try ManagedToolchainFixture()
        self.fixture = fixture
        let projects = ProjectStore(settingsURL: fixture.base.appendingPathComponent("projects.json"))
        self.projects = projects
        let mise = PrivateMiseProvisioning(root: fixture.base.appendingPathComponent("provider"), download: { _, _ in
            Issue.record("Project setup cannot fetch a provider")
        })
        let bootSession: @Sendable () throws -> UUID = boot ?? { fixture.bootID }
        tools = fixture.store(boot: bootSession, beforeInstall: beforeInstall)
        let store = ManagedStoreOperations(mise: mise, tools: tools, inspectProvider: {
            providerReady ? .ready(fixture.base.appendingPathComponent("fake-mise")) : .missing
        })
        self.store = store
        journal = RunJournal(url: fixture.base.appendingPathComponent("runs.json"), bootSession: bootSession)
        runner = ProjectRunner(journal: journal,
                               prepareGuided: { try await store.prepareGuided($0) },
                               currentProject: { projects.currentProjectForLaunch($0) })
        workflow = ProjectWorkflow(projects: projects, runner: runner, store: store, dependencyInstall: dependencyBackend?(projects, store))
        await runner.recoverStaleRuns()
    }

    func folder(_ name: String, selector: String? = "24.2.0", extra: String = "") throws -> URL {
        let folder = fixture.base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("{\"scripts\":{\"dev\":\"touch marker\"}\(extra)}".utf8).write(to: folder.appendingPathComponent("package.json"))
        if let selector { try Data((selector + "\n").utf8).write(to: folder.appendingPathComponent(".node-version")) }
        return folder
    }

    func add(_ name: String, selector: String? = "24.2.0", extra: String = "") async throws -> Project {
        let draft = try await workflow.previewAdd(folder: folder(name, selector: selector, extra: extra))
        return try await workflow.save(draft, guidedScript: "dev")
    }

    func review(_ project: Project) async throws -> UUID {
        workflow.requestSetup(projectID: project.id)
        return try await untilApproval(project.id).id
    }

    func untilApproval(_ id: UUID) async throws -> (id: UUID, summary: ProjectWorkflow.Summary) {
        let state = try await until(id) { if case .approval = $0 { true } else { false } }
        guard case .approval(let token, let summary) = state else { throw ManagedStoreError.stale }
        return (token, summary)
    }

    func untilReady(_ id: UUID) async throws -> VerifiedProject {
        let state = try await until(id) { $0.readyProject != nil }
        return try #require(state.readyProject)
    }

    func until(_ id: UUID, _ predicate: (ProjectWorkflow.State) -> Bool) async throws -> ProjectWorkflow.State {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if let state = workflow.states[id], predicate(state) { return state }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Workflow did not settle as expected: \(String(describing: workflow.states[id]))")
        throw CancellationError()
    }

    func waitForRunToFinish(_ id: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while runner.activeProjectIDs.contains(id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!runner.activeProjectIDs.contains(id))
    }

    func installs() async -> [String] { await fixture.cliCalls.filter { $0[0] == "install" }.map { $0[1] } }
}
