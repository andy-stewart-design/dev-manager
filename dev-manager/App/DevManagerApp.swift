import SwiftUI

@main
struct dev_managerApp: App {
    @StateObject private var projectStore = ProjectStore()
    @StateObject private var projectRunner = ProjectRunner()
    @StateObject private var loginCoordinator = GitHubLoginCoordinator()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycle

    private let managedStore: ManagedStoreOperations?

    private let managedStoreIssue: String?

    init() {
        do {
            managedStore = try ManagedStoreOperations.production()
            managedStoreIssue = nil
        } catch {
            managedStore = nil
            managedStoreIssue = error.localizedDescription
        }
    }

    init(managedStore: ManagedStoreOperations) {
        self.managedStore = managedStore
        managedStoreIssue = nil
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
