import Foundation

nonisolated struct ProvisioningGitHubDesktopInstaller {
    static let installArguments = ["install", "--cask", "github"]
    static let installLabel = "brew install --cask github"

    static func install() async -> ProvisioningProcessResult {
        await install(using: ProvisioningConfiguration.homebrewURL)
    }

    static func install(using brewURL: URL) async -> ProvisioningProcessResult {
        await ProvisioningCommandRunner.runInstallProcess(
            executableURL: brewURL,
            arguments: installArguments,
            environment: ProvisioningConfiguration.installEnvironment,
            label: installLabel
        )
    }
}
