import Foundation

nonisolated struct ProvisioningCheck: Identifiable, Equatable, Sendable {
    enum ID: String, CaseIterable, Identifiable, Sendable {
        case developerTools
        case homebrew
        case githubCLI
        case githubDesktop

        nonisolated var id: String { rawValue }

        nonisolated var title: String {
            switch self {
            case .developerTools: return "Apple developer tools"
            case .homebrew: return "Homebrew"
            case .githubCLI: return "GitHub CLI"
            case .githubDesktop: return "GitHub Desktop"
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

    nonisolated static var all: [ProvisioningCheck] {
        ID.allCases.map { ProvisioningCheck(id: $0, state: .checking) }
    }
}

nonisolated struct ProvisioningInspection: Sendable {
    let developerTools: ProvisioningCheck
    let developerToolsExecutableURL: URL?
    let homebrew: ProvisioningCheck
    let githubCLI: ProvisioningCheck
    let githubDesktop: ProvisioningCheck
    let githubCLIContext: ProvisioningGitHubCLIContext?
    let githubCLICleanupUnconfirmed: Bool

    nonisolated init(
        developerTools: ProvisioningCheck,
        developerToolsExecutableURL: URL?,
        homebrew: ProvisioningCheck,
        githubCLI: ProvisioningCheck = ProvisioningCheck(id: .githubCLI, state: .checking),
        githubCLIContext: ProvisioningGitHubCLIContext? = nil,
        githubCLICleanupUnconfirmed: Bool = false,
        githubDesktop: ProvisioningCheck = ProvisioningCheck(id: .githubDesktop, state: .checking)
    ) {
        self.developerTools = developerTools
        self.developerToolsExecutableURL = developerToolsExecutableURL
        self.homebrew = homebrew
        self.githubCLI = githubCLI
        self.githubDesktop = githubDesktop
        self.githubCLIContext = githubCLIContext
        self.githubCLICleanupUnconfirmed = githubCLICleanupUnconfirmed
    }
}

nonisolated struct ProvisioningTargetedInspection: Sendable {
    let checks: [ProvisioningCheck]
    let githubCLI: ProvisioningCheck?
    let githubCLIContext: ProvisioningGitHubCLIContext?
    let githubCLICleanupUnconfirmed: Bool

    nonisolated init(
        checks: [ProvisioningCheck],
        githubCLI: ProvisioningCheck? = nil,
        githubCLIContext: ProvisioningGitHubCLIContext? = nil,
        githubCLICleanupUnconfirmed: Bool = false
    ) {
        self.checks = checks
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
}
