import Foundation

nonisolated enum GitHubEnvironmentCredential: String, Equatable, Sendable {
    case ghToken = "GH_TOKEN", githubToken = "GITHUB_TOKEN"
    case ghEnterpriseToken = "GH_ENTERPRISE_TOKEN", githubEnterpriseToken = "GITHUB_ENTERPRISE_TOKEN"

    static func applicable(to host: String) -> [Self] {
        host == "github.com" || host == "github.localhost" || host.hasSuffix(".ghe.com")
            ? [.ghToken, .githubToken] : [.ghEnterpriseToken, .githubEnterpriseToken]
    }
}

nonisolated enum GitHubCredentialSource: Equatable, Sendable {
    case environment(GitHubEnvironmentCredential)
    case stored, keychain, unknown
}

nonisolated enum GitHubAuthFailure: Equatable, Sendable {
    case timeout, network, tls, cleanupUnconfirmed
}

nonisolated enum GitHubAuthUnsupportedReason: Equatable, Sendable {
    case invalidHost, cliVersion, capability
}

nonisolated enum GitHubAuthUnverifiedReason: Equatable, Sendable {
    case processFailure, malformedResponse, ambiguousAccounts, accountError, unknownState
}

nonisolated struct GitHubAuthStatus: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case checking, notSignedIn
        case authenticated(login: String, source: GitHubCredentialSource)
        case invalidCredentials
        case unavailable(reason: GitHubAuthFailure)
        case unsupported(reason: GitHubAuthUnsupportedReason)
        case unverified(reason: GitHubAuthUnverifiedReason)
    }
    let host: String
    let outcome: Outcome
    let environmentCredential: GitHubEnvironmentCredential?
}

nonisolated enum GitHubAuthSummary: Equatable, Sendable {
    case available([GitHubAuthStatus]), unavailable, unsupported, cleanupUnconfirmed
}

