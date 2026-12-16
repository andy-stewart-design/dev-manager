import Foundation
import Testing
@testable import dev_manager

@MainActor
struct GitHubAuthServiceTests {
    private func result(_ stdout: String = "", stderr: String = "", success: Bool = true, timeout: Bool = false) -> ProvisioningProcessResult {
        ProvisioningProcessResult(succeeded: success, stdout: stdout, stderr: stderr, terminationStatus: success ? 0 : 1, timedOut: timeout)
    }

    private func parse(_ json: String, environment: [String: String] = [:]) -> GitHubAuthStatus {
        GitHubAuthService.parse(result(json), environment: environment)
    }

    @Test func cleanupFailureTakesPrecedenceOverTimeoutAndOutput() {
        let result = ProvisioningProcessResult(succeeded: false, stdout: #"{"hosts":{}}"#, stderr: "",
            terminationStatus: -1, timedOut: true, cancelled: true, cleanupUnconfirmed: true)
        #expect(GitHubAuthService.parse(result).outcome == .unavailable(reason: .cleanupUnconfirmed))
        #expect(GitHubAuthService.parseSummary(result) == .cleanupUnconfirmed)
    }

    @Test func actualSchemaAndPrivacy() {
        let json = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"monalisa","tokenSource":"GH_CONFIG_DIR/hosts.yml","token":"secret-token","gitProtocol":"https","scopes":"repo"}]}}"#
        let status = parse(json, environment: ["GH_TOKEN": "secret-value"])
        #expect(status.outcome == .authenticated(login: "monalisa", source: .stored))
        #expect(status.environmentCredential == .ghToken)
        #expect(!String(describing: status).contains("secret"))
        let unknown = json.replacingOccurrences(of: "GH_CONFIG_DIR/hosts.yml", with: "/secret/path")
        #expect(parse(unknown).outcome == .authenticated(login: "monalisa", source: .unknown))
        #expect(!String(describing: parse(unknown)).contains("/secret/path"))
    }

    @Test func managedLoginAllowsUnderscoreWithoutRelaxingDisplaySafety() {
        let json = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"octocat_enterprise"}]}}"#
        #expect(parse(json).outcome == .authenticated(login: "octocat_enterprise", source: .unknown))
        for unsafe in ["name with spaces", "name👀", #"name\u001b"#, String(repeating: "a", count: 101)] {
            #expect(parse(json.replacingOccurrences(of: "octocat_enterprise", with: unsafe)).outcome == .unverified(reason: .malformedResponse))
        }
    }

    @Test func accountsAndEmptyResults() {
        #expect(parse(#"{"hosts":{}}"#).outcome == .notSignedIn)
        #expect(parse(#"{"hosts":{"github.com":[]}}"#).outcome == .notSignedIn)
        let other = #"{"hosts":{"other.example":[{"state":"success","active":true,"host":"other.example","login":"other"}]}}"#
        #expect(parse(other).outcome == .unverified(reason: .processFailure))
        let inactive = #"{"hosts":{"github.com":[{"state":"success","active":false,"host":"github.com","login":"old"},{"state":"error","active":true,"host":"github.com"}]}}"#
        #expect(parse(inactive).outcome == .unverified(reason: .accountError))
        let multiple = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"one"},{"state":"success","active":true,"host":"github.com","login":"two"}]}}"#
        #expect(parse(multiple).outcome == .unverified(reason: .ambiguousAccounts))
        let mismatch = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"other.example","login":"one"}]}}"#
        #expect(parse(mismatch).outcome == .unverified(reason: .malformedResponse))
        #expect(parse("not json").outcome == .unverified(reason: .malformedResponse))
        #expect(GitHubAuthService.parse(result(#"{"hosts":{}}"#, success: false)).outcome == .unverified(reason: .processFailure))
    }

    @Test func unexpectedTopLevelFieldsFailClosed() {
        for json in [#"{"hosts":{},"errors":["secret-marker"]}"#,
                     #"{"hosts":{"github.com":[]},"error":"secret-marker"}"#,
                     #"{"hosts":{},"message":"secret-marker"}"#,
                     #"{"hosts":{},"unknown":true}"#] {
            let status = parse(json)
            #expect(status.outcome == .unverified(reason: .malformedResponse))
            #expect(!String(describing: status).contains("secret-marker"))
        }
    }

    @Test func failuresAreSafe() {
        let expired = #"{"hosts":{"github.com":[{"state":"refresh_expired","active":true,"host":"github.com"}]}}"#
        #expect(parse(expired).outcome == .invalidCredentials)
        #expect(GitHubAuthService.parse(result(stderr: "HTTP 401 secret", success: false)).outcome == .invalidCredentials)
        #expect(GitHubAuthService.parse(result(stderr: "HTTP 403 secret", success: false)).outcome == .unverified(reason: .processFailure))
        #expect(GitHubAuthService.parse(result(stderr: "x509: secret", success: false)).outcome == .unavailable(reason: .tls))
        #expect(GitHubAuthService.parse(result(stderr: "no such host: secret", success: false)).outcome == .unavailable(reason: .network))
        #expect(GitHubAuthService.parse(result(timeout: true)).outcome == .unavailable(reason: .timeout))
        #expect(GitHubAuthService.parse(result(stderr: "unknown flag: --no-refresh secret", success: false)).outcome == .unsupported(reason: .capability))
    }

    @Test func activeAccountDiagnosticsAndPrivacy() {
        let healthy = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"good"},{"state":"error","active":false,"host":"github.com","error":"HTTP 401 secret-marker"}]}}"#
        let healthyStatus = GitHubAuthService.parse(result(healthy, stderr: "HTTP 401 secret-marker"))
        #expect(healthyStatus.outcome == .authenticated(login: "good", source: .unknown))
        #expect(!String(describing: healthyStatus).contains("secret-marker"))
        #expect(GitHubAuthService.parse(result(healthy, stderr: "unknown flag", timeout: true)).outcome == .unavailable(reason: .timeout))
        #expect(GitHubAuthService.parse(result(healthy, stderr: "unknown flag")).outcome == .authenticated(login: "good", source: .unknown))
        let cases: [(String, GitHubAuthStatus.Outcome)] = [
            ("HTTP 401 secret-marker", .invalidCredentials),
            ("x509 certificate secret-marker", .unavailable(reason: .tls)),
            ("dial tcp: connection refused secret-marker", .unavailable(reason: .network)),
            ("generic secret-marker", .unverified(reason: .accountError)),
            ("HTTP 403 secret-marker", .unverified(reason: .accountError))
        ]
        for (message, expected) in cases {
            let json = #"{"hosts":{"github.com":[{"state":"error","active":true,"host":"github.com","error":"MESSAGE"},{"state":"success","active":false,"host":"github.com","login":"other"}]}}"#.replacingOccurrences(of: "MESSAGE", with: message)
            let status = GitHubAuthService.parse(result(json, stderr: "secret-marker"))
            #expect(status.outcome == expected)
            #expect(!String(describing: status).contains("secret-marker"))
        }
    }

    @Test func sourceHostAndPathSafety() {
        let json = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"good","tokenSource":"SOURCE"}]}}"#
        let path = json.replacingOccurrences(of: "SOURCE", with: "/secret-marker/config/hosts.yml")
        let stored = parse(path)
        #expect(stored.outcome == .authenticated(login: "good", source: .stored))
        #expect(!String(describing: stored).contains("secret-marker"))
        let wrongHost = json.replacingOccurrences(of: "SOURCE", with: "GH_ENTERPRISE_TOKEN")
        #expect(parse(wrongHost).outcome == .unverified(reason: .malformedResponse))
    }

    @Test func environmentPrecedence() {
        let env = ["GH_TOKEN": "one", "GITHUB_TOKEN": "two", "GH_ENTERPRISE_TOKEN": "three", "GITHUB_ENTERPRISE_TOKEN": "four", "GH_HOST": "evil.example"]
        let empty = result(#"{"hosts":{}}"#)
        #expect(GitHubAuthService.parse(empty, hostname: " GITHUB.COM ", environment: env).environmentCredential == .ghToken)
        #expect(GitHubAuthService.parse(empty, hostname: "team.ghe.com", environment: env).environmentCredential == .ghToken)
        #expect(GitHubAuthService.parse(empty, hostname: "github.localhost", environment: env).environmentCredential == .ghToken)
        #expect(GitHubAuthService.parse(empty, hostname: "enterprise.example", environment: env).environmentCredential == .ghEnterpriseToken)
        #expect(GitHubAuthService.parse(empty, hostname: "github.com.evil", environment: env).environmentCredential == .ghEnterpriseToken)
        #expect(GitHubAuthService.parse(empty, hostname: "enterprise.example", environment: ["GH_ENTERPRISE_TOKEN": "", "GITHUB_ENTERPRISE_TOKEN": "x"]).environmentCredential == .githubEnterpriseToken)
        #expect(GitHubAuthService.parse(empty, environment: ["GH_TOKEN": "", "GITHUB_TOKEN": "x"]).environmentCredential == .githubToken)
    }

    @Test(arguments: ["2.81.0", "2.101.0", "2.102.9", "2.103.0", "2.110.0"])
    func selectsOneStatusCommandFromFreshVersion(version: String) async {
        let recorder = AuthRecorder()
        let url = URL(fileURLWithPath: "/fake/gh")
        let context = ProvisioningGitHubCLIContext(executableURL: url, version: "2.80.0")
        let status = await GitHubAuthService.status(using: context, hostname: " GITHUB.COM ",
            environment: ["GH_TOKEN": "value", "GH_DEBUG": "api"]) { url, args, env, timeout in
            await recorder.record(url, args, env, timeout)
            return .init(succeeded: true, stdout: args == ["--version"] ? "gh version \(version)" : #"{"hosts":{}}"#,
                stderr: "", terminationStatus: 0, timedOut: false)
        }
        let modern = ["2.103.0", "2.110.0"].contains(version)
        let calls = await recorder.calls
        #expect(status.outcome == .notSignedIn)
        #expect(calls.map(\.arguments) == [["--version"], ["auth", "status", "--hostname", "github.com", "--json", "hosts"] + (modern ? ["--no-refresh"] : [])])
        for call in calls {
            #expect(call.url == url)
            #expect(call.environment["GH_TOKEN"] == "value")
            #expect(call.environment["GH_DEBUG"] == "")
            #expect(call.environment["GH_PROMPT_DISABLED"] == "1")
            #expect(call.timeout == ProvisioningConfiguration.commandTimeout)
        }
    }

    @Test func versionFailuresDoNotRunStatus() async {
        let context = ProvisioningGitHubCLIContext(executableURL: URL(fileURLWithPath: "/fake/gh"), version: "2.101.0")
        let cases: [(ProvisioningProcessResult, GitHubAuthStatus.Outcome)] = [
            (result("gh version 2.80.9"), .unsupported(reason: .cliVersion)),
            (result("gh version 3.0.0"), .unsupported(reason: .cliVersion)),
            (result("gh version 2.103.0-rc1"), .unsupported(reason: .cliVersion)),
            (result("bad"), .unverified(reason: .processFailure)),
            (result("gh version 2.101.0", stderr: "unknown flag", success: false), .unverified(reason: .processFailure)),
            (result(success: false, timeout: true), .unavailable(reason: .timeout)),
            (.init(succeeded: true, stdout: "gh version 2.101.0", stderr: "", terminationStatus: 0, timedOut: false, cancelled: true), .unverified(reason: .processFailure)),
            (.init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false, cleanupUnconfirmed: true), .unavailable(reason: .cleanupUnconfirmed))
        ]
        for (failure, expected) in cases {
            let recorder = AuthRecorder()
            let status = await GitHubAuthService.status(using: context, environment: [:]) { url, args, env, timeout in
                await recorder.record(url, args, env, timeout)
                return failure
            }
            #expect(status.outcome == expected)
            #expect(await recorder.calls.map(\.arguments) == [["--version"]])
        }
    }

    @Test func samePathUpgradeChangesArgumentsWithoutRetryingFailedModernStatus() async {
        let recorder = AuthRecorder()
        let context = ProvisioningGitHubCLIContext(executableURL: URL(fileURLWithPath: "/fake/gh"), version: "2.101.0")
        for version in ["2.101.0", "2.103.0"] {
            let status = await GitHubAuthService.status(using: context, environment: [:]) { url, args, env, timeout in
                await recorder.record(url, args, env, timeout)
                if args == ["--version"] {
                    return .init(succeeded: true, stdout: "gh version \(version)", stderr: "", terminationStatus: 0, timedOut: false)
                }
                let modern = version == "2.103.0"
                return .init(succeeded: !modern, stdout: modern ? "" : #"{"hosts":{}}"#,
                    stderr: modern ? "unknown flag: --no-refresh" : "", terminationStatus: modern ? 1 : 0, timedOut: false)
            }
            #expect(status.outcome == (version == "2.103.0" ? .unsupported(reason: .capability) : .notSignedIn))
        }
        let args = ["auth", "status", "--hostname", "github.com", "--json", "hosts"]
        #expect(await recorder.calls.map(\.arguments) == [["--version"], args, ["--version"], args + ["--no-refresh"]])
    }

    @Test func installedGitHubCLIWithIsolatedConfig() async throws {
        let url = URL(fileURLWithPath: "/opt/homebrew/bin/gh")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let env = ["HOME": home.path, "XDG_CONFIG_HOME": home.path, "GH_CONFIG_DIR": home.path,
                   "GH_HOST": "", "GH_TOKEN": "", "GITHUB_TOKEN": "", "GH_ENTERPRISE_TOKEN": "", "GITHUB_ENTERPRISE_TOKEN": ""]
        let versionResult = await ProvisioningCommandRunner.runCancellable(url, arguments: ["--version"], environment: env,
            timeout: ProvisioningConfiguration.commandTimeout)
        guard ProvisioningGitHubCLIInspector.checkedVersion(versionResult) == "2.101.0" else { return }
        let context = ProvisioningGitHubCLIContext(executableURL: url, version: "2.101.0")
        #expect(await GitHubAuthService.status(using: context, environment: env).outcome == .notSignedIn)
        #expect(await GitHubAuthService.summary(using: context, environment: env) == .available([]))
    }

}

