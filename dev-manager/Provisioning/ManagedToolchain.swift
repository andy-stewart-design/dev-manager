import Darwin
import Foundation

/// Private seam; neither recognition nor a missing Run pin can acquire tools.
actor ManagedToolchain {
    nonisolated enum Tool: String, Codable, Sendable {
        case node, npm, pnpm

        fileprivate var backend: String {
            switch self {
            case .node: "core:node"
            case .npm: "aqua:npm/cli"
            case .pnpm: "aqua:pnpm/pnpm"
            }
        }
    }

    nonisolated struct Pin: Hashable, Codable, Sendable {
        let tool: Tool
        let version: String
        fileprivate let components: [UInt64]

        init?(tool: Tool, version: String) {
            guard version.utf8.count <= 62,
                  version.range(of: #"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z"#,
                                options: .regularExpression) != nil else { return nil }
            let components = version.split(separator: ".").compactMap { UInt64($0) }
            guard components.count == 3 else { return nil }
            self.tool = tool
            self.version = version
            self.components = components
        }

        private enum CodingKeys: String, CodingKey { case tool, version }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let tool = try values.decode(Tool.self, forKey: .tool)
            let version = try values.decode(String.self, forKey: .version)
            guard let pin = Self(tool: tool, version: version) else { throw ManagedStoreError.invalid }
            self = pin
        }

        var name: String { "\(tool.rawValue)@\(version)" }
        fileprivate var request: String { "\(tool.backend)@\(version)" }
        var supported: Bool { tool != .pnpm || ManagedToolchain.supportedPnpmMajors.contains(components[0]) }
    }

    /// The complete literal command to disclose, before any preparation or launch.
    nonisolated struct DependencyInstallCommand: Equatable, Sendable {
        let selection: Selection
        let executable: URL
        let arguments: [String]

        var outputCommand: String {
            let npm = selection.manager.tool == .npm
            // Show the package operation and lockfile policy, not private tool paths
            // or the app's internal package-manager startup controls.
            let summary = npm ? Array(arguments.dropFirst()) : arguments.filter {
                $0 == "install" || $0 == "--frozen-lockfile" || $0 == "--no-frozen-lockfile"
            }
            return ([selection.manager.tool.rawValue] + summary).joined(separator: " ")
        }

        fileprivate init(selection: Selection, executable: URL, arguments: [String]) {
            self.selection = selection
            self.executable = executable
            self.arguments = arguments
        }
    }

    nonisolated static func dependencyInstallCommand(for selection: Selection, locked: Bool) throws -> DependencyInstallCommand {
        let pin = selection.manager
        switch pin.tool {
        case .npm:
            return .init(selection: selection, executable: selection.nodeExecutable,
                         arguments: [selection.managerEntry.path, locked ? "ci" : "install"])
        case .pnpm:
            var arguments = ["install", "--pm-on-fail=ignore", "--no-runtime", "--ignore-pnpmfile",
                             locked ? "--frozen-lockfile" : "--no-frozen-lockfile"]
            // v11 has a generic config override. v12 startup must see no
            // config dependencies; dependency review rejects that setting.
            switch pin.components[0] {
            case 11: arguments.append("--config.config-dependencies=false")
            case 12: break
            default: throw Attention.unsupported(pin.name)
            }
            return .init(selection: selection, executable: selection.managerEntry, arguments: arguments)
        case .node:
            throw Attention.unsupported(pin.name)
        }
    }

    nonisolated struct ExactApproval: Hashable, Codable, Sendable {
        let pin: Pin
        let node: Pin  // Bind a manager installation to the Node used to verify it.
    }

    nonisolated enum Manager: Equatable, Sendable {
        case bundledNpm, exact(Pin)
    }

    nonisolated struct Selection: Equatable, Sendable {
        let node: Pin
        let nodeExecutable: URL
        let manager: Pin
        let managerEntry: URL
        let bundledNpm: Bool
    }

    /// Previously observed facts, not permission to launch. Phase 3 applies repo constraints.
    nonisolated struct Snapshot: Sendable {
        fileprivate(set) var nodes: Set<Pin> = []
        fileprivate(set) var selections: [Selection] = []
        fileprivate(set) var candidates: [Tool: [Pin]] = [:]

        fileprivate var installed: Set<Pin>
        fileprivate var menuBundledNpm: [Pin: Pin] = [:]
        fileprivate var menuBlocked: Set<Pin> = []

        init(nodes: Set<Pin> = [], selections: [Selection] = [], candidates: [Tool: [Pin]] = [:],
             installed: Set<Pin> = []) {
            self.nodes = nodes
            self.selections = selections
            self.candidates = candidates
            self.installed = installed
        }

        /// Menu choices only. Neither inventory nor an earlier probe authorizes launch.
        func installedVersions(for tool: Tool, matching: (Pin) -> Bool = { _ in true }) -> [Pin] {
            guard tool == .node || tool == .pnpm else { return [] }
            var pins = installed.union(nodes)
            for selection in selections where !menuBlocked.contains(selection.node) {
                pins.insert(selection.node)
                if !selection.bundledNpm { pins.insert(selection.manager) }
            }
            return pins.subtracting(menuBlocked).filter { $0.tool == tool && $0.supported && matching($0) }
                .sorted { $1.components.lexicographicallyPrecedes($0.components) }
        }

        /// Menu probes establish the bundled version, not workload readiness.
        var bundledNpmVersions: [Pin: Pin] {
            var versions = menuBundledNpm
            for selection in selections where selection.bundledNpm {
                versions[selection.node] = selection.manager
            }
            return versions.filter { !menuBlocked.contains($0.key) }
        }

        /// For managers, only credit a verified pairing with the selected Node.
        func proposal(for tool: Tool, on node: Pin? = nil, retainingDefault retained: Pin? = nil,
                      matching: (Pin) -> Bool) -> Pin? {
            let verified = tool == .node ? Array(nodes) : selections.filter {
                $0.node == node && nodes.contains($0.node) && !$0.bundledNpm
            }.map(\.manager)
            func best(_ pins: [Pin]) -> Pin? {
                pins.filter { $0.tool == tool && $0.supported && matching($0) }.max {
                    $0.components.lexicographicallyPrecedes($1.components)
                }
            }
            if let retained, retained.tool == tool, retained.supported, verified.contains(retained), matching(retained) { return retained }
            return best(verified) ?? best(candidates[tool] ?? [])
        }
    }

    nonisolated static let supportedPnpmMajors: Set<UInt64> = [11, 12]

    nonisolated static func supportsScriptName(_ name: String) -> Bool {
        name.utf8.count <= 128 && name.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.:@/-]{0,127}\z"#, options: .regularExpression) != nil
    }

    nonisolated enum Attention: LocalizedError {
        case unsupported(String), missing(String), unverified(String), supplyBlocked, cliFailed(String),
             cleanupUnconfirmed(String), malformedRemoteResponse(Tool), noCandidate(String), probeFailed(String), workloadBlocked

        var errorDescription: String? {
            switch self {
            case .unsupported(let name): "Managed invocation is not supported for \(name)."
            case .missing(let name): "\(name) is missing from the private store."
            case .unverified(let name): "\(name) has unverified or unsafe private store state."
            case .supplyBlocked: "Managed tools require verified private mise from Development Setup."
            case .cliFailed(let phase): "Private mise could not complete \(phase). Check project tools and try again."
            case .cleanupUnconfirmed(let phase): "Private tool operation did not confirm cleanup: \(phase)."
            case .malformedRemoteResponse(let tool): "Private mise returned malformed version data for \(tool.rawValue) (ls-remote)."
            case .noCandidate(let name): "No compatible stable \(name) was found. Review the project requirements and try again."
            case .probeFailed(let name): "The isolated version check did not verify \(name)."
            case .workloadBlocked: "Managed workload is blocked: unsupported script name or registered folder."
            }
        }
    }

    typealias Run = @Sendable (StructuredInvocation, TimeInterval) async -> ProvisioningProcessResult
    private let root: URL
    private let verifiedProvider: @Sendable () async -> URL?
    private let run: Run
    private var facts = Snapshot()
    private var activeRequests: [ExactApproval]?

    private let boot: @Sendable () throws -> UUID
    private var journal: ManagedStoreJournal { .init(root: root, boot: boot) }

    init(root: URL, verifiedProvider: @escaping @Sendable () async -> URL? = { nil },
         run: @escaping Run = { await $0.run(timeout: $1) },
         boot: @escaping @Sendable () throws -> UUID = PrivateMiseProvisioning.bootSession) {
        let parent = root.deletingLastPathComponent()
        let canonicalParent = Self.canonicalPath(parent.path).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? parent
        self.root = canonicalParent.appendingPathComponent(root.lastPathComponent)
        self.verifiedProvider = verifiedProvider
        self.run = run
        self.boot = boot
    }

    func hasOutstandingMutation() -> Bool {
        do { return try journal.read() != nil } catch { return true }
    }

    private func requireReadable(node: Pin, manager: Manager) throws {
        if try isBlocked(node: node, manager: manager) { throw ManagedStoreError.unresolved }
    }

    private func blockedPins() throws -> Set<Pin> {
        Set(try journal.read()?.requests.map(\.pin) ?? [])
    }

    private func isBlocked(node: Pin, manager: Manager) throws -> Bool {
        let pins = try blockedPins()
        if pins.contains(node) { return true }
        if case .exact(let pin) = manager { return pins.contains(pin) }
        return false
    }

    private func forgetBlocked(_ pins: Set<Pin>) {
        for pin in pins where pin.tool == .node { forgetNode(pin) }
        facts.selections.removeAll { !$0.bundledNpm && pins.contains($0.manager) }
    }

    func snapshot() -> Snapshot { facts }

    /// This is a deliberate setup action, not recognition, Run or install approval.
    func discoverForSetup(_ tool: Tool, on node: Pin? = nil, retainingDefault retained: Pin? = nil, fresh: Bool = false,
                          matching: @Sendable (Pin) -> Bool) async throws -> Pin {
        if !fresh, let local = facts.proposal(for: tool, on: node, retainingDefault: retained, matching: matching) { return local }
        let (mise, context) = try await setupDiscoveryContext()
        let json = try await cli(mise, ["ls-remote", "--json", tool.backend], context: context, offline: false, timeout: 60)
        guard let versions = try? JSONDecoder().decode([RemoteVersion].self, from: Data(json.utf8)) else {
            throw Attention.malformedRemoteResponse(tool)
        }
        facts.candidates[tool] = versions.compactMap { Pin(tool: tool, version: $0.version) }
        let candidates = fresh ? Snapshot(candidates: facts.candidates) : facts
        guard let result = candidates.proposal(for: tool, on: node, retainingDefault: retained, matching: matching) else {
            throw Attention.noCandidate(tool.rawValue)
        }
        return result
    }

    /// Unconstrained Node only, after an explicit setup action. The pinned
    /// provider resolves its LTS alias; this is not a generic candidate list.
    func discoverLatestNodeLTSForSetup() async throws -> Pin {
        let (mise, context) = try await setupDiscoveryContext()
        let output = try await cli(mise, ["latest", "core:node@lts"], context: context, offline: false, timeout: 60)
        let version = output.hasSuffix("\n") ? String(output.dropLast()) : output
        guard let pin = Pin(tool: .node, version: version) else { throw Attention.noCandidate("Node LTS") }
        return pin
    }

    private func setupDiscoveryContext() async throws -> (URL, Context) {
        if let outstanding = try journal.read(), activeRequests != outstanding.requests {
            guard outstanding.boot != (try boot()) else { throw ManagedStoreError.unresolved }
            let (mise, context) = try await provider(create: false)
            try await reconcilePriorBoot(mise: mise, context: context)
            guard try journal.read() == nil else { throw ManagedStoreError.unresolved }
        }
        return try await provider(create: true)
    }

    /// Verify menu entries once each; do not credit any workload pairings.
    func refreshInstalledVersions() async throws -> Snapshot {
        do {
            return try await readInstalledVersions()
        } catch {
            // An incomplete read cannot back installed choices or verified pairings.
            facts = Snapshot(candidates: facts.candidates)
            throw error
        }
    }

    private func readInstalledVersions() async throws -> Snapshot {
        let blocked = try blockedPins()
        facts.menuBlocked = blocked
        var installed = Set<Pin>()
        var bundles: [Pin: Pin] = [:]
        do {
            let (mise, context) = try await provider(create: false)
            for tool in [Tool.node, .pnpm] {
                let rows = try await inventory(tool, mise: mise, context: context)
                let pins = Set(rows.filter(\.installed).compactMap { Pin(tool: tool, version: $0.version) })
                for pin in pins where pin.supported && !blocked.contains(pin) {
                    do {
                        guard try !blockedPins().contains(pin) else { continue }
                        if tool == .node {
                            let executable = try await resolveNode(pin, rows: rows, mise: mise, context: context)
                            installed.insert(pin)
                            guard try !blockedPins().contains(pin) else { continue }
                            bundles[pin] = try await resolveManager(node: pin, executable: executable, pin: nil,
                                                                    rows: rows, mise: mise, context: context).manager
                        } else {
                            let entry = try await locate(pin, command: .pnpm, rows: rows, mise: mise, context: context)
                            let env = try managerEnvironment(pin, node: nil, context: context)
                            _ = try await version(executable: entry, arguments: managerArguments(pin, entry: entry) + ["--version"],
                                                  expected: pin.version, name: pin.name, context: (context.cwd, env))
                            installed.insert(pin)
                        }
                    } catch let failure as Attention {
                        if case .cleanupUnconfirmed = failure { throw failure }
                        // One unusable version does not hide the other entries.
                    }
                }
            }
        } catch Attention.missing {
            // No private store yet.
        }
        try Task.checkCancellation()
        facts.menuBlocked = try blockedPins()
        let available = installed.subtracting(facts.menuBlocked)
        facts.installed = available
        facts.menuBundledNpm = bundles.filter { available.contains($0.key) }
        // Earlier probes must not put removed or invalid versions back in the menu.
        facts.nodes.formIntersection(available)
        facts.selections.removeAll {
            !available.contains($0.node) ||
                ($0.bundledNpm && bundles[$0.node] != $0.manager) ||
                ($0.manager.tool == .pnpm && !available.contains($0.manager))
        }
        return facts
    }

    /// Refresh a specific choice through offline inventory and effective version probes.
    func preflight(node: Pin, manager: Manager = .bundledNpm) async throws -> Selection {
        try validate(node: node, manager: manager)
        try requireReadable(node: node, manager: manager)
        forget(node: node, manager: manager)
        let (mise, context) = try await provider(create: false, validating: node)
        let selection = try await resolve(node: node, manager: manager, mise: mise, context: context)
        try requireReadable(node: node, manager: manager)
        facts.selections.append(selection)
        return selection
    }

    /// Inspect inventory after a restart without a receipt or an existing selection.
    /// Only successful path and effective-version checks become recognition facts.
    func refreshOffline(_ tool: Tool, on node: Pin? = nil) async throws {
        if tool == .node {
            facts.nodes.removeAll()
            facts.selections.removeAll()
        } else {
            guard node?.tool == .node else { throw Attention.unsupported(tool.rawValue) }
            facts.selections.removeAll { $0.node == node && !$0.bundledNpm && $0.manager.tool == tool }
        }
        forgetBlocked(try blockedPins())
        let (mise, context) = try await provider(create: false, validating: node)
        if let node, tool != .node { try requireReadable(node: node, manager: .bundledNpm) }
        let executable: URL?
        if let node, tool != .node {
            executable = try await verifyNode(node, mise: mise, context: context, credit: false).executable
        } else {
            executable = nil
        }
        let rows = try await inventory(tool, mise: mise, context: context)
        let pins = Set(rows.filter(\.installed).compactMap { Pin(tool: tool, version: $0.version) }.filter(\.supported))
        var verified = Set<Pin>()
        var selections: [Selection] = []
        if let node, let executable {
            verified.insert(node)
            for pin in pins {
                do {
                    guard try !isBlocked(node: node, manager: .exact(pin)) else { continue }
                    let selection = try await resolveManager(node: node, executable: executable, pin: pin,
                                                             rows: rows, mise: mise, context: context)
                    guard try !isBlocked(node: node, manager: .exact(pin)) else { continue }
                    selections.append(selection)
                } catch let failure as Attention {
                    if case .cleanupUnconfirmed = failure { throw failure }
                }
            }
        } else {
            for pin in pins {
                do {
                    guard try !isBlocked(node: pin, manager: .bundledNpm) else { continue }
                    _ = try await resolveNode(pin, rows: rows, mise: mise, context: context)
                    guard try !isBlocked(node: pin, manager: .bundledNpm) else { continue }
                    verified.insert(pin)
                } catch let failure as Attention {
                    if case .cleanupUnconfirmed = failure { throw failure }
                }
            }
        }
        // An owner may have reserved a pin while an unrelated probe was running.
        let blocked = try blockedPins()
        forgetBlocked(blocked)
        facts.nodes.formUnion(verified.subtracting(blocked))
        facts.selections.append(contentsOf: selections.filter { !blocked.contains($0.node) && !blocked.contains($0.manager) })
    }

    /// Low-level exact install. Production mutation enters through perform, which
    /// owns the durable reservation around the entire approved set.
    func installAfterApproval(_ approval: ExactApproval,
                              beforeInstall: (Pin) async throws -> Void = { _ in },
                              onDispatch: () -> Void = {}) async throws {
        let (pin, node) = (approval.pin, approval.node)
        let manager: Manager = pin.tool == .node ? .bundledNpm : .exact(pin)
        try validate(node: node, manager: manager)
        guard pin.tool != .node || pin == node else { throw Attention.unsupported(pin.name) }
        forget(node: node, manager: manager)
        if pin.tool == .node { forgetNode(node) }
        else { facts.selections.removeAll { !$0.bundledNpm && $0.manager == pin } }
        let (mise, context) = try await provider(create: true, validating: node)
        if pin.tool != .node {
            _ = try await verifyNode(node, mise: mise, context: context)
        }
        let rows = try await inventory(pin.tool, mise: mise, context: context)
        if !rows.contains(where: { $0.version == pin.version && $0.installed }) {
            try await beforeInstall(pin)
            _ = try await cli(mise, ["install", pin.request], context: context, offline: false, timeout: 300,
                              onDispatch: onDispatch)
        }
        if pin.tool == .node {
            _ = try await verifyNode(node, mise: mise, context: context)
        } else {
            let selection = try await resolve(node: node, manager: manager, mise: mise, context: context)
            facts.selections.append(selection)
        }
    }

    nonisolated static func validateRequests(_ requests: [ExactApproval]) throws {
        guard (1...16).contains(requests.count), Set(requests.map(\.pin)).count == requests.count,
              requests.allSatisfy({ $0.node.tool == .node && $0.pin.supported && ($0.pin.tool != .node || $0.pin == $0.node) })
        else { throw ManagedStoreError.invalid }
    }

    enum Observation: Equatable, Sendable { case verified, missing, unverified }

    func review(_ requests: [ExactApproval]) async throws -> [Pin: Observation] {
        try Self.validateRequests(requests)
        guard let mise = await verifiedProvider() else { throw Attention.supplyBlocked }
        let context: Context
        do { context = try privateContext(create: false) }
        catch Attention.missing {
            guard !hasOutstandingMutation() else { throw ManagedStoreError.unresolved }
            return Dictionary(uniqueKeysWithValues: requests.map { ($0.pin, .missing) })
        }
        try await reconcilePriorBoot(mise: mise, context: context)
        // Same-boot unresolved ownership blocks even a fresh approval. During an
        // owned transaction the UI can still read and use unrelated exact pins.
        try requireReviewable(requests)
        let observed = try await inspectRequests(requests, mise: mise, context: context)
        try requireReviewable(requests)
        return observed
    }

    private func reconcilePriorBoot(mise: URL, context: Context) async throws {
        if let outstanding = try journal.read(), outstanding.boot != (try boot()) {
            facts.menuBlocked.formUnion(outstanding.requests.map(\.pin))
            try await journal.recover { record in
                _ = try await self.inspectRequests(record.requests, mise: mise, context: context)
            }
            facts.menuBlocked = try blockedPins()
        }
    }

    private func requireReviewable(_ requests: [ExactApproval]) throws {
        guard let outstanding = try journal.read() else { return }
        guard activeRequests == outstanding.requests else { throw ManagedStoreError.unresolved }
        for request in requests {
            try requireReadable(node: request.node, manager: request.pin.tool == .node ? .bundledNpm : .exact(request.pin))
        }
    }

    private func inspectRequests(_ requests: [ExactApproval], mise: URL, context: Context) async throws -> [Pin: Observation] {
        var observations: [Pin: Observation] = [:]
        for request in requests {
            let (pin, node) = (request.pin, request.node)
            // Inventory errors are not evidence of absence. Inspect even managers
            // whose Node was not successfully installed.
            let rows = try await inventory(pin.tool, mise: mise, context: context)
            guard rows.contains(where: { $0.installed && $0.version == pin.version }) else {
                observations[pin] = .missing
                continue
            }
            do {
                if pin.tool == .node { _ = try await resolveNode(pin, rows: rows, mise: mise, context: context) }
                else { _ = try await resolve(node: node, manager: .exact(pin), mise: mise, context: context) }
                observations[pin] = .verified
            } catch let error as Attention {
                if case .cleanupUnconfirmed = error { throw error }
                observations[pin] = .unverified
            }
        }
        return observations
    }

    /// The owner supplies the fresh consent check; only this path is composed in the app.
    func perform(_ requests: [ExactApproval], approvedMissing: Set<Pin>,
                 revalidate: @Sendable () async throws -> Void) async
        -> (observations: [Pin: Observation], problem: (any Error)?, owned: Bool) {
        do {
            try Self.validateRequests(requests)
            try await revalidate()
            let (mise, context) = try await provider(create: true)
            let reservation = try journal.reserve(requests)
            activeRequests = requests
            facts.menuBlocked.formUnion(requests.map(\.pin))
            facts.installed.subtract(facts.menuBlocked)
            defer { activeRequests = nil }
            let mustRemainInstalled = Set(requests.map(\.pin)).subtracting(approvedMissing)
            func checkInventory(requiring node: Pin? = nil) async throws {
                var required = mustRemainInstalled
                if let node { required.insert(node) }
                for tool in Set(required.map(\.tool)) {
                    let rows = try await inventory(tool, mise: mise, context: context)
                    guard required.filter({ $0.tool == tool }).allSatisfy({ pin in
                        rows.contains { $0.installed && $0.version == pin.version }
                    }) else { throw ManagedStoreError.stale }
                }
            }
            var dispatched = false
            var problem: (any Error)?
            do {
                try await checkInventory()
                for request in requests.sorted(by: { $0.pin.tool == .node && $1.pin.tool != .node }) {
                    try await revalidate()
                    try await installAfterApproval(request, beforeInstall: { pin in
                        guard approvedMissing.contains(pin) else { throw ManagedStoreError.stale }
                        try await checkInventory(requiring: pin.tool == .node ? nil : request.node)
                        try await revalidate()
                    }, onDispatch: { dispatched = true })
                }
            } catch Attention.cleanupUnconfirmed {
                return ([:], ManagedStoreError.cleanupUnconfirmed, true)
            } catch { problem = error }

            if !dispatched, let problem,
               Task.isCancelled || problem is CancellationError || (problem as? ManagedStoreError) == .stale {
                try journal.finish(reservation)
                facts.menuBlocked.removeAll()
                return ([:], problem, false)
            }

            // The operation still owns the store while reinspecting. A cancelled
            // install must not cancel the bounded offline reconciliation too.
            var observed: [Pin: Observation] = [:]
            do {
                if dispatched {
                    let inspection = Task { try await self.inspectRequests(requests, mise: mise, context: context) }
                    observed = try await inspection.value
                } else {
                    observed = try await inspectRequests(requests, mise: mise, context: context)
                }
            } catch Attention.cleanupUnconfirmed { return ([:], ManagedStoreError.cleanupUnconfirmed, true) }
            catch { if problem == nil { problem = error } }
            try journal.finish(reservation)
            facts.menuBlocked.removeAll()
            return (observed, problem, dispatched)
        } catch { return ([:], error, false) }
    }

    private func forgetNode(_ node: Pin) {
        facts.nodes.remove(node)
        facts.installed.remove(node)
        facts.menuBundledNpm.removeValue(forKey: node)
        facts.selections.removeAll { $0.node == node }
    }

    private func forget(node: Pin, manager: Manager) {
        facts.selections.removeAll {
            guard $0.node == node else { return false }
            switch manager {
            case .bundledNpm: return $0.bundledNpm
            case .exact(let pin): return !$0.bundledNpm && $0.manager == pin
            }
        }
    }

    private func validate(node: Pin, manager: Manager) throws {
        guard node.tool == .node else { throw Attention.unsupported(node.name) }
        if case .exact(let pin) = manager, pin.tool == .node || !pin.supported { throw Attention.unsupported(pin.name) }
    }

    private nonisolated struct RemoteVersion: Decodable {
        let version: String
    }

    private nonisolated struct Installed: Decodable {
        let version: String
        let installed: Bool
        let install_path: String?
    }

    private func inventory(_ tool: Tool, mise: URL, context: Context) async throws -> [Installed] {
        let json = try await cli(mise, ["ls", "--installed", "--json", tool.backend], context: context)
        return try decode([Installed].self, json, tool.rawValue)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String, _ name: String) throws -> T {
        guard let value = try? JSONDecoder().decode(type, from: Data(json.utf8)) else { throw Attention.unverified(name) }
        return value
    }

    private func resolveNode(_ pin: Pin, rows: [Installed], mise: URL, context: Context) async throws -> URL {
        let node = try await locate(pin, command: .node, rows: rows, mise: mise, context: context)
        _ = try await version(executable: node, arguments: ["--version"], expected: "v" + pin.version,
                              name: pin.name, context: context)
        return node
    }

    private func verifyNode(_ node: Pin, mise: URL, context: Context, credit: Bool = true) async throws -> (executable: URL, rows: [Installed]) {
        do {
            let rows = try await inventory(.node, mise: mise, context: context)
            let executable = try await resolveNode(node, rows: rows, mise: mise, context: context)
            if credit { facts.nodes.insert(node) }
            return (executable, rows)
        } catch {
            forgetNode(node)
            throw error
        }
    }

    private func resolve(node: Pin, manager: Manager, mise: URL, context: Context) async throws -> Selection {
        let (nodeExecutable, rows) = try await verifyNode(node, mise: mise, context: context)
        switch manager {
        case .bundledNpm:
            return try await resolveManager(node: node, executable: nodeExecutable, pin: nil,
                                            rows: rows, mise: mise, context: context)
        case .exact(let pin):
            let installed = try await inventory(pin.tool, mise: mise, context: context)
            return try await resolveManager(node: node, executable: nodeExecutable, pin: pin,
                                            rows: installed, mise: mise, context: context)
        }
    }

    private func resolveManager(node: Pin, executable nodeExecutable: URL, pin requested: Pin?,
                                rows: [Installed], mise: URL, context: Context) async throws -> Selection {
        let entry = try await locate(requested ?? node, command: requested?.tool ?? .npm,
                                     rows: rows, mise: mise, context: context)
        let tool = requested?.tool ?? .npm
        let env = try managerEnvironment(requested, node: nodeExecutable, context: context)
        let output = try await version(executable: tool == .npm ? nodeExecutable : entry,
                                       arguments: managerArguments(requested, entry: entry) + ["--version"],
                                       expected: requested?.version, name: requested?.name ?? "bundled npm",
                                       context: (context.cwd, env))
        guard let pin = Pin(tool: tool, version: output) else { throw Attention.probeFailed("bundled npm") }
        return Selection(node: node, nodeExecutable: nodeExecutable, manager: pin, managerEntry: entry,
                         bundledNpm: requested == nil)
    }

    private func locate(_ pin: Pin, command: Tool, rows: [Installed], mise: URL, context: Context) async throws -> URL {
        let matches = rows.filter { $0.installed && $0.version == pin.version }
        guard !matches.isEmpty else { throw Attention.missing(pin.name) }
        guard matches.count == 1 else { throw Attention.unverified(pin.name) }
        let prefix = try installedPrefix(matches[0], context: context)
        let output = try await cli(mise, ["which", "-t", pin.request, command.rawValue], context: context)
        let path = output.hasSuffix("\n") ? String(output.dropLast()) : output
        return try realPath(path, within: prefix.path, directory: false)
    }

    private func installedPrefix(_ row: Installed, context: Context) throws -> URL {
        guard let path = row.install_path else { throw Attention.unverified(row.version) }
        return try realPath(path, within: context.environment["MISE_DATA_DIR"]!, directory: true)
    }

    private func realPath(_ path: String, within parent: String, directory: Bool) throws -> URL {
        guard path.hasPrefix("/"), !path.contains("\n"),
              let canonical = Self.canonicalPath(path) else { throw Attention.unverified(path) }
        var info = stat()
        guard canonical.hasPrefix(parent + "/"), lstat(canonical, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0,
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || access(canonical, X_OK) == 0 else { throw Attention.unverified(path) }
        return URL(fileURLWithPath: canonical, isDirectory: directory)
    }

    private nonisolated static func canonicalPath(_ path: String) -> String? {
        guard !path.contains("\0"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private typealias Context = (cwd: URL, environment: [String: String])
    private static let systemPath = "/usr/bin:/bin"

    private func provider(create: Bool, validating node: Pin? = nil) async throws -> (URL, Context) {
        do {
            guard let mise = await verifiedProvider() else { throw Attention.supplyBlocked }
            try Task.checkCancellation()
            return (mise, try privateContext(create: create))
        } catch {
            if let node { forgetNode(node) }
            throw error
        }
    }

    private func privateContext(create: Bool) throws -> Context {
        func directory(_ url: URL) throws {
            if create, mkdir(url.path, 0o700) != 0, errno != EEXIST { throw Attention.unverified(url.path) }
            var info = stat()
            if lstat(url.path, &info) != 0 {
                if !create, errno == ENOENT { throw Attention.missing("Private tool store") }
                throw Attention.unverified(url.path)
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
                throw Attention.unverified(url.path)
            }
        }
        try directory(root)
        let cwd = root.appendingPathComponent("context")
        try directory(cwd)
        var env = ["LANG": "C", "LC_ALL": "C", "PATH": Self.systemPath,
                   "MISE_OFFLINE": "1", "MISE_AUTO_INSTALL": "0", "MISE_NOT_FOUND_AUTO_INSTALL": "0", "MISE_VERSION_CHECK": "0",
                   "MISE_NODE_COMPILE": "0", "MISE_NODE_VERIFY": "1", "MISE_NODE_NPM_SHIM": "0",
                   "MISE_NODE_COREPACK": "0", "MISE_NODE_DEFAULT_PACKAGES_FILE": "/dev/null"]
        for key in ["HOME", "TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
                    "MISE_CONFIG_DIR", "MISE_DATA_DIR", "MISE_CACHE_DIR", "MISE_STATE_DIR", "MISE_SYSTEM_DATA_DIR"] {
            let dir = cwd.appendingPathComponent(key)
            try directory(dir)
            env[key] = dir.path
        }
        return (cwd, env)
    }

    private func cli(_ mise: URL, _ arguments: [String], context: Context, offline: Bool = true,
                     timeout: TimeInterval = ProvisioningConfiguration.commandTimeout,
                     onDispatch: () -> Void = {}) async throws -> String {
        var env = context.environment
        env["MISE_OFFLINE"] = offline ? "1" : "0"
        let stdoutCapture: ProvisioningStdoutCapture = arguments.contains("--json") ? .managedJSON : .diagnosticTail
        let result = try await invoke(mise, ["--no-config", "--no-hooks"] + arguments,
                                      context: (context.cwd, env), timeout: timeout, stdoutCapture: stdoutCapture,
                                      onDispatch: onDispatch)
        guard result.succeeded, result.terminationStatus == 0, !result.timedOut,
              arguments.first == "install" || !result.stdoutTruncated else {
            throw Attention.cliFailed(arguments.joined(separator: " "))
        }
        return result.stdout
    }

    private func version(executable: URL, arguments: [String], expected: String?, name: String,
                         context: Context) async throws -> String {
        let result = try await invoke(executable, arguments, context: context)
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, result.terminationStatus == 0, !result.timedOut, !result.stdoutTruncated,
              expected == nil || output == expected else { throw Attention.probeFailed(name) }
        return output
    }

    private func invoke(_ executable: URL, _ arguments: [String], context: Context,
                        timeout: TimeInterval = ProvisioningConfiguration.commandTimeout,
                        stdoutCapture: ProvisioningStdoutCapture = .diagnosticTail,
                        onDispatch: () -> Void = {}) async throws -> ProvisioningProcessResult {
        try Task.checkCancellation()
        // From this point the runner may start a process; treat it as dispatched.
        onDispatch()
        let result = await run(.init(executable: executable, arguments: arguments, folder: context.cwd,
                                     environment: context.environment, stdoutCapture: stdoutCapture), timeout)
        if result.cleanupUnconfirmed { throw Attention.cleanupUnconfirmed(executable.lastPathComponent) }
        try Task.checkCancellation()
        return result
    }

    /// Runs a literal package script for bounded Step 2.4 verification only.
    /// Guided dev servers need a streaming supervisor, not this finite capture runner.
    func runVerificationFixture(node: Pin, manager: Manager, registeredFolder: URL, script: String,
                                timeout: TimeInterval) async throws -> ProvisioningProcessResult {
        guard timeout.isFinite, timeout > 0 else { throw Attention.workloadBlocked }
        let prepared = try await prepareScript(node: node, manager: manager, registeredFolder: registeredFolder, script: script)
        let result = await run(prepared.invocation, timeout)
        if !result.cleanupUnconfirmed { try? prepared.removeLaunchDirectory() }
        return result
    }

    func prepareScript(node: Pin, manager: Manager, registeredFolder: URL, script: String,
                       managerRequirement: ProjectResolution.Requirement? = nil) async throws -> PreparedScript {
        guard Self.supportsScriptName(script) else { throw Attention.workloadBlocked }
        return try await prepareWorkload(node: node, manager: manager, folder: registeredFolder,
                                         managerRequirement: managerRequirement, workload: .script(script))
    }

    /// Reverify the approved pairing offline. No acquisition or default selection.
    /// The caller must revalidate approval inputs and reject unsupported repository
    /// config (including config dependencies and lockfile-root overrides).
    func prepareDependencyInstall(_ command: DependencyInstallCommand, manager: Manager, registeredFolder: URL,
                                  target: WorkspaceScope.Directory.Identity,
                                  managerRequirement: ProjectResolution.Requirement? = nil) async throws -> PreparedDependencyInstall {
        let prepared = try await prepareWorkload(node: command.selection.node, manager: manager, folder: registeredFolder,
                                                 managerRequirement: managerRequirement, workload: .install(command))
        return .init(prepared: prepared, target: target)
    }

    private enum Workload {
        case script(String)
        case install(DependencyInstallCommand)
    }

    private func prepareWorkload(node: Pin, manager: Manager, folder: URL,
                                 managerRequirement: ProjectResolution.Requirement?, workload: Workload) async throws -> PreparedScript {
        guard folder.isFileURL, folder.path.hasPrefix("/"), !folder.path.contains("\0") else { throw Attention.workloadBlocked }
        var info = stat()
        guard let path = Self.canonicalPath(folder.path), lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { throw Attention.workloadBlocked }
        try validate(node: node, manager: manager)
        try requireReadable(node: node, manager: manager)
        forget(node: node, manager: manager)
        let (mise, context) = try await provider(create: false, validating: node)
        let selection = try await resolve(node: node, manager: manager, mise: mise, context: context)
        if case .install(let install) = workload, install.selection != selection { throw ManagedStoreError.stale }
        if let managerRequirement, !managerRequirement.matches(selection.manager) {
            throw Attention.unverified(selection.manager.name)
        }
        let launch = context.cwd.appendingPathComponent(UUID().uuidString)
        guard mkdir(launch.path, 0o700) == 0 else { throw Attention.workloadBlocked }
        var cleanup = true
        defer { if cleanup { try? FileManager.default.removeItem(at: launch) } }
        do {
            let shell = try Self.lifecycleShell(in: launch, node: selection.nodeExecutable)
            let pin = selection.manager
            let npm = pin.tool == .npm
            let executable = npm ? selection.nodeExecutable : selection.managerEntry
            var env = try managerEnvironment(pin, node: selection.nodeExecutable, context: context)
            env["PATH"] = launch.appendingPathComponent("bin").path + ":" + Self.systemPath
            env["npm_config_script_shell"] = shell.path
            if !npm { env["pnpm_config_script_shell"] = shell.path }
            var controls = try managerArguments(pin, entry: selection.managerEntry)
            if npm { controls.append("--script-shell=" + shell.path) }
            // Install approval never runs a probe in the mutable checkout.
            // Run retains its existing project-context verification.
            let probeFolder: URL
            switch workload {
            case .script: probeFolder = folder
            case .install: probeFolder = context.cwd
            }
            let projectContext = (cwd: probeFolder, environment: env)
            _ = try await version(executable: executable, arguments: controls + ["--version"], expected: pin.version,
                                      name: pin.name, context: projectContext)
            guard try await resolve(node: node, manager: manager, mise: mise, context: context) == selection else {
                if case .install = workload { throw ManagedStoreError.stale }
                throw Attention.unverified(pin.name)
            }
            try requireReadable(node: node, manager: manager)
            facts.selections.append(selection)
            try Task.checkCancellation()
            let arguments: [String]
            let outputCommand: String?
            switch workload {
            case .install(let install):
                // Only this literal launch gets network access. Probes and Run
                // still use the original offline controls and private config.
                env["npm_config_offline"] = "false"
                if !npm { env["pnpm_config_offline"] = "false" }
                arguments = install.arguments
                outputCommand = nil
            case .script(let script):
                arguments = controls + [npm ? "run-script" : "run", "--", script]
                let displayScript = script.allSatisfy { $0.isLetter || $0.isNumber || "-_.:".contains($0) }
                    ? script : script.debugDescription
                outputCommand = "\(pin.tool.rawValue) run \(displayScript)"
            }
            cleanup = false
            return .init(invocation: .init(executable: executable, arguments: arguments, folder: folder,
                                           environment: env), launchDirectory: launch, outputCommand: outputCommand)
        } catch Attention.cleanupUnconfirmed(let phase) {
            cleanup = false
            throw Attention.cleanupUnconfirmed(phase)
        }
    }

    private func managerArguments(_ pin: Pin?, entry: URL) throws -> [String] {
        guard let pin, pin.tool == .pnpm else { return [entry.path, "--offline", "--workspaces=false"] }
        switch pin.components[0] {
        case 11:
            // v11's run parser rejects the other settings as flags. Its config reader
            // applies pnpm_config_* after local settings, so use that overlay instead.
            return ["--pm-on-fail=ignore"]
        case 12:
            return ["--pm-on-fail=ignore", "--runtime-on-fail=ignore", "--ignore-pnpmfile", "--offline",
                    "--config.verify-deps-before-run=false", "--config.shell-emulator=false"]
        default: throw Attention.unsupported(pin.name)
        }
    }

    private func managerEnvironment(_ pin: Pin?, node: URL?, context: Context) throws -> [String: String] {
        var env = context.environment
        if let node {
            let nodeBin = node.deletingLastPathComponent().path
            guard !nodeBin.contains(":") else { throw Attention.workloadBlocked }
            env["PATH"] = nodeBin + ":" + Self.systemPath
        }
        env["npm_config_offline"] = "true"
        env["npm_config_update_notifier"] = "false"
        // npm requires separate paths for its user and global config sources.
        env["npm_config_userconfig"] = try emptyManagerConfig("npm-user.conf", in: context.cwd)
        env["npm_config_globalconfig"] = try emptyManagerConfig("npm-global.conf", in: context.cwd)
        if let pin, pin.tool == .pnpm {
            switch pin.components[0] {
            case 11:
                env["pnpm_config_verify_deps_before_run"] = "false"
                env["pnpm_config_offline"] = "true"
            case 12: env["pnpm_config_verify_deps_before_run"] = "false"
            default: throw Attention.unsupported(pin.name)
            }
            env["pnpm_config_pm_on_fail"] = "ignore"
            env["pnpm_config_runtime_on_fail"] = "ignore"
            env["pnpm_config_ignore_pnpmfile"] = "true"
            env["pnpm_config_runtime"] = "false"
            env["pnpm_config_shell_emulator"] = "false"
        }
        return env
    }

    private func emptyManagerConfig(_ name: String, in directory: URL) throws -> String {
        let path = directory.appendingPathComponent(name).path
        // Initialize on first use, including for existing stores; never truncate existing files.
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        if fd >= 0 {
            close(fd)
        } else if errno != EEXIST {
            throw Attention.unverified(path)
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
              info.st_nlink == 1, info.st_size == 0 else {
            throw Attention.unverified(path)
        }
        return path
    }

    // Package managers prepend local bins before invoking their script shell. Restore just Node,
    // without changing the rest of their PATH or interpreting any of their shell arguments.
    nonisolated static func lifecycleShell(in launch: URL, node: URL) throws -> URL {
        let bin = launch.appendingPathComponent("bin")
        guard !bin.path.contains(":"), mkdir(bin.path, 0o700) == 0 else { throw Attention.workloadBlocked }
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("node"), withDestinationURL: node)
        let shell = launch.appendingPathComponent("script-shell")
        let quotedBin = "'" + bin.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let contents = "#!/bin/sh\nPATH=\(quotedBin)${PATH:+:$PATH}\nexport PATH\nexec /bin/sh \"$@\"\n"
        try Data(contents.utf8).write(to: shell, options: .withoutOverwriting)
        guard chmod(shell.path, 0o500) == 0 else { throw Attention.workloadBlocked }
        return shell
    }

}
