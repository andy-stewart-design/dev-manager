import Foundation

/// A literal, owned launch.
nonisolated struct StructuredInvocation: Sendable {
    let executable: URL
    let arguments: [String]
    let folder: URL
    let environment: [String: String]

    var stdoutCapture: ProvisioningStdoutCapture = .diagnosticTail

    var isValid: Bool {
        executable.isFileURL && folder.isFileURL &&
              executable.path.hasPrefix("/") && folder.path.hasPrefix("/") &&
              !([executable.path, folder.path] + arguments).contains(where: { $0.contains("\0") }) &&
              environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") })
    }

    /// Optionally deliver live chunks without changing final capture.
    func run(timeout: TimeInterval?, target: WorkspaceScope.Directory.Identity? = nil,
             terminalInput: ProvisioningTerminalInput? = nil, onOutput: ProvisioningOutputCallback? = nil) async -> ProvisioningProcessResult {
        guard isValid, timeout.map({ $0.isFinite && $0 > 0 }) ?? true,
              terminalInput == nil || stdoutCapture == .diagnosticTail else {
            return .init(succeeded: false, stdout: "", stderr: "Invalid structured invocation.",
                         terminationStatus: -1, timedOut: false)
        }
        return await ProvisioningCommandRunner.runCancellable(executable, arguments: arguments,
            environment: environment, timeout: timeout, isolatedWorkingDirectory: folder, stdoutCapture: stdoutCapture,
            target: target, terminalInput: terminalInput, onOutput: onOutput)
    }
}

nonisolated struct PreparedScript: Sendable {
    let invocation: StructuredInvocation
    let launchDirectory: URL?
    let outputCommand: String?

    init(invocation: StructuredInvocation, launchDirectory: URL?, outputCommand: String? = nil) {
        self.invocation = invocation
        self.launchDirectory = launchDirectory
        self.outputCommand = outputCommand
    }

    func removeLaunchDirectory() throws {
        guard let launchDirectory else { return }
        do { try FileManager.default.removeItem(at: launchDirectory) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }
}

/// Owns a private lifecycle wrapper for one approved launch. If abandoned
/// before launch, the caller can remove the wrapper through `prepared`.
nonisolated struct PreparedDependencyInstall: Sendable {
    let prepared: PreparedScript
    let target: WorkspaceScope.Directory.Identity

    var terminalInput: ProvisioningTerminalInput? = nil

    func run(timeout: TimeInterval?, onOutput: ProvisioningOutputCallback? = nil) async -> ProvisioningProcessResult {
        let result = await prepared.invocation.run(timeout: timeout, target: target, terminalInput: terminalInput, onOutput: onOutput)
        if !result.cleanupUnconfirmed { try? prepared.removeLaunchDirectory() }
        return result
    }
}