private actor AuthRecorder {
    struct Call: Sendable {
        let url: URL
        let arguments: [String]
        let environment: [String: String]
        let timeout: TimeInterval
    }
    private(set) var calls: [Call] = []
    func record(_ url: URL, _ arguments: [String], _ environment: [String: String], _ timeout: TimeInterval) {
        calls.append(Call(url: url, arguments: arguments, environment: environment, timeout: timeout))
    }
}

@MainActor
struct GitHubAuthSummaryTests {
    private func result(_ stdout: String = "", stderr: String = "", success: Bool = true, timeout: Bool = false) -> ProvisioningProcessResult {
        ProvisioningProcessResult(succeeded: success, stdout: stdout, stderr: stderr, terminationStatus: success ? 0 : 1, timedOut: timeout)
    }

    @Test func multipleHostsAndEnvironment() {
        let json = #"{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"alice","tokenSource":"GH_TOKEN"}],"enterprise.example":[{"state":"success","active":true,"host":"enterprise.example","login":"bob","tokenSource":"GH_ENTERPRISE_TOKEN"}]}}"#
        let summary = GitHubAuthService.parseSummary(result(json), environment: ["GH_TOKEN": "secret-public", "GH_ENTERPRISE_TOKEN": "secret-enterprise"])
        #expect(summary == .available([
            GitHubAuthStatus(host: "enterprise.example", outcome: .authenticated(login: "bob", source: .environment(.ghEnterpriseToken)), environmentCredential: .ghEnterpriseToken),
            GitHubAuthStatus(host: "github.com", outcome: .authenticated(login: "alice", source: .environment(.ghToken)), environmentCredential: .ghToken)
        ]))
        #expect(!String(describing: summary).contains("secret"))
    }

    @Test func independentActiveHostOutcomes() {
        let json = #"{"hosts":{"github.com":[{"state":"success","active":false,"host":"github.com","login":"old"},{"state":"refresh_expired","active":true,"host":"github.com"}],"ready.example":[{"state":"success","active":true,"host":"ready.example","login":"good"}],"offline.example":[{"state":"error","active":true,"host":"offline.example","error":"dial tcp secret-marker"}],"unknown.example":[{"state":"error","active":true,"host":"unknown.example","error":"generic secret-marker"}]}}"#
        guard case .available(let statuses) = GitHubAuthService.parseSummary(result(json)) else { Issue.record("Expected available"); return }
        #expect(statuses.map(\.outcome) == [.invalidCredentials, .unavailable(reason: .network), .authenticated(login: "good", source: .unknown), .unverified(reason: .accountError)])
        #expect(!String(describing: statuses).contains("secret-marker"))
    }

    @Test func ambiguityAndMismatchFailClosed() {
        let json = #"{"hosts":{"a.example":[{"state":"success","active":false,"host":"a.example","login":"old"}],"b.example":[{"state":"success","active":true,"host":"b.example","login":"one"},{"state":"success","active":true,"host":"b.example","login":"two"}],"c.example":[{"state":"success","active":true,"host":"wrong.example","login":"secret-marker"}]}}"#
        guard case .available(let statuses) = GitHubAuthService.parseSummary(result(json)) else { Issue.record("Expected available"); return }
        #expect(statuses.map(\.outcome) == [.unverified(reason: .ambiguousAccounts), .unverified(reason: .ambiguousAccounts), .unverified(reason: .malformedResponse)])
        #expect(!String(describing: statuses).contains("secret-marker"))
        #expect(GitHubAuthService.parseSummary(result(#"{"hosts":{"github.com":[],"GITHUB.COM":[]}}"#)) == .unavailable)
        #expect(GitHubAuthService.parseSummary(result(#"{"hosts":{"bad/host":[]}}"#)) == .unavailable)
        #expect(GitHubAuthService.parseSummary(result(#"{"hosts":{"github.com":{}}}"#)) == .available([.init(host: "github.com", outcome: .unverified(reason: .malformedResponse), environmentCredential: nil)]))
    }

    @Test func malformedHostDoesNotHideOtherHosts() {
        for bad in [#"[42]"#, #"[{"state":"success","host":"b.example","login":"bad"}]"#, #"[{"state":"error","active":true,"host":"b.example","error":{"message":"secret-marker"}}]"#] {
            let json = #"{"hosts":{"a.example":[{"state":"success","active":true,"host":"a.example","login":"alice"}],"b.example":\#(bad),"c.example":[{"state":"success","active":true,"host":"c.example","login":"carol"}]}}"#
            let summary = GitHubAuthService.parseSummary(result(json))
            guard case .available(let statuses) = summary else { Issue.record("Expected available"); continue }
            #expect(statuses.map(\.outcome) == [.authenticated(login: "alice", source: .unknown), .unverified(reason: .malformedResponse), .authenticated(login: "carol", source: .unknown)])
            #expect(GitHubAuthSummaryPresentation.hostLabel("a.example", status: statuses.first, summary: summary) == "a.example +1")
            #expect(!String(describing: summary).contains("secret-marker"))
        }
    }

    @Test func completeQueryRequired() {
        let empty = #"{"hosts":{}}"#
        #expect(GitHubAuthService.parseSummary(result(empty)) == .available([]))
        #expect(GitHubAuthService.parseSummary(result(empty, success: false)) == .unavailable)
        #expect(GitHubAuthService.parseSummary(result(empty, timeout: true)) == .unavailable)
        let complete = empty + String(repeating: " ", count: 12_000 - empty.utf8.count)
        #expect(GitHubAuthService.parseSummary(result(complete)) == .available([]))
        let truncated = ProvisioningProcessResult(succeeded: true, stdout: complete, stderr: "", terminationStatus: 0, timedOut: false, stdoutTruncated: true)
        #expect(GitHubAuthService.parseSummary(truncated) == .unavailable)
        #expect(GitHubAuthService.parse(truncated).outcome == .unverified(reason: .malformedResponse))
        #expect(GitHubAuthService.parseSummary(result("bad")) == .unavailable)
        #expect(GitHubAuthService.parseSummary(result(#"{"hosts":{},"message":"secret"}"#)) == .unavailable)
        #expect(GitHubAuthService.parseSummary(result(stderr: "unknown flag: --json", success: false)) == .unsupported)
        #expect(GitHubAuthService.parseSummary(result(empty, stderr: "unknown flag", success: false)) == .unavailable)
    }

    @Test(arguments: ["2.80.0", "2.101.0", "2.103.0"])
    func summaryUsesFreshVersion(version: String) async {
        let recorder = AuthRecorder()
        let context = ProvisioningGitHubCLIContext(executableURL: URL(fileURLWithPath: "/fake/gh"), version: "2.103.0")
        let summary = await GitHubAuthService.summary(using: context, environment: ["GH_CONFIG_DIR": "/config"]) { url, args, env, timeout in
            await recorder.record(url, args, env, timeout)
            return .init(succeeded: true, stdout: args == ["--version"] ? "gh version \(version)" : #"{"hosts":{}}"#,
                stderr: "", terminationStatus: 0, timedOut: false)
        }
        let calls = await recorder.calls
        var expected = [["--version"]]
        if version != "2.80.0" {
            expected.append(["auth", "status", "--json", "hosts"] + (version == "2.103.0" ? ["--no-refresh"] : []))
        }
        #expect(summary == (version == "2.80.0" ? .unsupported : .available([])))
        #expect(calls.map(\.arguments) == expected)
        #expect(calls.allSatisfy { $0.environment["GH_CONFIG_DIR"] == "/config" && $0.environment["GH_NO_UPDATE_NOTIFIER"] == "1" })
    }
}
