import Combine
import Foundation

/// App-owned, not sheet-owned. Approval and the waiting queue are deliberately
/// memory only. The provider and tool backend each own their durable boundary.
@MainActor
final class ManagedStoreOperations: ObservableObject {
    typealias Request = ManagedToolchain.ExactApproval
    typealias Observation = ManagedToolchain.Observation
    typealias Pin = ManagedToolchain.Pin

    typealias CompletionCheck = @MainActor @Sendable () async throws -> Void

    struct Inputs: Equatable, Sendable {
        // The caller supplies canonical target identity and the inspected input revision.
        let target: String
        let revision: String
        let requests: [Request]
    }

    enum State: Equatable {
        // Ready credits this action only, not project dependencies or tools outside its exact set.
        case waiting, working, ready
        case failed(String, [Pin: Observation]), cancelled([Pin: Observation]), unresolved(String)
    }

    final class Approval {
        fileprivate enum Action {
            case provider(UUID, PrivateMiseProvisioning.Action)
            case tools(Inputs, UUID, Set<Pin>, @MainActor @Sendable () async throws -> Inputs, CompletionCheck?)
        }
        fileprivate weak var owner: ManagedStoreOperations?
        fileprivate let action: Action
        let observations: [Pin: Observation]

        fileprivate init(owner: ManagedStoreOperations, action: Action, observations: [Pin: Observation] = [:]) {
            self.owner = owner
            self.action = action
            self.observations = observations
        }
    }

    private struct Job {
        let id: UUID
        let action: Approval.Action
        var isProvider: Bool { if case .provider = action { return true }; return false }
    }

    private let mise: PrivateMiseProvisioning
    private let tools: ManagedToolchain
    private let inspectProvider: @MainActor () async -> PrivateMiseProvisioning.State
    private let beforeProviderJournalCheck: (@MainActor () async -> Void)?
    @Published private(set) var hasInspectedProvider = false
    @Published private(set) var provider: PrivateMiseProvisioning.State = .missing
    @Published private(set) var providerJob: UUID?
    @Published private(set) var states: [UUID: State] = [:]
    private(set) var unconfirmedToolJob: UUID?
    private var queue: [Job] = []
    private var active: (Job, Task<Void, Never>)?
    private var stopping = false
    @Published private(set) var hasUnconfirmedCleanup = false
    private var reviewTask: Task<[Pin: Observation], any Error>?
    private var inspectionEpoch = UUID()
    private var providerRefresh: UUID?
    private var providerConsentEpoch = UUID()

    static func production() throws -> ManagedStoreOperations {
        let parent = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
        let mise = try PrivateMiseProvisioning.production()
        return .init(mise: mise, tools: ManagedToolchain(root: parent.appendingPathComponent("Dev Manager Tools"),
            verifiedProvider: {
                if case .ready(let executable) = await mise.inspect() { return executable }
                return nil
            }))
    }

    init(mise: PrivateMiseProvisioning, tools: ManagedToolchain,
         inspectProvider: (@MainActor () async -> PrivateMiseProvisioning.State)? = nil,
         beforeProviderJournalCheck: (@MainActor () async -> Void)? = nil) {
        self.mise = mise
        self.tools = tools
        self.inspectProvider = inspectProvider ?? { await mise.inspect() }
        self.beforeProviderJournalCheck = beforeProviderJournalCheck
    }

    func refreshProvider() async {
        guard active?.0.isProvider != true else { return }
        let token = UUID()
        providerRefresh = token
        var state = await inspectProvider()
        if state.action != nil, await tools.hasOutstandingMutation() {
            state = .unresolved(ManagedStoreError.unresolved.localizedDescription)
        }
        guard providerRefresh == token, active?.0.isProvider != true else { return }
        provider = state
        hasInspectedProvider = true
        if let id = providerJob, states[id] != .waiting, states[id] != .working {
            // Fresh inspection, not a historical job, describes current store state.
            providerJob = nil
        }
    }

    var canReviewProvider: Bool {
        provider.action != nil && hasInspectedProvider && !stopping && !hasUnconfirmedCleanup &&
            active?.0.isProvider != true && !queue.contains(where: \.isProvider)
    }

    func reviewProvider() -> Approval? {
        guard canReviewProvider, let action = provider.action else { return nil }
        return Approval(owner: self, action: .provider(providerConsentEpoch, action))
    }

