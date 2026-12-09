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

        init(nodes: Set<Pin> = [], selections: [Selection] = [], candidates: [Tool: [Pin]] = [:]) {
            self.nodes = nodes
            self.selections = selections
            self.candidates = candidates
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
             cleanupUnconfirmed(String), noCandidate(String), probeFailed(String), workloadBlocked

        var errorDescription: String? {
            switch self {
            case .unsupported(let name): "Managed invocation is not supported for \(name)."
            case .missing(let name): "\(name) is missing from the private store."
            case .unverified(let name): "\(name) has unverified or unsafe private store state."
            case .supplyBlocked: "Managed tools require verified private mise from Development Setup."
            case .cliFailed(let phase): "Private mise could not complete \(phase). Reinspect before retrying, or use Custom."
            case .cleanupUnconfirmed(let phase): "Private tool operation did not confirm cleanup: \(phase)."
            case .noCandidate(let name): "No compatible stable \(name) was found. Retry setup or use Custom."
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
    func discoverForSetup(_ tool: Tool, on node: Pin? = nil, retainingDefault retained: Pin? = nil,
                          matching: @Sendable (Pin) -> Bool) async throws -> Pin {
        if let local = facts.proposal(for: tool, on: node, retainingDefault: retained, matching: matching) { return local }
        let (mise, context) = try await provider(create: true)
        let json = try await cli(mise, ["ls-remote", "--json", tool.backend], context: context, offline: false, timeout: 60)
        let versions = try decode([String].self, json, tool.rawValue)
        facts.candidates[tool] = versions.compactMap { Pin(tool: tool, version: $0) }
        guard let result = facts.proposal(for: tool, on: node, retainingDefault: retained, matching: matching) else {
            throw Attention.noCandidate(tool.rawValue)
        }
        return result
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
        if let outstanding = try journal.read(), outstanding.boot != (try boot()) {
            try await journal.recover { record in
                _ = try await self.inspectRequests(record.requests, mise: mise, context: context)
            }
        }
        // Same-boot unresolved ownership blocks even a fresh approval. During an
        // owned transaction the UI can still read and use unrelated exact pins.
        try requireReviewable(requests)
        let observed = try await inspectRequests(requests, mise: mise, context: context)
        try requireReviewable(requests)
        return observed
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
            return (observed, problem, dispatched)
        } catch { return ([:], error, false) }
    }

    private func forgetNode(_ node: Pin) {
        facts.nodes.remove(node)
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
        guard matches.count == 1, let rawPrefix = matches[0].install_path else { throw Attention.unverified(pin.name) }
        let data = context.environment["MISE_DATA_DIR"]!
        let prefix = try realPath(rawPrefix, within: data, directory: true)
        let output = try await cli(mise, ["which", "-t", pin.request, command.rawValue], context: context)
        let path = output.hasSuffix("\n") ? String(output.dropLast()) : output
        return try realPath(path, within: prefix.path, directory: false)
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
        guard registeredFolder.isFileURL, registeredFolder.path.hasPrefix("/"), !registeredFolder.path.contains("\0"),
              Self.supportsScriptName(script) else { throw Attention.workloadBlocked }
        var info = stat()
        guard let path = Self.canonicalPath(registeredFolder.path), lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { throw Attention.workloadBlocked }
        let folder = registeredFolder
        try validate(node: node, manager: manager)
        try requireReadable(node: node, manager: manager)
        forget(node: node, manager: manager)
        let (mise, context) = try await provider(create: false, validating: node)
        let selection = try await resolve(node: node, manager: manager, mise: mise, context: context)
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
            let projectContext = (cwd: folder, environment: env)
            _ = try await version(executable: executable, arguments: controls + ["--version"], expected: pin.version,
                                      name: pin.name, context: projectContext)
            guard try await resolve(node: node, manager: manager, mise: mise, context: context) == selection else {
                throw Attention.unverified(pin.name)
            }
            try requireReadable(node: node, manager: manager)
            facts.selections.append(selection)
            try Task.checkCancellation()
            cleanup = false
            return .init(invocation: .init(executable: executable, arguments: controls + [npm ? "run-script" : "run", "--", script],
                                           folder: folder, environment: env), launchDirectory: launch)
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

    private func managerEnvironment(_ pin: Pin?, node: URL, context: Context) throws -> [String: String] {
        var env = context.environment
        let nodeBin = node.deletingLastPathComponent().path
        guard !nodeBin.contains(":") else { throw Attention.workloadBlocked }
        env["PATH"] = nodeBin + ":" + Self.systemPath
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
