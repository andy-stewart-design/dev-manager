import Foundation

/// A literal, finite, owned launch. Not the Custom shell launcher or its readiness handshake.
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

    func run(timeout: TimeInterval) async -> ProvisioningProcessResult {
        guard isValid, timeout.isFinite, timeout > 0 else {
            return .init(succeeded: false, stdout: "", stderr: "Invalid structured invocation.",
                         terminationStatus: -1, timedOut: false)
        }
        return await ProvisioningCommandRunner.runCancellable(executable, arguments: arguments,
            environment: environment, timeout: timeout, isolatedWorkingDirectory: folder, stdoutCapture: stdoutCapture)
    }
}

nonisolated struct PreparedScript: Sendable {
    let invocation: StructuredInvocation
    let launchDirectory: URL?

    func removeLaunchDirectory() throws {
        guard let launchDirectory else { return }
        do { try FileManager.default.removeItem(at: launchDirectory) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }
}
