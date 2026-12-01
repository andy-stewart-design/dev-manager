import AppKit

@MainActor
func prepareForApplicationTermination(loginCoordinator: GitHubLoginCoordinator?, stopProjects: @escaping @MainActor () async -> Bool) async -> Bool {
    // Mark termination and cancel auth before waiting for project recovery/cleanup.
    loginCoordinator?.beginTermination()
    let projectsStopped = await stopProjects()
    let authStopped = await loginCoordinator?.cancelAndWait() ?? true
    let succeeded = projectsStopped && authStopped
    if !succeeded { loginCoordinator?.resume() }
    return succeeded
}

final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    weak var runner: ProjectRunner?
    weak var loginCoordinator: GitHubLoginCoordinator?
    private var terminationRequested = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationRequested else { return .terminateLater }
        if let runner, !runner.beginTermination() { return .terminateLater }
        terminationRequested = true
        loginCoordinator?.beginTermination()
        Task { @MainActor [weak self, weak runner, weak loginCoordinator] in
            let succeeded = await prepareForApplicationTermination(loginCoordinator: loginCoordinator) {
                await runner?.recoverStaleRuns()
                return await runner?.stopAll() ?? true
            }
            runner?.finishTermination(success: succeeded)
            self?.terminationRequested = false
            sender.reply(toApplicationShouldTerminate: succeeded)
            if !succeeded, loginCoordinator?.cleanupUnconfirmed == true {
                let alert = NSAlert()
                alert.messageText = "Quit cancelled"
                alert.informativeText = GitHubLoginCoordinator.cleanupMessage
                alert.runModal()
            }
        }
        return .terminateLater
    }
}
