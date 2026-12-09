import Foundation

nonisolated enum ProvisioningConfiguration {
    nonisolated static let commandTimeout: TimeInterval = 8
    nonisolated static let installTimeout: TimeInterval = 15 * 60
    // Cleanup is deliberately finite and shared by read-only checks and installers.
    // The value applies separately to the TERM and KILL phases; output-drain
    // cancellation has its own final grace after those two phases.
    nonisolated static let processCleanupGrace: TimeInterval = 2
    nonisolated static let processDrainCancellationGrace: TimeInterval = 0.25
    nonisolated static let homebrewReleaseAPIURL = "https://api.github.com/repos/Homebrew/brew/releases/latest"
    nonisolated static let homebrewPackageName = "Homebrew.pkg"
    nonisolated static let officialHomebrewReleasePrefix = "https://github.com/Homebrew/brew/releases/download/"

    nonisolated static let homebrewURL = URL(fileURLWithPath: "/opt/homebrew/bin/brew")

    nonisolated static var guiSafePATH: String {
        let inherited = ProcessInfo.processInfo.environment["PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return inherited?.isEmpty == false ? inherited! : "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    }

    nonisolated static var installEnvironment: [String: String] {
        [
            "PATH": guiSafePATH,
            "HOMEBREW_NO_AUTO_UPDATE": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1",
            "HOMEBREW_NO_ENV_HINTS": "1",
            "NONINTERACTIVE": "1"
        ]
    }
}
