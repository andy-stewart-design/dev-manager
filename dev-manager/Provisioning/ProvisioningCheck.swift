import Foundation

nonisolated struct ProvisioningCheck: Identifiable, Equatable, Sendable {
    enum ID: String, CaseIterable, Identifiable, Sendable {
        case developerTools
        case homebrew
        case fnm
        case node
        case pnpm
        case githubCLI

        nonisolated var id: String { rawValue }

        nonisolated var title: String {
            switch self {
            case .developerTools: return "Apple developer tools"
            case .homebrew: return "Homebrew"
            case .fnm: return "Fast Node Manager (fnm)"
            case .node: return "Node"
            case .pnpm: return "pnpm"
            case .githubCLI: return "GitHub CLI"
            }
        }
    }

    enum State: Equatable, Sendable {
        case checking
        case waiting(String)
        case unverified(String)
        case ready(String)
        case missing(String)
        case attention(String)

        nonisolated var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        nonisolated var isSatisfied: Bool {
            if case .ready = self { return true }
            return false
        }

        nonisolated var isMissing: Bool {
            if case .missing = self { return true }
            return false
        }

        nonisolated var isUnverified: Bool {
            if case .unverified = self { return true }
            return false
        }

        nonisolated var isAttention: Bool {
            if case .attention = self { return true }
            return false
        }
    }

    let id: ID
    let state: State

    /// Ready rows use the concrete version reported by the selected context;
    /// missing and attention rows intentionally retain the generic tool title.
    nonisolated var rowTitle: String {
        guard case let .ready(detail) = state, id == .node || id == .pnpm,
              let first = detail.firstNonEmptyLine else { return id.title }
        return first.split(separator: ";", maxSplits: 1).first.map(String.init) ?? id.title
    }

    nonisolated static var all: [ProvisioningCheck] {
        ID.allCases.map { ProvisioningCheck(id: $0, state: .checking) }
    }
}

nonisolated struct ProvisioningInspection: Sendable {
    let developerTools: ProvisioningCheck
    let developerToolsExecutableURL: URL?
    let homebrew: ProvisioningCheck
    let fnm: ProvisioningCheck
    let fnmExecutableURL: URL?
    let chosenFNMDirectoryURL: URL?
    let node: ProvisioningCheck
    let pnpm: ProvisioningCheck
    let runtimeContext: ProvisioningRuntimeContext?
    let githubCLI: ProvisioningCheck
    let githubCLIContext: ProvisioningGitHubCLIContext?
    let githubCLICleanupUnconfirmed: Bool

    nonisolated init(
        developerTools: ProvisioningCheck,
        developerToolsExecutableURL: URL?,
        homebrew: ProvisioningCheck,
        fnm: ProvisioningCheck,
        fnmExecutableURL: URL?,
        chosenFNMDirectoryURL: URL?,
        node: ProvisioningCheck,
        pnpm: ProvisioningCheck,
        runtimeContext: ProvisioningRuntimeContext?,
        githubCLI: ProvisioningCheck = ProvisioningCheck(id: .githubCLI, state: .checking),
        githubCLIContext: ProvisioningGitHubCLIContext? = nil,
        githubCLICleanupUnconfirmed: Bool = false
    ) {
        self.developerTools = developerTools
        self.developerToolsExecutableURL = developerToolsExecutableURL
        self.homebrew = homebrew
        self.fnm = fnm
        self.fnmExecutableURL = fnmExecutableURL
        self.chosenFNMDirectoryURL = chosenFNMDirectoryURL
        self.node = node
        self.pnpm = pnpm
        self.runtimeContext = runtimeContext
        self.githubCLI = githubCLI
        self.githubCLIContext = githubCLIContext
        self.githubCLICleanupUnconfirmed = githubCLICleanupUnconfirmed
    }
}

nonisolated struct ProvisioningTargetedInspection: Sendable {
    let checks: [ProvisioningCheck]
    let fnmExecutableURL: URL?
    let chosenFNMDirectoryURL: URL?
    let runtimeContext: ProvisioningRuntimeContext?
    let githubCLI: ProvisioningCheck?
    let githubCLIContext: ProvisioningGitHubCLIContext?
    let githubCLICleanupUnconfirmed: Bool

    nonisolated init(
        checks: [ProvisioningCheck],
        fnmExecutableURL: URL?,
        chosenFNMDirectoryURL: URL? = nil,
        runtimeContext: ProvisioningRuntimeContext?,
        githubCLI: ProvisioningCheck? = nil,
        githubCLIContext: ProvisioningGitHubCLIContext? = nil,
        githubCLICleanupUnconfirmed: Bool = false
    ) {
        self.checks = checks
        self.fnmExecutableURL = fnmExecutableURL
        self.chosenFNMDirectoryURL = chosenFNMDirectoryURL
        self.runtimeContext = runtimeContext
        self.githubCLI = githubCLI
        self.githubCLIContext = githubCLIContext
        self.githubCLICleanupUnconfirmed = githubCLICleanupUnconfirmed
    }
}

extension String {
    nonisolated var firstNonEmptyLine: String? {
        split(whereSeparator: \.isNewline)
            .map(String.init)
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    nonisolated func containsToken(_ expected: String) -> Bool {
        components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
            .contains(expected)
    }
}
