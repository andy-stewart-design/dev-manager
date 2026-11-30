import Testing
@testable import dev_manager

@MainActor
@Suite("GitHub group presentation")
struct GitHubGroupPresentationTests {
    private func status(_ outcome: GitHubAuthStatus.Outcome, host: String = "github.com") -> GitHubAuthStatus {
        .init(host: host, outcome: outcome, environmentCredential: nil)
    }

    @Test func aggregateStates() {
        let ready = ProvisioningCheck.State.ready("ready")
        let signedIn = status(.authenticated(login: "example", source: .stored))
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: signedIn) == .ready)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.notSignedIn)) == .setup)
        #expect(GitHubGroupPresentation.derive(cli: .missing("missing"), hasContext: true, auth: signedIn) == .setup)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: false, auth: signedIn) == .setup)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.authenticated(login: "x", source: .stored), host: "other")) == .setup)
        #expect(GitHubGroupPresentation.derive(cli: .checking, hasContext: true, auth: signedIn) == .checking)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.checking)) == .checking)
        #expect(GitHubGroupPresentation.derive(cli: .attention("broken"), hasContext: false, auth: nil) == .attention)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.invalidCredentials)) == .attention)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.unavailable(reason: .network))) == .attention)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.unsupported(reason: .capability))) == .attention)
        #expect(GitHubGroupPresentation.derive(cli: ready, hasContext: true, auth: status(.unverified(reason: .unknownState))) == .unverified)
    }
    @Test func additionalHostsAreDistinctAndVerified() {
        let auth: GitHubAuthStatus.Outcome = .authenticated(login: "alice", source: .keychain)
        let summary = GitHubAuthSummary.available([status(auth), status(auth, host: "GITHUB.COM"),
            status(auth, host: "enterprise.example"), status(auth, host: "ENTERPRISE.EXAMPLE"),
            status(.invalidCredentials, host: "bad.example"), status(.unverified(reason: .unknownState), host: "unknown.example")])
        #expect(GitHubAuthSummaryPresentation.hostLabel("github.com", summary: summary) == "github.com +1")
        #expect(GitHubAuthSummaryPresentation.hostLabel("github.com", summary: .unavailable) == "github.com")
    }

    @Test func additionalHostDetailIsSafeAndIncludesWarnings() {
        let selected = status(.authenticated(login: "alice", source: .keychain))
        let other = GitHubAuthStatus(host: "enterprise.example", outcome: .authenticated(login: "bob", source: .environment(.ghEnterpriseToken)), environmentCredential: .ghEnterpriseToken)
        let detail = GitHubAuthSummaryPresentation.detail(status: selected, host: "github.com", available: true, summary: .available([other]), plaintext: ["enterprise.example"], nonExpiring: ["github.com"])
        #expect(detail.contains("alice") && detail.contains("bob") && detail.contains("enterprise.example"))
        #expect(detail.contains("GH_ENTERPRISE_TOKEN") && detail.contains("plaintext") && detail.contains("non-expiring"))
        #expect(!detail.contains("Keychain") && !detail.contains("Credential source"))
        #expect(GitHubAuthSummaryPresentation.detail(status: selected, host: "github.com", available: true, summary: .unavailable, plaintext: [], nonExpiring: []).contains("could not be verified"))
    }
}
