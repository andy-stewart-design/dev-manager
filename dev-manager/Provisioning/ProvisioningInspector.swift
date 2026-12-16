import Foundation

nonisolated enum ProvisioningInspector {
    typealias ApplicationLookup = @MainActor @Sendable (String) -> URL?

    nonisolated static func inspect(
        findApplication: ApplicationLookup? = nil
    ) async -> ProvisioningInspection {
        let developerTools = await checkDeveloperTools()
        let homebrew = await checkHomebrew()
        let githubCLI = await ProvisioningGitHubCLIInspector.inspect()
        return ProvisioningInspection(
            developerTools: developerTools.check,
            developerToolsExecutableURL: developerTools.executableURL,
            homebrew: homebrew.check,
            githubCLI: githubCLI.check,
            githubCLIContext: githubCLI.context, githubCLICleanupUnconfirmed: githubCLI.cleanupUnconfirmed,
            githubDesktop: await checkGitHubDesktop(findApplication: findApplication)
        )
    }

    nonisolated static func inspect(
        target id: ProvisioningCheck.ID,
        findApplication: ApplicationLookup? = nil
    ) async -> ProvisioningTargetedInspection {
        switch id {
        case .developerTools:
            let result = await checkDeveloperTools()
            return ProvisioningTargetedInspection(checks: [result.check])
        case .homebrew:
            let result = await checkHomebrew()
            return ProvisioningTargetedInspection(checks: [result.check])
        case .githubDesktop:
            return ProvisioningTargetedInspection(checks: [await checkGitHubDesktop(findApplication: findApplication)])
        case .githubCLI:
            let result = await ProvisioningGitHubCLIInspector.inspect()
            return ProvisioningTargetedInspection(
                checks: [result.check],
                githubCLI: result.check,
                githubCLIContext: result.context, githubCLICleanupUnconfirmed: result.cleanupUnconfirmed
            )
        }
    }

    @MainActor
    private static func checkGitHubDesktop(findApplication: ApplicationLookup?) -> ProvisioningCheck {
        var desktop = GitHubDesktop()
        if let findApplication { desktop.findApplication = findApplication }
        return ProvisioningCheck(
            id: .githubDesktop,
            state: desktop.isInstalled ? .ready("GitHub Desktop was found by macOS.")
                : .missing("GitHub Desktop was not found by macOS.")
        )
    }

    private nonisolated static func checkDeveloperTools() async -> (check: ProvisioningCheck, executableURL: URL?) {
        let selector = await ProvisioningCommandRunner.run(URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["-p"])
        guard selector.succeeded, let selectedPath = selector.stdout.firstNonEmptyLine else {
            if selector.timedOut {
                return (ProvisioningCheck(id: .developerTools, state: .attention(selector.failureDescription(for: "xcode-select", timeout: ProvisioningConfiguration.commandTimeout))), nil)
            }
            return (ProvisioningCheck(id: .developerTools, state: .missing("No usable developer tools are selected. Request Apple's graphical installer, then Check again.")), nil)
        }

        let clang = await ProvisioningCommandRunner.run(URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["--find", "clang"])
        guard clang.succeeded, let clangPath = clang.stdout.firstNonEmptyLine else {
            return (ProvisioningCheck(id: .developerTools, state: .attention("Selected tools at \(selectedPath) are not usable: \(clang.failureDescription(for: "xcrun --find clang", timeout: ProvisioningConfiguration.commandTimeout))")), nil)
        }

        let sdk = await ProvisioningCommandRunner.run(URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["--sdk", "macosx", "--show-sdk-path"])
        guard sdk.succeeded else {
            return (ProvisioningCheck(id: .developerTools, state: .attention("clang is at \(clangPath), but the macOS SDK check failed: \(sdk.failureDescription(for: "xcrun --show-sdk-path", timeout: ProvisioningConfiguration.commandTimeout))")), nil)
        }

        return (ProvisioningCheck(id: .developerTools, state: .ready("Selected: \(selectedPath); clang: \(clangPath)")), URL(fileURLWithPath: clangPath))
    }

    private nonisolated static func checkHomebrew() async -> (check: ProvisioningCheck, executableURL: URL?) {
        let brew = ProvisioningConfiguration.homebrewURL
        guard FileManager.default.isExecutableFile(atPath: brew.path) else {
            return (ProvisioningCheck(id: .homebrew, state: .missing("Homebrew was not found at /opt/homebrew/bin/brew.")), nil)
        }

        let result = await ProvisioningCommandRunner.run(brew, arguments: ["--version"])
        guard result.succeeded else {
            return (ProvisioningCheck(id: .homebrew, state: .attention("Found \(brew.path), but it did not run as the current user: \(result.failureDescription(for: "brew --version", timeout: ProvisioningConfiguration.commandTimeout))")), brew)
        }
        return (ProvisioningCheck(id: .homebrew, state: .ready("\(result.stdout.firstNonEmptyLine ?? brew.path); \(brew.path) ran as the current user")), brew)
    }
}
