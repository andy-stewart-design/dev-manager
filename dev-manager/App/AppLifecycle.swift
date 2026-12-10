import AppKit

@MainActor
func prepareForApplicationTermination(
    loginCoordinator: GitHubLoginCoordinator?, managedStore: ManagedStoreOperations? = nil,
    workflow: ProjectWorkflow? = nil, recoverProjects: (@MainActor () async -> Bool)? = nil,
    stopProjects: @MainActor () async -> Bool
) async -> Bool {
    // Cancel all operations before joining live runs. Recovery is separate:
    // it reads and writes the same journal as dependency jobs.
    loginCoordinator?.beginTermination()
    if let workflow { workflow.beginTermination() } else { managedStore?.beginTermination() }
    let projectsStopped = await stopProjects()
    let authStopped = await loginCoordinator?.cancelAndWait() ?? true
    let storeStopped: Bool
    if let workflow { storeStopped = await workflow.cancelAndWait() }
    else { storeStopped = await managedStore?.cancelAndWait() ?? true }
    let recoverySettled = projectsStopped ? await recoverProjects?() ?? true : false
    let succeeded = recoverySettled && authStopped && storeStopped
    if !succeeded {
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
    private var terminationRequested = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationRequested else { return .terminateLater }
        if let runner, !runner.beginTermination() { return .terminateLater }
        terminationRequested = true
        loginCoordinator?.beginTermination()
        if let workflow { workflow.beginTermination() } else { managedStore?.beginTermination() }
        Task { @MainActor [weak self, weak runner, weak loginCoordinator, workflow, managedStore] in
            let succeeded = await prepareForApplicationTermination(loginCoordinator: loginCoordinator, managedStore: managedStore, workflow: workflow, recoverProjects: {
                await runner?.finishStoppingRuns() ?? true
            }) {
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
