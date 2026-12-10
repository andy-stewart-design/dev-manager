import SwiftUI

@main
struct dev_managerApp: App {
    @StateObject private var projectStore: ProjectStore
    @StateObject private var projectRunner: ProjectRunner
    @StateObject private var workflow: ProjectWorkflow
    @StateObject private var loginCoordinator = GitHubLoginCoordinator()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycle

    private let managedStore: ManagedStoreOperations?

    private let managedStoreIssue: String?

    init() {
        let projects = ProjectStore()
        _projectStore = StateObject(wrappedValue: projects)
        do {
            managedStore = try ManagedStoreOperations.production()
            managedStoreIssue = nil
        } catch {
            managedStore = nil
            managedStoreIssue = error.localizedDescription
        }
        let store = managedStore
        let issue = managedStoreIssue
        let runner = ProjectRunner(prepareGuided: { metadata, script, preferredPairing, preferredVersions in
            guard let store else { throw ManagedStoreError.unresolved }
            return try await store.prepareGuided(metadata, script: script, preferredPairing: preferredPairing, preferredVersions: preferredVersions)
        }, currentProject: { id in projects.currentProjectForLaunch(id) })
        _projectRunner = StateObject(wrappedValue: runner)
        _workflow = StateObject(wrappedValue: ProjectWorkflow(projects: projects, runner: runner, store: store, storeIssue: issue))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(store: projectStore, runner: projectRunner, workflow: workflow, loginCoordinator: loginCoordinator, managedStore: managedStore, managedStoreIssue: managedStoreIssue)
                .onAppear {
                    lifecycle.runner = projectRunner
                    lifecycle.workflow = workflow
                    lifecycle.loginCoordinator = loginCoordinator
                    lifecycle.managedStore = managedStore
                    workflow.warmInstalledVersions()
                }
                .task {
                    await projectRunner.recoverStaleRuns()
                }
        }
    }
}
