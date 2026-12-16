import AppKit

@MainActor
func prepareForApplicationTermination(
    loginCoordinator: GitHubLoginCoordinator?, managedStore: ManagedStoreOperations? = nil,
    workflow: ProjectWorkflow? = nil, homebrewInstalls: HomebrewInstallCoordinator? = nil,
    recoverProjects: (@MainActor () async -> Bool)? = nil,
    stopProjects: @MainActor () async -> Bool
) async -> Bool {
    // Stop new installs before yielding. In-flight brew commands drain without cancellation.
    homebrewInstalls?.beginTermination()
    loginCoordinator?.beginTermination()
    if let workflow { workflow.beginTermination() } else { managedStore?.beginTermination() }
    let projectsStopped = await stopProjects()
    await homebrewInstalls?.waitForCompletion()
    let authStopped = await loginCoordinator?.cancelAndWait() ?? true
    let storeStopped: Bool
    if let workflow { storeStopped = await workflow.cancelAndWait() }
    else { storeStopped = await managedStore?.cancelAndWait() ?? true }
    let recoverySettled = projectsStopped ? await recoverProjects?() ?? true : false
    let succeeded = recoverySettled && authStopped && storeStopped
    if !succeeded {
        homebrewInstalls?.resume()
        loginCoordinator?.resume()
        if let workflow { workflow.resume() } else { managedStore?.resume() }
    }
    return succeeded
}

final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var workflow: ProjectWorkflow?
    weak var runner: ProjectRunner?
    weak var loginCoordinator: GitHubLoginCoordinator?
    var managedStore: ManagedStoreOperations?
    let homebrewInstalls = HomebrewInstallCoordinator()
    private var terminationRequested = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationRequested else { return .terminateLater }
        if let runner, !runner.beginTermination() { return .terminateLater }
        terminationRequested = true
        homebrewInstalls.beginTermination()
        loginCoordinator?.beginTermination()
        if let workflow { workflow.beginTermination() } else { managedStore?.beginTermination() }
        Task { @MainActor [weak self, weak runner, weak loginCoordinator, workflow, managedStore, homebrewInstalls] in
            let succeeded = await prepareForApplicationTermination(
                loginCoordinator: loginCoordinator, managedStore: managedStore, workflow: workflow,
                homebrewInstalls: homebrewInstalls, recoverProjects: { await runner?.finishStoppingRuns() ?? true }
            ) {
                await runner?.stopLiveRuns() ?? true
            }
            runner?.finishTermination(success: succeeded)
            self?.terminationRequested = false
            sender.reply(toApplicationShouldTerminate: succeeded)
            if !succeeded, loginCoordinator?.cleanupUnconfirmed == true || managedStore?.hasUnconfirmedCleanup == true || runner?.recoveryIssue != nil {
                let alert = NSAlert()
                alert.messageText = "Quit cancelled"
                alert.informativeText = [
                    runner?.recoveryIssue,
                    loginCoordinator?.cleanupUnconfirmed == true ? GitHubLoginCoordinator.cleanupMessage : nil,
                    managedStore?.hasUnconfirmedCleanup == true ? ManagedStoreError.unresolved.localizedDescription : nil,
                ].compactMap { $0 }.joined(separator: "\n")
                alert.runModal()
            }
        }
        return .terminateLater
    }
}
