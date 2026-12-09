import SwiftUI

@main
struct dev_managerApp: App {
    @StateObject private var projectStore: ProjectStore
    @StateObject private var projectRunner: ProjectRunner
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
        _projectRunner = StateObject(wrappedValue: ProjectRunner(prepareGuided: { metadata, script in
            guard let store else { throw ManagedStoreError.unresolved }
            return try await store.prepareGuided(metadata, script: script)
        }, currentProject: { id in projects.currentProjectForLaunch(id) }))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(store: projectStore, runner: projectRunner, loginCoordinator: loginCoordinator, managedStore: managedStore, managedStoreIssue: managedStoreIssue)
                .onAppear {
                    lifecycle.runner = projectRunner
                    lifecycle.loginCoordinator = loginCoordinator
                    lifecycle.managedStore = managedStore
                }
                .task {
                    await projectRunner.recoverStaleRuns()
                }
        }
    }
}
