import Foundation

/// A suggestion from snapshot facts, not authority to run or install anything.
nonisolated struct ProjectResolution: Sendable {
    typealias Tool = ManagedToolchain.Tool
    typealias Pin = ManagedToolchain.Pin
    typealias Declaration = ProjectMetadata.Declaration

    enum Status: Equatable, Sendable {
        case attention, deferredDiscovery, needsVerification, ready
    }

    enum Origin: Equatable, Sendable {
        case declared, lockfiles, policy
    }

    struct Requirement: Sendable {
        let tool: Tool
        let origin: Origin
        let sources: [Declaration]
        /// Only stable candidates in the supported invocation range are eligible.
        fileprivate let range: ProjectVersionRange
        fileprivate let rejected: Set<Pin>

        func matches(_ pin: Pin) -> Bool { pin.tool == tool && pin.supported && range.matches(pin) && !rejected.contains(pin) }
    }

    let registeredFolder: URL
    let status: Status
    let node: Pin?
    /// `.bundledNpm` is not interchangeable with a standalone `.exact(npm)`.
    let manager: ManagedToolchain.Manager?
    let bundledNpmVersion: Pin?
    let workspace: String?
    let membershipSources: [String]
    let nodeRequirement: Requirement?
    let checkedInheritedSelectors: [Declaration]
    let managerRequirement: Requirement?
    /// Queries belong to explicit Set up requirements, never local recognition or Run.
    let deferred: [Requirement]
    let scripts: [String]
    let suggestedScript: String?
    let diagnostics: [ProjectMetadata.Diagnostic]

    /// Display arguments only (not a shell command or full managed invocation).
    func command(for script: String) -> [String]? {
        guard status != .attention, scripts.contains(script), let tool = managerRequirement?.tool else { return nil }
        return [tool.rawValue, tool == .npm ? "run-script" : "run", "--", script]
    }

    static func resolve(_ metadata: ProjectMetadata, using snapshot: ManagedToolchain.Snapshot,
                        retainingDefaultNode: Pin? = nil, retainingDefaultManager: Pin? = nil) -> Self {
        var diagnostics = metadata.diagnostics
        var nodeRequirement: Requirement?
        var checkedInheritedSelectors: [Declaration] = []
        var managerRequirement: Requirement?
        var node: Pin?
        var manager: ManagedToolchain.Manager?
        var bundledVersion: Pin?
        var deferred: [Requirement] = []

        func result(_ status: Status) -> Self {
            .init(registeredFolder: metadata.registeredFolder, status: status, node: node, manager: manager,
                  bundledNpmVersion: bundledVersion, workspace: metadata.workspace?.folder,
                  membershipSources: metadata.membershipSources, nodeRequirement: nodeRequirement,
                  checkedInheritedSelectors: checkedInheritedSelectors, managerRequirement: managerRequirement,
                  deferred: deferred, scripts: metadata.scripts,
                  suggestedScript: status != .attention && metadata.scripts.contains("dev") ? "dev" : nil,
                  diagnostics: diagnostics)
        }

        guard let package = metadata.package, !diagnostics.contains(where: { $0.level == .attention }) else {
            return result(.attention)
        }
        let scopes = [package] + [metadata.workspace].compactMap { $0 }
        do {
            let managerChoice = try chooseManager(scopes, diagnostics: &diagnostics)
            let tool = managerChoice.tool
            let bundled = tool == .npm && managerChoice.exact == nil
            let nodeChoice = try nodeConstraints(scopes)
            checkedInheritedSelectors = nodeChoice.inheritedChecks
            let npmOrPnpmEngines = scopes.compactMap { $0.engines[tool] }
            let managerConstraints = try constraints(for: tool, sources: npmOrPnpmEngines, initial: invocationRange(for: tool))
            if let exact = managerChoice.exact, !managerConstraints.matches(exact) {
                throw problem("\(exact.name) from \(describe(managerChoice.evidence)) does not satisfy \(describe(npmOrPnpmEngines)).")
            }
            let mgrRequirement = Requirement(tool: tool, origin: managerChoice.origin,
                                             sources: managerChoice.evidence + npmOrPnpmEngines,
                                             range: managerChoice.exact.map { ProjectVersionRange(exact: $0) } ?? managerConstraints, rejected: [])
            managerRequirement = mgrRequirement
            let nodeReq = Requirement(tool: .node, origin: nodeChoice.sources.isEmpty ? .policy : .declared,
                                      sources: nodeChoice.sources, range: nodeChoice.range, rejected: [])
            nodeRequirement = nodeReq
            manager = bundled ? .bundledNpm : managerChoice.exact.map { .exact($0) }

            func exactManagerPair(_ selection: ManagedToolchain.Selection) -> Bool {
                snapshot.nodes.contains(selection.node) && selection.bundledNpm == bundled && mgrRequirement.matches(selection.manager)
            }
            let usableNodes = Set(snapshot.selections.filter(exactManagerPair).map(\.node))
            let incompatibleBundledNodes = bundled ? Set(snapshot.selections.filter {
                snapshot.nodes.contains($0.node) && $0.bundledNpm && $0.manager.tool == .npm && !mgrRequirement.matches($0.manager)
            }.map(\.node)).subtracting(usableNodes) : []

            if let exact = nodeChoice.exact {
                node = exact
            } else {
                let useDefault = nodeReq.range == .any
                // Prefer a complete usable default before one that still needs verification.
                if useDefault, !usableNodes.isEmpty {
                    node = snapshot.proposal(for: .node, retainingDefault: retainingDefaultNode) {
                        nodeReq.matches($0) && usableNodes.contains($0)
                    }
                }
                if node == nil {
                    node = snapshot.proposal(for: .node, retainingDefault: useDefault ? retainingDefaultNode : nil) {
                        nodeReq.matches($0) && !incompatibleBundledNodes.contains($0)
                    }
                }
            }
            if let node, incompatibleBundledNodes.contains(node) {
                bundledVersion = snapshot.selections.first { $0.node == node && $0.bundledNpm && $0.manager.tool == .npm }?.manager
                throw problem("Verified \(node.name) bundles \(bundledVersion?.name ?? "npm"), which does not satisfy \(describe(npmOrPnpmEngines)); bundled npm is not substituted.")
            }
            if !bundled, manager == nil {
                if let exact = npmOrPnpmEngines.compactMap({ exactPin(in: $0, for: tool) }).first {
                    manager = .exact(exact)
                } else {
                    let pin = snapshot.proposal(for: tool, on: node,
                                                retainingDefault: npmOrPnpmEngines.isEmpty ? retainingDefaultManager : nil,
                                                matching: mgrRequirement.matches)
                    manager = pin.map { .exact($0) }
                }
            }

            if node == nil {
                deferred.append(.init(tool: nodeReq.tool, origin: nodeReq.origin, sources: nodeReq.sources,
                                      range: nodeReq.range, rejected: incompatibleBundledNodes))
                if incompatibleBundledNodes.contains(where: nodeReq.matches) {
                    diagnostics.append(.init(level: .warning, message: "Known Node pairings with incompatible bundled npm were skipped: \(describe(npmOrPnpmEngines))."))
                }
            }
            if manager == nil { deferred.append(mgrRequirement) }
            if !deferred.isEmpty {
                let tools = deferred.map { $0.tool.rawValue }.joined(separator: ", ")
                diagnostics.append(.init(level: .warning, message: "No compatible verified or cached choice for \(tools). Set up requirements can query stable candidates before approval."))
                return result(.deferredDiscovery)
            }
            if let node, let manager, let pairing = snapshot.selections.first(where: {
                guard $0.node == node && exactManagerPair($0) else { return false }
                switch manager {
                case .bundledNpm: return $0.bundledNpm
                case .exact(let pin): return !$0.bundledNpm && $0.manager == pin
                }
            }) {
                if bundled { bundledVersion = pairing.manager }
                return result(.ready)
            }
            let managerName: String
            switch manager {
            case .exact(let pin): managerName = pin.name
            default: managerName = "its bundled npm (version not verified)"
            }
            diagnostics.append(.init(level: .warning, message: "No verified pairing for \(node?.name ?? "Node") and \(managerName). An exact proposal does not establish installation or compatibility."))
            return result(.needsVerification)
        } catch {
            diagnostics.append(error as? ProjectMetadata.Diagnostic ?? problem("Project requirements could not be resolved."))
            return result(.attention)
        }
    }

    private struct ManagerChoice {
        let tool: Tool
        let origin: Origin
        let exact: Pin?
        let evidence: [Declaration]
    }

    private static func chooseManager(_ scopes: [ProjectMetadata.Scope],
                                      diagnostics: inout [ProjectMetadata.Diagnostic]) throws -> ManagerChoice {
        let declarations = scopes.compactMap(\.manager)
        let markers = scopes.flatMap(\.managerEvidence)
        if !declarations.isEmpty {
            let pins = try declarations.map { declaration -> Pin in
                let parts = declaration.value.split(separator: "@", omittingEmptySubsequences: false)
                guard let name = parts.first, let tool = Tool(rawValue: String(name)), tool != .node else {
                    throw problem("Unsupported package manager: \(describe([declaration])). Guided supports npm and pnpm.")
                }
                guard parts.count == 2, let pin = Pin(tool: tool, version: String(parts[1])) else {
                    throw problem("Unsupported packageManager selector: \(describe([declaration])). Expected an exact stable version, not a tag, range or URL.")
                }
                guard pin.supported else { throw problem("Managed invocation is unsupported for \(describe([declaration])).") }
                return pin
            }
            let pin = pins[0]
            guard pins.allSatisfy({ $0 == pin }) else { throw problem("Conflicting packageManager declarations: \(describe(declarations)).") }
            let conflicting = markers.filter { $0.value != pin.tool.rawValue }
            if !conflicting.isEmpty {
                diagnostics.append(.init(level: .warning, message: "\(pin.name) from packageManager takes precedence over conflicting lockfiles or manager markers: \(describe(conflicting))."))
            }
            return .init(tool: pin.tool, origin: .declared, exact: pin, evidence: declarations)
        }
        let families = Set(markers.map(\.value))
        guard families.count <= 1 else { throw problem("Conflicting package manager evidence without packageManager: \(describe(markers)).") }
        if let name = families.first {
            guard let tool = Tool(rawValue: name), tool != .node else {
                throw problem("Unsupported package manager evidence: \(describe(markers)). Guided supports npm and pnpm.")
            }
            return .init(tool: tool, origin: .lockfiles, exact: nil, evidence: markers)
        }
        return .init(tool: .npm, origin: .policy, exact: nil, evidence: [])
    }

    private static func nodeConstraints(_ scopes: [ProjectMetadata.Scope]) throws -> (sources: [Declaration], range: ProjectVersionRange, exact: Pin?, inheritedChecks: [Declaration]) {
        for scope in scopes where scope.selectors.count > 1 {
            let parsed = try scope.selectors.map(parse)
            guard parsed.dropFirst().allSatisfy({ $0 == parsed[0] }) else {
                throw problem("Competing Node selectors in the same folder: \(describe(scope.selectors)).")
            }
        }
        let selectors = scopes.flatMap(\.selectors)
        let engines = scopes.compactMap { $0.engines[.node] }
        let sources = selectors + engines
        // Inherited selectors must overlap the nearest selector under all applicable
        // engines, but only the nearest selector and engines constrain the final choice.
        _ = try constraints(for: .node, sources: sources, initial: .any)
        let nearest = scopes.first(where: { !$0.selectors.isEmpty })?.selectors ?? []
        let inheritedChecks = Array(selectors.dropFirst(nearest.count))
        let effective = nearest + engines
        let range = try constraints(for: .node, sources: effective, initial: .any)
        return (effective, range, effective.compactMap { exactPin(in: $0, for: .node) }.first, inheritedChecks)
    }

    private static func exactPin(in declaration: Declaration, for tool: Tool) -> Pin? {
        let value = declaration.value.trimmingCharacters(in: .whitespaces)
        return Pin(tool: tool, version: value.hasPrefix("=") ? String(value.dropFirst()) : value)
    }

    private static func parse(_ declaration: Declaration) throws -> ProjectVersionRange {
        guard let range = ProjectVersionRange(declaration.value) else {
            throw problem("Unsupported version syntax: \(describe([declaration])). Use plain stable versions or supported semver constraints.")
        }
        return range
    }

    private static func constraints(for tool: Tool, sources: [Declaration], initial: ProjectVersionRange) throws -> ProjectVersionRange {
        let range = try sources.reduce(initial) { try $0.intersection(parse($1)) }
        guard !range.isEmpty else {
            throw problem("No compatible supported \(tool.rawValue) version satisfies \(describe(sources)).")
        }
        return range
    }

    private static func invocationRange(for tool: Tool) -> ProjectVersionRange {
        guard tool == .pnpm else { return .any }
        return ProjectVersionRange(majorVersions: ManagedToolchain.supportedPnpmMajors)
    }

    private static func describe(_ sources: [Declaration]) -> String {
        sources.map { "\(String(reflecting: $0.value)) in \($0.source)" }.joined(separator: "; ")
    }

    private static func problem(_ message: String) -> ProjectMetadata.Diagnostic { .init(level: .attention, message: message) }
}
