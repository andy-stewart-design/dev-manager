import AppKit
import Foundation

/// The model takes a snapshot of these capabilities at initialization. Tests can
/// replace just the operations they exercise without constructing live auth.
nonisolated struct ProvisioningModelDependencies: Sendable {
    var inspection = Inspection()
    var installers = Installers()
    var gitHubAuth = GitHubAuth()

    struct Inspection: Sendable {
        var adminEligibility: @Sendable () async -> ProvisioningAdminEligibility = {
            await ProvisioningAdminEligibility.lookup()
        }
        var all: @Sendable () async -> ProvisioningInspection = { await ProvisioningInspector.inspect() }
        var target: @Sendable (ProvisioningCheck.ID) async -> ProvisioningTargetedInspection = {
            await ProvisioningInspector.inspect(target: $0)
        }
    }

    struct Installers: Sendable {
        var requestCommandLineTools: @Sendable (@escaping @Sendable (Int32) -> Void) throws -> Void = { completion in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
            process.arguments = ["--install"]
            process.terminationHandler = { process in completion(process.terminationStatus) }
            try process.run()
        }
        var downloadHomebrew: @Sendable (@escaping @Sendable @MainActor () -> Void) async throws -> URL = {
            try await HomebrewPackageInstaller.downloadPackage(onDownloadReady: $0)
        }
        var openHomebrewPackage: @MainActor @Sendable (URL) -> Bool = { HomebrewPackageInstaller.openPackage($0) }
        var installGitHubCLI: @Sendable () async -> ProvisioningProcessResult = {
            await ProvisioningGitHubCLIInstaller.install()
        }
        var installGitHubDesktop: @Sendable () async -> ProvisioningProcessResult = {
            await ProvisioningGitHubDesktopInstaller.install()
        }
        // Only the live app reads or appends to the user's installation log.
        var existingLogURL: @Sendable () -> URL? = { nil }
        var recordInstallation: @Sendable (String, ProvisioningProcessResult) -> ProvisioningInstallationLog.AppendResult = { _, _ in
            .failed("No installation log configured.")
        }
    }

    /// Injected dependencies don't sign in, inspect credentials, open a browser,
    /// or touch the clipboard unless those actions are explicitly supplied.
    struct GitHubAuth: Sendable {
        var login: @Sendable (ProvisioningGitHubCLIContext, GitHubHostname,
                              @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) async -> GitHubAuthOperationResult = { _, _, _ in
            .init(completion: .failed(.unavailable), warnedAboutPlaintextStorage: false)
        }
        var openURL: @MainActor @Sendable (URL) -> Void = { _ in }
        var copyCode: @MainActor @Sendable (String) -> Void = { _ in }
        var status: @Sendable (ProvisioningGitHubCLIContext, String) async -> GitHubAuthStatus = { _, host in
            .init(host: host, outcome: .unverified(reason: .unknownState), environmentCredential: nil)
        }
        var summary: @Sendable (ProvisioningGitHubCLIContext) async -> GitHubAuthSummary = { _ in .unsupported }
    }

    static let live = Self(
        installers: Installers(
            existingLogURL: { ProvisioningInstallationLog.existingLogURL() },
            recordInstallation: { ProvisioningInstallationLog.append(commandLabel: $0, result: $1) }
        ),
        gitHubAuth: GitHubAuth(
            login: { await GitHubAuthOperation.run(using: $0, hostname: $1, onEvent: $2) },
            openURL: { _ = NSWorkspace.shared.open($0) },
            copyCode: { code in
                NSPasteboard.general.clearContents()
                _ = NSPasteboard.general.setString(code, forType: .string)
            },
            status: { await GitHubAuthService.status(using: $0, hostname: $1) },
            summary: { await GitHubAuthService.summary(using: $0) }
        )
    )
}
