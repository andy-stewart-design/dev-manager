import SwiftUI

/// Hosted tests launch this executable too. Choose the app before SwiftUI
/// constructs any production stores, recovery tasks or termination delegate.
@main
enum AppLaunch {
    case application
    case testHost

    static let current = Self(environment: ProcessInfo.processInfo.environment)

    init(environment: [String: String]) {
        // The shared scheme marks Test explicitly. XCTest also supplies its
        // configuration when running a test bundle outside that scheme.
        if environment["DEV_MANAGER_TEST_HOST"] == "1" || environment["XCTestConfigurationFilePath"] != nil {
            self = .testHost
        } else {
            self = .application
        }
    }

    static func main() {
        switch current {
        case .application: DevManagerApp.main()
        case .testHost: TestHostApp.main()
        }
    }
}

private struct TestHostApp: App {
    var body: some Scene {
        Settings { EmptyView() }
    }
}

private struct DevManagerApp: App {
    @State private var projectStore: ProjectStore
    @StateObject private var projectRunner: ProjectRunner
    @StateObject private var workflow: ProjectWorkflow
    @StateObject private var loginCoordinator = GitHubLoginCoordinator()
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycle

    private let managedStore: ManagedStoreOperations?

    private let managedStoreIssue: String?

    init() {
        let projects = ProjectStore()
        _projectStore = State(initialValue: projects)
        do {
            managedStore = try ManagedStoreOperations.production()
            managedStoreIssue = nil
        } catch {
            managedStore = nil
            managedStoreIssue = error.localizedDescription
        }
        let store = managedStore
        let issue = managedStoreIssue
        let runner = ProjectRunner(prepareGuided: { verified in
            guard let store else { throw ManagedStoreError.unresolved }
            return try await store.prepareGuided(verified)
        }, currentProject: { id in projects.currentProjectForLaunch(id) })
        _projectRunner = StateObject(wrappedValue: runner)
        _workflow = StateObject(wrappedValue: ProjectWorkflow(projects: projects, runner: runner, store: store, storeIssue: issue))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(store: projectStore, runner: projectRunner, workflow: workflow, loginCoordinator: loginCoordinator,
                        homebrewInstalls: lifecycle.homebrewInstalls, managedStore: managedStore, managedStoreIssue: managedStoreIssue)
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