nonisolated enum GitHubAuthService {
    typealias Runner = ProvisioningGitHubCLIInspector.Runner

    static func status(
        using context: ProvisioningGitHubCLIContext,
        hostname: String = "github.com",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        run: @escaping Runner = { executable, arguments, environment, timeout in
            await ProvisioningCommandRunner.runCancellable(executable, arguments: arguments, environment: environment, timeout: timeout)
        }
    ) async -> GitHubAuthStatus {
        guard let host = normalizedHost(hostname) else {
            return GitHubAuthStatus(host: "", outcome: .unsupported(reason: .invalidHost), environmentCredential: nil)
        }
        guard let result = await invokeStatus(using: context, host: host, environment: environment, run: run) else {
            return GitHubAuthStatus(host: host, outcome: .unsupported(reason: .cliVersion),
                environmentCredential: environmentCredential(host: host, environment: environment))
        }
        return parse(result, hostname: host, environment: environment)
    }

    static func summary(
        using context: ProvisioningGitHubCLIContext,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        run: @escaping Runner = { executable, arguments, environment, timeout in
            await ProvisioningCommandRunner.runCancellable(executable, arguments: arguments, environment: environment, timeout: timeout)
        }
    ) async -> GitHubAuthSummary {
        guard let result = await invokeStatus(using: context, host: nil, environment: environment, run: run) else {
            return .unsupported
        }
        return parseSummary(result, environment: environment)
    }

    private static func invokeStatus(using context: ProvisioningGitHubCLIContext, host: String?,
                                     environment: [String: String], run: Runner) async -> ProvisioningProcessResult? {
        let url = context.executableURL
        let env = hardenedEnvironment(environment)
        let timeout = ProvisioningConfiguration.commandTimeout
        let cancelled = ProvisioningProcessResult(succeeded: false, stdout: "", stderr: "", terminationStatus: -1, timedOut: false, cancelled: true)
        guard !Task.isCancelled else { return cancelled }

        let versionResult = await run(url, ["--version"], env, timeout)
        if versionResult.cleanupUnconfirmed { return versionResult }
        if Task.isCancelled || versionResult.cancelled { return cancelled }
        guard let version = ProvisioningGitHubCLIInspector.checkedVersion(versionResult) else {
            // Do not interpret version output as authentication status.
            return ProvisioningProcessResult(succeeded: false, stdout: "", stderr: "",
                terminationStatus: versionResult.terminationStatus, timedOut: versionResult.timedOut)
        }

        let capability = versionCapability(version)
        guard capability != .unsupported else { return nil }
        let args = ["auth", "status"] + (host.map { ["--hostname", $0] } ?? []) + ["--json", "hosts"]
        return await run(url, args + (capability == .protectedStatusRequired ? ["--no-refresh"] : []), env, timeout)
    }

    static func parseSummary(_ result: ProvisioningProcessResult, environment: [String: String] = [:]) -> GitHubAuthSummary {
        if result.cleanupUnconfirmed { return .cleanupUnconfirmed }
        guard !result.cancelled, !result.timedOut, !result.stdoutTruncated else { return .unavailable }
        guard result.succeeded, result.terminationStatus == 0 else {
            let diagnostic = result.stderr.lowercased()
            if parseDocument(result.stdout) == nil && (diagnostic.contains("unknown flag") || diagnostic.contains("unknown shorthand flag")) { return .unsupported }
            return .unavailable
        }
        guard let data = result.stdout.data(using: .utf8),
              let document = try? JSONDecoder().decode(SummaryDocument.self, from: data) else { return .unavailable }
        var hosts: [String: SummaryEntries] = [:]
        for (key, entries) in document.hosts {
            guard let host = normalizedHost(key), hosts[host] == nil else { return .unavailable }
            hosts[host] = entries
        }
        return .available(hosts.keys.sorted().map { host in
            switch hosts[host]! {
            case .valid(let entries): return parseHost(entries, host: host, succeeded: true, environment: environment)
            case .malformed: return GitHubAuthStatus(host: host, outcome: .unverified(reason: .malformedResponse), environmentCredential: environmentCredential(host: host, environment: environment))
            }
        })
    }

    private static func hardenedEnvironment(_ environment: [String: String]) -> [String: String] {
        var childEnvironment = environment
        // The runner merges over the inherited environment, requiring empty overrides.
        childEnvironment["GH_DEBUG"] = ""
        childEnvironment["DEBUG"] = ""
        childEnvironment["GH_FORCE_TTY"] = ""
        childEnvironment["GH_PROMPT_DISABLED"] = "1"
        childEnvironment["GH_NO_UPDATE_NOTIFIER"] = "1"
        childEnvironment["NO_COLOR"] = "1"
        return childEnvironment
    }

    private static func parseDocument(_ stdout: String) -> Document? {
        guard let data = stdout.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Document.self, from: data)
    }

    /// Converts untrusted process output into a fixed vocabulary; no diagnostic text escapes.
    static func parse(_ result: ProvisioningProcessResult, hostname: String = "github.com", environment: [String: String] = [:]) -> GitHubAuthStatus {
        guard let host = normalizedHost(hostname) else {
            return GitHubAuthStatus(host: "", outcome: .unsupported(reason: .invalidHost), environmentCredential: nil)
        }
        let credential = environmentCredential(host: host, environment: environment)
        func status(_ outcome: GitHubAuthStatus.Outcome) -> GitHubAuthStatus {
            GitHubAuthStatus(host: host, outcome: outcome, environmentCredential: credential)
        }
        if result.cleanupUnconfirmed { return status(.unavailable(reason: .cleanupUnconfirmed)) }
        if result.timedOut { return status(.unavailable(reason: .timeout)) }
        if result.cancelled { return status(.unverified(reason: .processFailure)) }
        if result.stdoutTruncated { return status(.unverified(reason: .malformedResponse)) }
        guard let document = parseDocument(result.stdout) else {
            let diagnostic = result.stderr.lowercased()
            if diagnostic.contains("unknown flag") || diagnostic.contains("unknown shorthand flag") {
                return status(.unsupported(reason: .capability))
            }
            if let failure = technicalFailure(diagnostic) { return status(failure) }
            return status(.unverified(reason: result.succeeded ? .malformedResponse : .processFailure))
        }
        // Case-insensitive duplicate keys are ambiguous, not multiple independent hosts.
        let matching = document.hosts.filter { $0.key.lowercased() == host }
        guard matching.count <= 1 else { return status(.unverified(reason: .ambiguousAccounts)) }
        guard let entries = matching.first?.value else {
            return status(result.succeeded && document.hosts.isEmpty ? .notSignedIn : .unverified(reason: .processFailure))
        }
        return parseHost(entries, host: host, succeeded: result.succeeded, environment: environment)
    }

    private static func parseHost(_ entries: [Entry], host: String, succeeded: Bool, environment: [String: String]) -> GitHubAuthStatus {
        let credential = environmentCredential(host: host, environment: environment)
        func status(_ outcome: GitHubAuthStatus.Outcome) -> GitHubAuthStatus {
            GitHubAuthStatus(host: host, outcome: outcome, environmentCredential: credential)
        }
        if entries.isEmpty { return status(succeeded ? .notSignedIn : .unverified(reason: .processFailure)) }
        let active = entries.filter(\.active)
        guard active.count == 1 else { return status(.unverified(reason: .ambiguousAccounts)) }
        let entry = active[0]
        guard normalizedHost(entry.host) == host else { return status(.unverified(reason: .malformedResponse)) }
        switch entry.state {
        case "refresh_expired": return status(.invalidCredentials)
        case "error": return status(technicalFailure(entry.error ?? "") ?? .unverified(reason: .accountError))
        case "timeout": return status(.unavailable(reason: .timeout))
        case "success":
            guard succeeded else { return status(.unverified(reason: .processFailure)) }
            guard let login = entry.login, !login.isEmpty, login.utf8.count <= 100,
                  login.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }) else {
                return status(.unverified(reason: .malformedResponse))
            }
            let credentialSource = source(entry.tokenSource)
            if case .environment(let token) = credentialSource {
                guard GitHubEnvironmentCredential.applicable(to: host).contains(token) else { return status(.unverified(reason: .malformedResponse)) }
            }
            return status(.authenticated(login: login, source: credentialSource))
        default: return status(.unverified(reason: .unknownState))
        }
    }

    private enum SummaryEntries: Decodable {
        case valid([Entry]), malformed
        init(from decoder: Decoder) throws {
            if let entries = try? [Entry](from: decoder) { self = .valid(entries) }
            else { self = .malformed }
        }
    }
    private struct SummaryDocument: Decodable {
        let hosts: [String: SummaryEntries]
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DynamicKey.self)
            guard container.allKeys.map(\.stringValue) == ["hosts"] else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unexpected top-level keys"))
            }
            hosts = try container.decode([String: SummaryEntries].self, forKey: DynamicKey(stringValue: "hosts")!)
        }
    }
    private struct Document: Decodable {
        let hosts: [String: [Entry]]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: DynamicKey.self)
            guard container.allKeys.map(\.stringValue) == ["hosts"] else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unexpected top-level keys"))
            }
            hosts = try container.decode([String: [Entry]].self, forKey: DynamicKey(stringValue: "hosts")!)
        }
    }
    private struct DynamicKey: CodingKey {
        let stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        let intValue: Int? = nil
        init?(intValue: Int) { return nil }
    }
    private struct Entry: Decodable {
        let state: String
        let active: Bool
        let host: String
        let login: String?
        let tokenSource: String?
        let error: String?
    }

    private static func source(_ value: String?) -> GitHubCredentialSource {
        switch value {
        case "GH_TOKEN": return .environment(.ghToken)
        case "GITHUB_TOKEN": return .environment(.githubToken)
        case "GH_ENTERPRISE_TOKEN": return .environment(.ghEnterpriseToken)
        case "GITHUB_ENTERPRISE_TOKEN": return .environment(.githubEnterpriseToken)
        case "keyring", "keychain": return .keychain
        case "hosts.yml", "GH_CONFIG_DIR/hosts.yml": return .stored
        default:
            guard let value, value.hasPrefix("/"), value.hasSuffix("/hosts.yml"),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return .unknown }
            return .stored
        }
    }

    private static func technicalFailure(_ text: String) -> GitHubAuthStatus.Outcome? {
        let text = text.lowercased()
        if text.contains("http 401") || text.contains("http: 401") || text.contains("refresh_expired") { return .invalidCredentials }
        if text.contains("x509") || text.contains("tls") || text.contains("certificate") { return .unavailable(reason: .tls) }
        if ["dial tcp", "connect", "refused", "no such host", "network", "i/o timeout"].contains(where: text.contains) {
            return .unavailable(reason: .network)
        }
        return nil
    }

    private static func environmentCredential(host: String, environment: [String: String]) -> GitHubEnvironmentCredential? {
        return GitHubEnvironmentCredential.applicable(to: host).first { !(environment[$0.rawValue] ?? "").isEmpty }
    }

    private static func normalizedHost(_ value: String) -> String? {
        let host = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty, host.utf8.count <= 253, host.unicodeScalars.allSatisfy({ $0.isASCII }) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { return nil }
        return host
    }

    // Only known stable major version 2 is accepted; no prerelease or suffixes.
    enum VersionCapability { case unsupported, legacy, protectedStatusRequired }

    static func versionCapability(_ value: String) -> VersionCapability {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && ($0.count == 1 || $0.first != "0") && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let major = Int(parts[0]), let minor = Int(parts[1]), Int(parts[2]) != nil,
              major == 2, minor >= 81 else { return .unsupported }
        return minor >= 103 ? .protectedStatusRequired : .legacy
    }
}
