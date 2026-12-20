import Testing

@MainActor final class TestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { await withCheckedContinuation { continuation = $0 } }
    func wait() async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while continuation == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(continuation != nil)
    }
    func open() { continuation?.resume(); continuation = nil }
}
