extension ProvisioningModel {
    enum ToolRowAction: Equatable {
        case none
        case install(label: String, reason: String, enabled: Bool)
        case check(label: String, reason: String, enabled: Bool)
        case progress(String)

        var label: String? {
            switch self {
            case .none, .progress: return nil
            case let .install(label, _, _), let .check(label, _, _): return label
            }
        }

        var reason: String? {
            switch self {
            case .none: return nil
            case let .install(_, reason, _), let .check(_, reason, _), let .progress(reason): return reason
            }
        }

        var isEnabled: Bool {
            switch self {
            case let .install(_, _, enabled): return enabled
            case let .check(_, _, enabled): return enabled
            case .none, .progress: return false
            }
        }
    }

    var developerToolsReady: Bool {
        state(for: .developerTools)?.isReady == true
    }

    func rowAction(for id: ProvisioningCheck.ID) -> ToolRowAction {
        if let activeToolID {
            if activeToolID == id { return .progress(progressLabel(for: id)) }
            return disabledAction(for: id)
        }
        if let target = activeInspectionTargetID {
            if target == id { return .progress("Checking \(id.title)…") }
            return disabledAction(for: id)
        }
        if isBusy {
            return disabledAction(for: id)
        }
        if id == .developerTools, commandLineToolsRequestNeedsCheck {
            return .check(label: "Check installation", reason: "Apple's installer was opened. Finish or cancel it, then verify the actual installation.", enabled: true)
        }
        if id == .homebrew, homebrewHandoffNeedsCheck {
            let reason = switch state(for: id) {
            case .waiting(let detail), .attention(let detail): detail
            default: "Check the current Homebrew installation before retrying."
            }
            return .check(label: "Check installation", reason: reason, enabled: true)
        }

        guard let state = state(for: id) else {
            return .install(label: "Install", reason: "Check the machine before installing this tool.", enabled: false)
        }
        switch state {
        case .ready:
            return .none
        case let .attention(detail):
            return .check(label: "Check again", reason: detail, enabled: true)
        case let .waiting(detail):
            return .check(label: "Check installation", reason: detail, enabled: true)
        case .checking:
            return .progress("Checking the current machine state…")
        case let .missing(detail), let .unverified(detail):
            let prerequisite = prerequisiteReason(for: id)
            let eligible = prerequisite == nil && isInstallableMissing(id)
            return .install(label: "Install", reason: eligible ? detail : (prerequisite ?? detail), enabled: eligible)
        }
    }

    private func disabledAction(for id: ProvisioningCheck.ID) -> ToolRowAction {
        guard let state = state(for: id) else {
            return .install(label: "Install", reason: "Another setup operation is in progress.", enabled: false)
        }
        switch state {
        case .ready:
            return .none
        case let .attention(detail):
            return .check(label: "Check again", reason: "Another setup operation is in progress. \(detail)", enabled: false)
        case let .waiting(detail):
            return .check(label: "Check installation", reason: "Another setup operation is in progress. \(detail)", enabled: false)
        default:
            return .install(label: "Install", reason: "Another setup operation is in progress.", enabled: false)
        }
    }

    private func progressLabel(for id: ProvisioningCheck.ID) -> String {
        switch id {
        case .developerTools: return "Requesting Apple's installer…"
        case .homebrew: return "Opening Homebrew Installer…"
        case .githubCLI, .githubDesktop: return "Installing \(id.title)…"
        }
    }

    private func isInstallableMissing(_ id: ProvisioningCheck.ID) -> Bool {
        guard state(for: id)?.isMissing == true else { return false }
        switch id {
        case .developerTools: return !commandLineToolsRequestNeedsCheck
        case .homebrew: return !homebrewHandoffNeedsCheck
        case .githubCLI, .githubDesktop: return true
        }
    }

    func prerequisiteReason(for id: ProvisioningCheck.ID) -> String? {
        guard isSupportedEnvironment else { return supportedEnvironmentIssue.map { "This action is unavailable: \($0)." } }
        guard hasCompletedCheck else { return "Check installation before installing a tool." }
        switch id {
        case .githubCLI, .githubDesktop:
            guard !homebrewInstalls.terminating else { return "Dev Manager is preparing to quit." }
            guard developerToolsReady, state(for: .homebrew)?.isReady == true else {
                return "Install and verify Apple developer tools and Homebrew first."
            }
        case .developerTools:
            break
        case .homebrew:
            if !developerToolsReady { return "Install and verify Apple developer tools first." }
        }
        return nil
    }

    var canRequestCommandLineTools: Bool { canInstall(.developerTools) }
    var canRequestHomebrew: Bool { canInstall(.homebrew) }

    var canInstallGitHubCLI: Bool { canInstall(.githubCLI) }
    var canInstallGitHubDesktop: Bool { canInstall(.githubDesktop) }

    func canInstall(_ id: ProvisioningCheck.ID) -> Bool {
        !isBusy && prerequisiteReason(for: id) == nil && isInstallableMissing(id)
    }
}
