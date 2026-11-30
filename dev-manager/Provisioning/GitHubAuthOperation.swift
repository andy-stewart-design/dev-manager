import Foundation

nonisolated struct GitHubAuthOperationResult: Equatable, Sendable {
    enum Completion: Equatable, Sendable { case exited(Int32), cancelled, cleanupUnconfirmed, failed(GitHubLoginFailure) }
    let completion: Completion
    let warnedAboutPlaintextStorage: Bool
    let warnedAboutNonExpiringToken: Bool

    init(completion: Completion, warnedAboutPlaintextStorage: Bool, warnedAboutNonExpiringToken: Bool = false) {
        self.completion = completion
        self.warnedAboutPlaintextStorage = warnedAboutPlaintextStorage
        self.warnedAboutNonExpiringToken = warnedAboutNonExpiringToken
    }
}

nonisolated enum GitHubAuthOperation {
    typealias Runner = @Sendable (URL, [String], [String: String], TimeInterval, Int,
                                   @escaping @Sendable (ProvisioningOwnedProcess.Stream, Data) -> Bool) async -> ProvisioningOwnedProcess.Outcome

    static func run(using context: ProvisioningGitHubCLIContext, hostname: GitHubHostname,
                    onEvent: @escaping @Sendable (GitHubDeviceFlowEvent) -> Void,
                    environment: [String: String] = ProcessInfo.processInfo.environment,
                    helpRun: @escaping ProvisioningGitHubCLIInspector.Runner = { url, args, env, timeout in
                        await ProvisioningCommandRunner.runCancellable(url, arguments: args, environment: env, timeout: timeout)
                    },
                    run: @escaping Runner = { url, args, env, timeout, limit, output in
                        await ProvisioningOwnedProcess.run(executableURL: url, arguments: args, environment: env,
                            timeout: timeout, maximumOutputBytes: limit, onOutput: output)
                    }) async -> GitHubAuthOperationResult {
        func failure(_ failure: GitHubLoginFailure) -> GitHubAuthOperationResult {
            .init(completion: .failed(failure), warnedAboutPlaintextStorage: false)
        }
        if Task.isCancelled { return .init(completion: .cancelled, warnedAboutPlaintextStorage: false) }
        guard GitHubAuthService.versionCapability(context.version) != .unsupported else { return failure(.unsupportedCLI) }
        let host = hostname.value
        let names = GitHubEnvironmentCredential.applicable(to: host)
        // Check both the supplied snapshot and current inherited environment before spawning.
        guard !names.contains(where: { !(environment[$0.rawValue] ?? "").isEmpty || !(ProcessInfo.processInfo.environment[$0.rawValue] ?? "").isEmpty }) else {
            return failure(.unavailable)
        }
        var env = environment
        for (key, value) in ["GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_DEBUG": "", "DEBUG": "", "GH_FORCE_TTY": "", "NO_COLOR": "1", "CLICOLOR": "0", "CLICOLOR_FORCE": "0", "GH_BROWSER": "/usr/bin/true", "BROWSER": "/usr/bin/true"] { env[key] = value }
        let help = await helpRun(context.executableURL, ["auth", "login", "--help"], env, ProvisioningConfiguration.commandTimeout)
        if help.cleanupUnconfirmed { return .init(completion: .cleanupUnconfirmed, warnedAboutPlaintextStorage: false) }
        if Task.isCancelled { return .init(completion: .cancelled, warnedAboutPlaintextStorage: false) }
        if help.timedOut { return failure(.capabilityCheckTimedOut) }
        guard help.succeeded, help.terminationStatus == 0 else { return failure(.capabilityCheckFailed) }
        guard !help.stdoutTruncated, !help.stderrTruncated else { return failure(.unrecognizedCapabilities) }
        guard hasRequiredLoginFlags(help.stdout + "\n" + help.stderr) else { return failure(.unrecognizedCapabilities) }
        let state = GitHubAuthParserState(hostname: hostname, onEvent: onEvent)
        let outcome = await run(context.executableURL,
            ["auth", "login", "--hostname", host, "--git-protocol", "https", "--web", "--clipboard=true"], env, 900, 65536) { stream, data in
                state.consume(data, stream: stream == .stdout ? .stdout : .stderr)
            }
        if case .exited = outcome { state.finish() }
        let (parserFailure, warned, nonExpiring) = state.snapshot()
        let completion: GitHubAuthOperationResult.Completion
        switch outcome {
        case .cancelled: completion = .cancelled
        case .deadlineExceeded: completion = .failed(.deadlineExceeded)
        case .outputLimitExceeded: completion = .failed(.outputLimitExceeded)
        case .consumerStopped: completion = .failed(parserFailure ?? .unsupportedOutput)
        case .cleanupFailed: completion = .cleanupUnconfirmed
        case .launchFailed: completion = .failed(.unavailable)
        case .exited(let status):
            if let parserFailure { completion = .failed(parserFailure) }
            else { completion = .exited(status) }
        }
        return .init(completion: completion, warnedAboutPlaintextStorage: warned, warnedAboutNonExpiringToken: nonExpiring)
    }

    private static func hasRequiredLoginFlags(_ help: String) -> Bool {
        var flags = Set<String>()
        for line in help.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("-") else { continue }
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace })
            for token in tokens {
                guard token.hasPrefix("-") else { break }
                var option = String(token)
                let hasAlias = option.hasSuffix(",")
                if hasAlias { option.removeLast() }
                for name in ["--clipboard", "--web"] {
                    if option == name + "[=true|false]" || option == name + "[=true]" { option = name }
                }
                flags.insert(option)
                if !hasAlias { break }
            }
        }
        return Set(["--hostname", "--web", "--git-protocol", "--clipboard"]).isSubset(of: flags)
    }
}

// The process collector serializes callbacks, but finish and snapshot also synchronize
// with them so injected runners cannot race parser state.
nonisolated private final class GitHubAuthParserState: @unchecked Sendable {
    private let lock = NSLock()
    private var parser: GitHubDeviceFlowParser
    private let onEvent: @Sendable (GitHubDeviceFlowEvent) -> Void
    private var failure: GitHubLoginFailure?
    private var warned = false
    private var nonExpiring = false
    init(hostname: GitHubHostname, onEvent: @escaping @Sendable (GitHubDeviceFlowEvent) -> Void) {
        parser = GitHubDeviceFlowParser(hostname: hostname); self.onEvent = onEvent
    }
    func consume(_ data: Data, stream: GitHubDeviceFlowStream) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard failure == nil else { return false }
        do { emit(try parser.consume(data, stream: stream, onWarning: recordWarning)); return true }
        catch { failure = (error as? GitHubLoginFailure) ?? .unsupportedOutput; return false }
    }
    func finish() {
        lock.lock(); defer { lock.unlock() }
        guard failure == nil else { return }
        do { emit(try parser.finish(onWarning: recordWarning)) }
        catch { failure = (error as? GitHubLoginFailure) ?? .unsupportedOutput }
    }
    private func recordWarning(_ event: GitHubDeviceFlowEvent) {
        if event == .plaintextStorageWarning { warned = true }
        if event == .nonExpiringTokenWarning { nonExpiring = true }
        onEvent(event)
    }
    private func emit(_ events: [GitHubDeviceFlowEvent]) {
        for event in events { onEvent(event) }
    }
    func snapshot() -> (GitHubLoginFailure?, Bool, Bool) {
        lock.lock(); defer { lock.unlock() }; return (failure, warned, nonExpiring)
    }
}
