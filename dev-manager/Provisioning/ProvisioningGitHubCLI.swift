import Foundation

nonisolated struct ProvisioningGitHubCLIContext: Equatable, Sendable {
    let executableURL: URL
    let version: String

    init(executableURL: URL, version: String) {
        self.executableURL = executableURL
        self.version = version
    }
}

nonisolated enum ProvisioningGitHubCLIInspector {
    typealias Runner = @Sendable (URL, [String], [String: String], TimeInterval) async -> ProvisioningProcessResult
    typealias FileExists = @Sendable (String) -> Bool
    typealias IsExecutable = @Sendable (String) -> Bool

    private static let maximumInheritedPATHEntries = 32
    static let maximumExecutableCandidates = 8

    static func candidateURLs(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> [URL] {
        let standard = [
            URL(fileURLWithPath: "/opt/homebrew/bin/gh"),
            URL(fileURLWithPath: "/usr/local/bin/gh"),
            homeDirectory.appendingPathComponent(".local/bin/gh")
        ]
        let pathCandidates = (environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .prefix(maximumInheritedPATHEntries)
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("gh") }
        var result = [URL]()
        for candidate in standard + pathCandidates where !result.contains(candidate) {
            result.append(candidate)
            if result.count == maximumExecutableCandidates { break }
        }
        return result
    }

    static func inspect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        fileExists: @escaping FileExists = { FileManager.default.fileExists(atPath: $0) },
        isExecutable: @escaping IsExecutable = { FileManager.default.isExecutableFile(atPath: $0) },
        run: @escaping Runner = { executable, arguments, environment, timeout in
            await ProvisioningCommandRunner.runCancellable(executable, arguments: arguments, environment: environment, timeout: timeout)
        }
    ) async -> (check: ProvisioningCheck, context: ProvisioningGitHubCLIContext?, cleanupUnconfirmed: Bool) {
        let candidates = candidateURLs(environment: environment, homeDirectory: homeDirectory)
        var foundNonExecutable: URL?
        var executableFailure: (URL, String)?

        var diagnosticFallback: (ProvisioningCheck, ProvisioningGitHubCLIContext, Bool)?
        let interrupted = ProvisioningCheck(id: .githubCLI, state: .attention("GitHub CLI discovery was interrupted."))

        for candidate in candidates {
            if Task.isCancelled { return (interrupted, nil, false) }
            guard fileExists(candidate.path) else { continue }
            guard isExecutable(candidate.path) else {
                foundNonExecutable = foundNonExecutable ?? candidate
                continue
            }
            let result = await run(candidate, ["--version"], [:], ProvisioningConfiguration.commandTimeout)
            if result.cleanupUnconfirmed {
                return (ProvisioningCheck(id: .githubCLI, state: .attention("GitHub CLI subprocess cleanup could not be confirmed.")), nil, true)
            }
            if Task.isCancelled || result.cancelled { return (interrupted, nil, false) }
            guard let version = checkedVersion(result) else {
                executableFailure = executableFailure ?? (candidate, result.failureDescription(for: "gh --version", timeout: ProvisioningConfiguration.commandTimeout))
                continue
            }
            let context = ProvisioningGitHubCLIContext(executableURL: candidate, version: version)
            let check = ProvisioningCheck(id: .githubCLI, state: .ready("gh version \(version) at \(candidate.path)"))
            if GitHubAuthService.versionCapability(version) != .unsupported { return (check, context, false) }
            diagnosticFallback = diagnosticFallback ?? (check, context, false)
        }

        if let diagnosticFallback { return diagnosticFallback }
        if let executableFailure {
            return (
                ProvisioningCheck(id: .githubCLI, state: .attention("Found \(executableFailure.0.path), but its bounded gh --version check was not usable: \(executableFailure.1)")),
                nil, false
            )
        }
        if let foundNonExecutable {
            return (
                ProvisioningCheck(id: .githubCLI, state: .attention("A GitHub CLI file exists at \(foundNonExecutable.path), but it is not executable. No file was overwritten.")),
                nil, false
            )
        }
        return (
            ProvisioningCheck(id: .githubCLI, state: .missing("GitHub CLI was not found in the bounded GUI PATH or standard locations.")),
            nil, false
        )
    }

    static func checkedVersion(_ result: ProvisioningProcessResult) -> String? {
        guard result.succeeded, result.terminationStatus == 0, !result.timedOut,
              !result.stdoutTruncated, !result.stderrTruncated else { return nil }
        // Accept the version on either stream, not competing versions or diagnostics.
        let output: String
        if result.stderr.isEmpty { output = result.stdout }
        else if result.stdout.isEmpty { output = result.stderr }
        else { return nil }
        guard let version = parseVersion(from: output) else { return nil }
        let lines = output.split(whereSeparator: \.isNewline)
        guard lines.count == 1 || (lines.count == 2 &&
            (lines[1] == "https://github.com/cli/cli/releases/tag/v\(version)" ||
             lines[1] == "https://github.com/cli/cli/releases/latest")) else { return nil }
        return version
    }

    static func parseVersion(from output: String) -> String? {
        guard let line = output.firstNonEmptyLine else { return nil }
        let pieces = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard pieces.count >= 3, pieces[0].lowercased() == "gh", pieces[1].lowercased() == "version" else { return nil }
        let token = pieces[2].trimmingCharacters(in: CharacterSet(charactersIn: "(),"))
        guard token == pieces[2], normalizedVersion(token) != nil else { return nil }
        return token
    }

    private static func normalizedVersion(_ version: String) -> String? {
        let value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutPrefix = value.hasPrefix("v") ? String(value.dropFirst()) : value
        guard !withoutPrefix.isEmpty else { return nil }

        let plusParts = withoutPrefix.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard plusParts.count <= 2, let main = plusParts.first, !main.isEmpty else { return nil }
        let mainParts = main.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let base = mainParts.first, !base.isEmpty else { return nil }
        let numbers = base.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3,
              numbers.allSatisfy({ validNumericVersionComponent(String($0)) }) else { return nil }

        if mainParts.count == 2 {
            let identifiers = mainParts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !identifiers.isEmpty,
                  identifiers.allSatisfy({ validVersionIdentifier(String($0), disallowLeadingZeroNumeric: true) }) else { return nil }
        }
        if plusParts.count == 2 {
            let identifiers = plusParts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !identifiers.isEmpty,
                  identifiers.allSatisfy({ validVersionIdentifier(String($0), disallowLeadingZeroNumeric: false) }) else { return nil }
        }
        return withoutPrefix
    }

    private static func validNumericVersionComponent(_ component: String) -> Bool {
        let scalars = Array(component.unicodeScalars)
        guard !scalars.isEmpty,
              scalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else { return false }
        return scalars.count == 1 || scalars[0].value != 48
    }

    private static func validVersionIdentifier(_ identifier: String, disallowLeadingZeroNumeric: Bool) -> Bool {
        let scalars = Array(identifier.unicodeScalars)
        guard !scalars.isEmpty,
              scalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  ($0.value >= 65 && $0.value <= 90) ||
                  ($0.value >= 97 && $0.value <= 122) ||
                  $0.value == 45
              }) else { return false }
        if disallowLeadingZeroNumeric,
           scalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
           scalars.count > 1,
           scalars[0].value == 48 {
            return false
        }
        return true
    }
}