    /// An optional pairing check runs after tool reinspection but before releasing the queue slot.
    func reviewTools(_ inputs: Inputs, completionCheck: CompletionCheck? = nil,
                     current: @escaping @MainActor @Sendable () async throws -> Inputs) async throws -> Approval {
        guard !stopping, !hasUnconfirmedCleanup, reviewTask == nil else { throw ManagedStoreError.stopping }
        let epoch = inspectionEpoch
        let work = Task { try await tools.review(inputs.requests) }
        reviewTask = work
        defer { reviewTask = nil }
        let observed: [Pin: Observation]
        do {
            observed = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch ManagedStoreError.cleanupUnconfirmed, ManagedToolchain.Attention.cleanupUnconfirmed {
            blockWaiting(ManagedStoreError.cleanupUnconfirmed.localizedDescription, owned: true)
            throw ManagedStoreError.cleanupUnconfirmed
        }
        guard try await current() == inputs, inspectionEpoch == epoch else { throw ManagedStoreError.stale }
        try Task.checkCancellation()
        guard !stopping, !work.isCancelled else { throw ManagedStoreError.stopping }
        let missing = Set(observed.filter { $0.value == .missing }.keys)
        return Approval(owner: self, action: .tools(inputs, epoch, missing, current, completionCheck), observations: observed)
    }

    /// Recognition uses facts only. Project inspection owns/cancels its read task;
    /// keep cleanup uncertainty visible to the same owner that gates Run and installs.
    func projectSnapshot() async -> ManagedToolchain.Snapshot { await tools.snapshot() }

    /// Call outside Add/Run to warm the in-memory menu facts, without crediting workload pairings.
    func refreshInstalledVersions() async throws -> ManagedToolchain.Snapshot {
        try await withProjectInspection { try await $0.refreshInstalledVersions() }
    }

    func inspectProjectProvider() async throws -> PrivateMiseProvisioning.State {
        guard !stopping, !hasUnconfirmedCleanup else { throw ManagedStoreError.unresolved }
        guard active?.0.isProvider != true else { return .verifying }
        let state = await inspectProvider()
        guard !stopping, !hasUnconfirmedCleanup else { throw ManagedStoreError.unresolved }
        guard active?.0.isProvider != true else { return .verifying }
        if state.action != nil, await tools.hasOutstandingMutation() {
            return .unresolved(ManagedStoreError.unresolved.localizedDescription)
        }
        return state
    }

    func withProjectInspection<T>(_ inspect: (ManagedToolchain) async throws -> T) async throws -> T {
        guard !stopping, !hasUnconfirmedCleanup, active?.0.isProvider != true else { throw ManagedStoreError.unresolved }
        do { return try await inspect(tools) }
        catch ManagedStoreError.cleanupUnconfirmed, ManagedToolchain.Attention.cleanupUnconfirmed {
            blockWaiting(ManagedStoreError.cleanupUnconfirmed.localizedDescription, owned: true)
            throw ManagedStoreError.cleanupUnconfirmed
        }
    }

    func preflight(node: Pin, manager: ManagedToolchain.Manager = .bundledNpm) async throws -> ManagedToolchain.Selection {
        try await tools.preflight(node: node, manager: manager)
    }

    func prepareGuided(_ verified: VerifiedProject) async throws -> PreparedScript {
        guard let script = verified.script else { throw ManagedStoreError.stale }
        return try await withProjectInspection { tools in
            try await tools.prepareScript(verified.pairing, registeredFolder: verified.snapshot.project.folderURL,
                                          script: script)
        }
    }

    @discardableResult
    func approve(_ approval: Approval) -> UUID? {
        guard approval.owner === self else { return nil }
        approval.owner = nil
        guard !stopping else { return nil }
        if case .provider(let epoch, let action) = approval.action {
            guard epoch == providerConsentEpoch, canReviewProvider, provider.action == action else { return nil }
            providerConsentEpoch = UUID()
        }
        let id = UUID()
        if hasUnconfirmedCleanup { states[id] = .unresolved(ManagedStoreError.unresolved.localizedDescription); return id }
        let job = Job(id: id, action: approval.action)
        if job.isProvider { providerJob = id }
        queue.append(job)
        states[id] = .waiting
        startNext()
        return id
    }

    func cancel(_ id: UUID) {
        if active?.0.id == id { active?.1.cancel(); return }
        if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index)
            states[id] = .cancelled([:])
        }
    }

    func beginTermination() {
        stopping = true
        for job in queue { states[job.id] = .cancelled([:]) }
        queue.removeAll()
        active?.1.cancel()
        reviewTask?.cancel()
    }

    func cancelAndWait() async -> Bool {
        beginTermination()
        if case .failure(let error) = await reviewTask?.result {
            switch error {
            case ManagedStoreError.cleanupUnconfirmed, ManagedToolchain.Attention.cleanupUnconfirmed:
                hasUnconfirmedCleanup = true
            default: break
            }
        }
        await active?.1.value
        return !hasUnconfirmedCleanup
    }

    func resume() { stopping = false }

    private func startNext() {
        guard !stopping, !hasUnconfirmedCleanup, active == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        if job.isProvider { providerRefresh = nil }
        active = (job, Task { await self.execute(job) })
        states[job.id] = .working
    }

    private func execute(_ job: Job) async {
        let state: State
        switch job.action {
        case .provider(_, let action): state = await prepareProvider(action)
        case let .tools(inputs, epoch, missing, current, completionCheck):
            let validate: @Sendable () async throws -> Void = { [self] in
                try Task.checkCancellation()
                guard try await current() == inputs, await inspectionEpoch == epoch else { throw ManagedStoreError.stale }
                try Task.checkCancellation()
            }
            let result = await tools.perform(inputs.requests, approvedMissing: missing, revalidate: validate)
            if let problem = result.problem as? ManagedStoreError, problem == .unresolved || problem == .cleanupUnconfirmed {
                if problem == .cleanupUnconfirmed {
                    unconfirmedToolJob = job.id
                    blockWaiting(problem.localizedDescription, owned: true)
                }
                state = .unresolved(problem.localizedDescription)
            } else {
                do {
                    try await validate()
                    if let problem = result.problem { throw problem }
                    guard result.observations.values.allSatisfy({ $0 == .verified }),
                          result.observations.count == inputs.requests.count else { throw ManagedStoreError.invalid }
                    if let completionCheck {
                        try await completionCheck()
                        try await validate()
                    }
                    state = .ready
                } catch ManagedStoreError.cleanupUnconfirmed, ManagedToolchain.Attention.cleanupUnconfirmed {
                    unconfirmedToolJob = job.id
                    blockWaiting(ManagedStoreError.cleanupUnconfirmed.localizedDescription, owned: true)
                    state = .unresolved(ManagedStoreError.cleanupUnconfirmed.localizedDescription)
                } catch is CancellationError {
                    if result.owned { inspectionEpoch = UUID() }
                    state = .cancelled(result.observations)
                } catch {
                    if result.owned { inspectionEpoch = UUID() }
                    state = .failed(error.localizedDescription, result.observations)
                }
            }
        }
        states[job.id] = state
        if job.isProvider, case .cancelled = state, provider == .missing { provider = .cancelled }
        if case .unresolved(let detail) = state {
            blockWaiting(detail)
        }
        active = nil
        startNext()
    }

    private func blockWaiting(_ detail: String, owned: Bool = false) {
        inspectionEpoch = UUID()
        let waiting = queue
        queue.removeAll()
        if owned { hasUnconfirmedCleanup = true }
        for job in waiting { states[job.id] = .unresolved(detail) }
    }

    private func prepareProvider(_ action: PrivateMiseProvisioning.Action) async -> State {
        if Task.isCancelled { return .cancelled([:]) }
        let initial = await mise.inspect()
        if case .ready = initial { provider = initial; return Task.isCancelled ? .cancelled([:]) : .ready }
        if case .unresolved(let detail) = initial { provider = initial; return .unresolved(detail) }
        await beforeProviderJournalCheck?()
        if await tools.hasOutstandingMutation() {
            let detail = ManagedStoreError.unresolved.localizedDescription
            provider = .unresolved(detail)
            return .unresolved(detail)
        }
        guard !Task.isCancelled else { return .cancelled([:]) }
        guard initial.action == action else {
            provider = initial
            return .failed(ManagedStoreError.stale.localizedDescription, [:])
        }
        provider = .downloading
        let acquisition = await mise.installAfterApproval(action)
        if case .ownedCleanupUnconfirmed = acquisition { hasUnconfirmedCleanup = true }
        let outcome = acquisition.state
        if case .unresolved(let detail) = outcome {
            provider = outcome
            return .unresolved(detail)
        }
        let actual = await mise.inspect()
        if case .unresolved(let detail) = actual {
            provider = actual
            return .unresolved(detail)
        }
        // A failed or cancelled repair is still a repair, not consent to install.
        provider = actual == .cancelled ? initial : actual
        if Task.isCancelled || outcome == .cancelled { return .cancelled([:]) }
        if case .ready = actual { return .ready }
        if case .failed(let detail) = outcome { return .failed(detail, [:]) }
        return .failed(ManagedStoreError.stale.localizedDescription, [:])
    }
}
