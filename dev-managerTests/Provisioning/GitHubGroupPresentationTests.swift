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
        #expect(GitHubAuthSummaryPresentation.hostLabel("github.com", status: status(auth), summary: summary) == "github.com +1")
        #expect(GitHubAuthSummaryPresentation.hostLabel("github.com", status: status(.notSignedIn), summary: .unavailable) == "github.com")
    }

    @Test func enterpriseLoginAloneCompletesSetup() {
        let signedIn = status(.authenticated(login: "alice", source: .keychain), host: "git.example.com")
        let summary = GitHubAuthSummary.available([signedIn, status(.invalidCredentials, host: "old.example.com")])
        for selected in [status(.notSignedIn), status(.unverified(reason: .processFailure)), status(.invalidCredentials)] {
            let group = GitHubGroupPresentation.derive(cli: .ready("gh"), hasContext: true, auth: selected, summary: summary)
            #expect(group == .ready)
            #expect(group.authenticationLabel == "Authenticated")
            #expect(GitHubAuthSummaryPresentation.hostLabel("github.com", status: selected, summary: summary) == "git.example.com")
        }
    }

    @Test func countsOnlySignedInHostsWhenSelectedHostIsSignedOut() {
        let auth: GitHubAuthStatus.Outcome = .authenticated(login: "alice", source: .stored)
        let summary = GitHubAuthSummary.available([status(auth, host: "z.example"), status(auth, host: "a.example")])
        let selected = status(.notSignedIn, host: "other.example")
        #expect(GitHubAuthSummaryPresentation.hostLabel(selected.host, status: selected, summary: summary) == "a.example +1")
        #expect(GitHubGroupPresentation.derive(cli: .ready("gh"), hasContext: true, auth: selected,
                                              host: selected.host, summary: summary) == .ready)
    }

    @Test func summaryMustVerifyAnotherHost() {
        let selected = status(.notSignedIn)
        let duplicate = status(.authenticated(login: "alice", source: .stored), host: "GITHUB.COM")
        let invalid = status(.invalidCredentials, host: "git.example.com")
        func group(_ summary: GitHubAuthSummary?, checking: Bool = false) -> GitHubGroupPresentation {
            .derive(cli: .ready("gh"), hasContext: true, auth: selected, summary: summary, checkingSummary: checking)
        }
        #expect(group(nil, checking: true) == .checking)
        #expect(group(.available([])) == .setup)
        #expect(group(.available([duplicate, invalid])) == .setup)
        #expect(group(.unavailable) == .unverified)
        #expect(group(.unsupported) == .unverified)
    }

    @Test func additionalLoginDoesNotOverrideCLIOrCleanupProblems() {
        let summary = GitHubAuthSummary.available([status(.authenticated(login: "alice", source: .stored), host: "git.example.com")])
        let selected = status(.notSignedIn)
        #expect(GitHubGroupPresentation.derive(cli: .missing("gh"), hasContext: false, auth: selected, summary: summary) == .setup)
        #expect(GitHubGroupPresentation.derive(cli: .ready("gh"), hasContext: false, auth: selected, summary: summary) == .setup)
        #expect(GitHubGroupPresentation.derive(cli: .ready("gh"), hasContext: true, auth: selected,
                                              summary: summary, cleanupUnconfirmed: true) == .attention)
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
