import SwiftUI

@main
struct dev_managerApp: App {
    @StateObject private var projectStore = ProjectStore()
    @StateObject private var projectRunner = ProjectRunner()
    @StateObject private var loginCoordinator = GitHubLoginCoordinator()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycle

    var body: some Scene {
        WindowGroup {
            ContentView(store: projectStore, runner: projectRunner, loginCoordinator: loginCoordinator)
                .onAppear {
                    lifecycle.runner = projectRunner
                    lifecycle.loginCoordinator = loginCoordinator
                }
                .task {
                    await projectRunner.recoverStaleRuns()
                }
        }
    }
}
