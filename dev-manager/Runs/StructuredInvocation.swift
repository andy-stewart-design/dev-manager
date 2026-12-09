import Foundation

/// A literal, finite, owned launch. Not the Custom shell launcher or its readiness handshake.
nonisolated struct StructuredInvocation: Sendable {
    let executable: URL
    let arguments: [String]
    let folder: URL
    let environment: [String: String]

    var stdoutCapture: ProvisioningStdoutCapture = .diagnosticTail

    func run(timeout: TimeInterval) async -> ProvisioningProcessResult {
        guard executable.isFileURL, folder.isFileURL,
              executable.path.hasPrefix("/"), folder.path.hasPrefix("/"),
              !([executable.path, folder.path] + arguments).contains(where: { $0.contains("\0") }),
              environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") }),
              timeout.isFinite, timeout > 0 else {
            return .init(succeeded: false, stdout: "", stderr: "Invalid structured invocation.",
                         terminationStatus: -1, timedOut: false)
        }
        return await ProvisioningCommandRunner.runCancellable(executable, arguments: arguments,
            environment: environment, timeout: timeout, isolatedWorkingDirectory: folder, stdoutCapture: stdoutCapture)
    }
}
