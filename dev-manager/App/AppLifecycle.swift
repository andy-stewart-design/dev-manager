import AppKit

@MainActor
func prepareForApplicationTermination(loginCoordinator: GitHubLoginCoordinator?, managedStore: ManagedStoreOperations? = nil, stopProjects: @escaping @MainActor () async -> Bool) async -> Bool {
    // Mark termination and cancel auth before waiting for project recovery/cleanup.
    loginCoordinator?.beginTermination()
    managedStore?.beginTermination()
    let projectsStopped = await stopProjects()
    let authStopped = await loginCoordinator?.cancelAndWait() ?? true
    let storeStopped = await managedStore?.cancelAndWait() ?? true
    let succeeded = projectsStopped && authStopped && storeStopped
    if !succeeded {
        loginCoordinator?.resume()
        managedStore?.resume()
    }
    return succeeded
}

final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var runner: ProjectRunner?
    weak var loginCoordinator: GitHubLoginCoordinator?
    var managedStore: ManagedStoreOperations?
    private var terminationRequested = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationRequested else { return .terminateLater }
        if let runner, !runner.beginTermination() { return .terminateLater }
        terminationRequested = true
        loginCoordinator?.beginTermination()
        managedStore?.beginTermination()
        Task { @MainActor [weak self, weak runner, weak loginCoordinator, managedStore] in
            let succeeded = await prepareForApplicationTermination(loginCoordinator: loginCoordinator, managedStore: managedStore) {
                return await runner?.stopAll() ?? true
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
