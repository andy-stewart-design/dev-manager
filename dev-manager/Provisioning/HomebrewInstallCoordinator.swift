/// Shared by all Setup sheets. Once brew starts, let it finish rather than
/// interrupting a machine change. Quit also waits for logging and verification.
@MainActor
final class HomebrewInstallCoordinator {
    private(set) var terminating = false
    private var active = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func begin() -> Bool {
        guard !terminating, !active else { return false }
        active = true
        return true
    }

    func finish() {
        active = false
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func beginTermination() { terminating = true }

    func waitForCompletion() async {
        guard active else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func resume() { terminating = false }
}
