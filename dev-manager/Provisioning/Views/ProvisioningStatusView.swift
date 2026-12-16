import SwiftUI

enum GitHubAuthSummaryPresentation {
    static func otherHosts(_ summary: GitHubAuthSummary?, selectedHost: String) -> [GitHubAuthStatus] {
        guard case let .available(statuses) = summary else { return [] }
        let selected = (try? GitHubHostname(selectedHost))?.value ?? selectedHost.lowercased()
        var seen: Set<String> = [selected]
        return statuses.sorted { $0.host.lowercased() < $1.host.lowercased() }.filter { status in
            guard let host = try? GitHubHostname(status.host) else { return false }
            return seen.insert(host.value).inserted
        }
    }

    // The direct check is authoritative for the selected host. Only count other hosts
    // from the summary, and prefer the selected host for display if it is signed in.
    static func authenticatedHosts(_ host: String, status: GitHubAuthStatus?, summary: GitHubAuthSummary?) -> [String] {
        var hosts: [String] = []
        if status?.host == host, case .authenticated = status?.outcome { hosts.append(host) }
        for other in otherHosts(summary, selectedHost: host) {
            if case .authenticated = other.outcome { hosts.append(other.host) }
        }
        return hosts
    }

    static func hostLabel(_ host: String, status: GitHubAuthStatus?, summary: GitHubAuthSummary?) -> String {
        let hosts = authenticatedHosts(host, status: status, summary: summary)
        guard let first = hosts.first else { return host }
        return hosts.count == 1 ? first : "\(first) +\(hosts.count - 1)"
    }

    static func detail(status: GitHubAuthStatus?, host: String, available: Bool, summary: GitHubAuthSummary?, plaintext: Set<String>, nonExpiring: Set<String>, checkingSummary: Bool = false) -> String {
        func block(_ status: GitHubAuthStatus?, _ host: String) -> String {
            var text = "Host: \(host)\nStatus: "
            if !available { text += "Install GitHub CLI to check authentication." }
            else if let status {
                switch status.outcome {
                case .checking: text += "Checking authentication status."
                case .notSignedIn: text += "Not signed in."
                case let .authenticated(login, source):
                    text += "Signed in as \(login)."
                    if case let .environment(name) = source { text += "\nApp environment: \(name.rawValue)." }
                case .invalidCredentials: text += "Credentials could not be verified."
                case .unavailable: text += "Authentication check unavailable."
                case .unsupported: text += "Authentication check unsupported."
                case .unverified: text += "Authentication status is unverified."
                }
                if let name = status.environmentCredential { text += "\nEnvironment credential present: \(name.rawValue)." }
            } else { text += "Authentication status has not been checked." }
            if plaintext.contains(host.lowercased()) { text += "\nThe CLI reported plaintext credential storage for this host." }
            if nonExpiring.contains(host.lowercased()) { text += "\nGitHub CLI reported non-expiring token use or fallback for this host." }
            return text
        }
        var blocks = [block(status, host)]
        blocks += otherHosts(summary, selectedHost: host).map { block($0, $0.host) }
        if available {
            switch summary {
            case nil: blocks.append(checkingSummary ? "Checking additional logins…" : "Additional logins have not been checked.")
            case .unavailable?, .unsupported?: blocks.append("Additional logins could not be verified.")
            case .cleanupUnconfirmed?: blocks.append(GitHubLoginCoordinator.cleanupMessage)
            case .available?: break
            }
        }
        return blocks.joined(separator: "\n\n")
    }
}

enum GitHubGroupPresentation: Equatable {
    case ready, checking, setup, unverified, attention

    static func derive(cli: ProvisioningCheck.State, hasContext: Bool, auth: GitHubAuthStatus?, host: String = "github.com",
                       summary: GitHubAuthSummary? = nil, checkingSummary: Bool = false, cleanupUnconfirmed: Bool = false) -> Self {
        if case .attention = cli { return .attention }
        if case .checking = cli { return .checking }
        guard cli.isReady, hasContext else { return .setup }
        if cleanupUnconfirmed || summary == .cleanupUnconfirmed || auth?.outcome == .unavailable(reason: .cleanupUnconfirmed) {
            return .attention
        }
        if !GitHubAuthSummaryPresentation.authenticatedHosts(host, status: auth, summary: summary).isEmpty { return .ready }
        if checkingSummary { return .checking }
        guard let auth, auth.host == host else { return .setup }
        switch auth.outcome {
        case .authenticated: return .ready
        case .checking: return .checking
        case .notSignedIn: return summary == .unavailable || summary == .unsupported ? .unverified : .setup
        case .unverified: return .unverified
        case .invalidCredentials, .unavailable, .unsupported: return .attention
        }
    }

    var icon: String {
        switch self {
        case .ready: return "checkmark.circle.fill"
        case .checking: return "ellipsis.circle"
        case .setup: return "circle.dashed"
        case .unverified: return "questionmark.circle"
        case .attention: return "exclamationmark.triangle.fill"
        }
    }
    var color: Color {
        switch self {
        case .ready: return .green
        case .attention: return .orange
        default: return .secondary
        }
    }
    var authenticationLabel: String {
        switch self {
        case .ready: return "Authenticated"
        case .checking: return "Checking authentication"
        case .setup: return "Not signed in"
        case .unverified: return "Authentication unverified"
        case .attention: return "Authentication needs attention"
        }
    }
    var label: String {
        switch self {
        case .ready: return "GitHub ready"
        case .checking: return "Checking GitHub"
        case .setup, .unverified: return "GitHub needs setup"
        case .attention: return "GitHub needs attention"
        }
    }
}

struct ProvisioningStatusView: View {
    fileprivate enum Layout {
        static let rowMinimumHeight: CGFloat = 32
        static let rowVerticalPadding: CGFloat = 10
        static let groupHeadingBottomPadding: CGFloat = 0
        static let actionColumnMinimumWidth: CGFloat = 116
        static let childIndent: CGFloat = 26
        static let statusIconWidth: CGFloat = 18
        static let itemSpacing: CGFloat = 10

        static var childDividerLeadingInset: CGFloat {
            childIndent + statusIconWidth + itemSpacing
        }
    }

    @ObservedObject var model: ProvisioningModel
    let onRequestConsent: (ProvisioningCheck.ID) -> Void
    let onProjectToolsRechecked: () -> Void

    init(model: ProvisioningModel, onRequestConsent: @escaping (ProvisioningCheck.ID) -> Void = { _ in },
         onProjectToolsRechecked: @escaping () -> Void = {}) {
        self.onProjectToolsRechecked = onProjectToolsRechecked
        self.model = model
        self.onRequestConsent = onRequestConsent
    }

    var unavailableProjectToolsDetail: String {
        "Private mise is unavailable. \(model.managedStoreIssue ?? "The app’s private store could not be opened.")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let presentation = model.messagePresentation,
               presentation.isError || (model.activeToolID == nil && model.activeInspectionID == nil) {
                noticeView(presentation)
            }
            if let issue = model.supportedEnvironmentIssue {
                noticeView(.error("Installation of Apple developer tools, Homebrew, GitHub CLI, and GitHub Desktop is disabled: \(issue)."))
            }

            VStack(alignment: .leading, spacing: 0) {
                statusRow(for: .developerTools)
                fullWidthDivider
                statusRow(for: .homebrew)
                fullWidthDivider
                gitHubEnvironment
                fullWidthDivider
                if let managedStore = model.managedStore {
                    ProjectToolsSection(store: managedStore, onRechecked: onProjectToolsRechecked)
                } else {
                    let detail = unavailableProjectToolsDetail
                    Self.statusRow(title: "Project tools", state: .attention(detail), detail: detail,
                                   showDetails: false, subtitle: "Unavailable") { EmptyView() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var gitHubEnvironment: some View {
        let presentation = GitHubGroupPresentation.derive(
            cli: checkState(for: .githubCLI), hasContext: model.githubCLIContext != nil,
            auth: model.gitHubAuthStatus, host: model.selectedAuthHost, summary: model.gitHubAuthSummary,
            checkingSummary: model.isCheckingGitHubAuthSummary, cleanupUnconfirmed: model.loginCoordinator.cleanupUnconfirmed
        )
        return VStack(alignment: .leading, spacing: 0) {
            Self.rowLayout(
                leadingStatus: {
                    Image(systemName: presentation.icon)
                        .foregroundStyle(presentation.color)
                        .accessibilityLabel(presentation.label)
                },
                titleInfo: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("GitHub").fontWeight(.medium)
                    }
                },
                details: { EmptyView() },
                trailingAction: { EmptyView() },
                bottomPadding: Layout.groupHeadingBottomPadding
            )
            statusRow(for: .githubCLI, indented: true)
            childDivider
            gitHubAuthenticationRow(presentation)
            childDivider
            statusRow(for: .githubDesktop, indented: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gitHubAuthenticationRow(_ group: GitHubGroupPresentation) -> some View {
        let available = checkState(for: .githubCLI).isReady && model.githubCLIContext != nil
        let status = available ? model.gitHubAuthStatus : nil
        let summary = available ? model.gitHubAuthSummary : nil
        let presentation: GitHubGroupPresentation = available ? group : .setup
        let host = model.selectedAuthHost
        return Self.rowLayout(
            leadingStatus: {
                Image(systemName: presentation.icon)
                    .foregroundStyle(presentation.color)
                    .accessibilityLabel(available ? presentation.authenticationLabel : "Authentication not checked")
            },
            titleInfo: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("Authentication").fontWeight(.medium)
                    Text(GitHubAuthSummaryPresentation.hostLabel(host, status: status, summary: summary))
                        .font(.callout)
                        .fontWeight(.regular)
                        .foregroundStyle(.secondary)
                    ProvisioningInfoButton(title: "Authentication", detail: GitHubAuthSummaryPresentation.detail(status: status, host: host, available: available, summary: summary, plaintext: model.plaintextWarningHosts, nonExpiring: model.nonExpiringWarningHosts, checkingSummary: model.isCheckingGitHubAuthSummary))
                }
            },
            details: {
                if let attention = model.loginCoordinator.cleanupUnconfirmed ? GitHubLoginCoordinator.cleanupMessage : status.flatMap(authAttention) {
                    Text(presentation == .ready ? "\(host): \(attention)" : attention)
                        .font(.callout)
                        .foregroundStyle(Color.orange)
                        .textSelection(.enabled)
                }
            },
            trailingAction: {
                HStack {
                    if model.isCheckingGitHubAuth { ProgressView().controlSize(.small) }
                    Button { Task { await model.rediscoverGitHubCLIAndRefreshAuth() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Rediscover GitHub CLI and check status")
                        .disabled(!model.canRefreshGitHubAuth)
                    Button(presentation == .ready ? "Add login" : "Sign in") { model.presentLogin() }
                        .buttonStyle(.bordered)
                        .disabled(!model.canPresentLogin)
                }
                .frame(minWidth: Layout.actionColumnMinimumWidth, alignment: .trailing)
            },
            leadingInset: Layout.childIndent
        )
    }

    private var fullWidthDivider: some View {
        Divider()
            .frame(maxWidth: .infinity)
    }

    private var childDivider: some View {
        Divider()
            .padding(.leading, Layout.childDividerLeadingInset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func noticeView(_ presentation: ProvisioningModel.MessagePresentation) -> some View {
        Label {
            Text(presentation.text)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: presentation.isError ? "exclamationmark.triangle.fill" : "ellipsis.circle")
        }
        .font(.callout)
        .foregroundStyle(presentation.isError ? Color.orange : Color.secondary)
    }

    @ViewBuilder
    private func statusRow(for id: ProvisioningCheck.ID, indented: Bool = false) -> some View {
        if let check = model.checks.first(where: { $0.id == id }) {
            Self.statusRow(
                title: id.title,
                state: check.state,
                detail: detail(for: check.state),
                indented: indented,
                subtitle: subtitle(for: id, state: check.state)
            ) {
                rowAction(model.rowAction(for: id), for: id)
            }
        }
    }

    @ViewBuilder
    static func statusRow<TrailingAction: View>(
        title: String,
        state: ProvisioningCheck.State,
        detail: String,
        indented: Bool = false,
        showInfo: Bool = true,
        showDetails: Bool = true,
        bottomPadding: CGFloat? = nil,
        subtitle: String? = nil,
        statusLabel: String? = nil,
        showsProgress: Bool = false,
        verticalPadding: CGFloat = Layout.rowVerticalPadding,
        @ViewBuilder trailingAction: () -> TrailingAction
    ) -> some View {
        Self.rowLayout(
            leadingStatus: {
                Group {
                    if showsProgress {
                        ProgressView().controlSize(.small)
                    } else {
                        statusIcon(for: state).foregroundStyle(color(for: state))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(statusLabel ?? accessibilityLabel(for: state))
                .help(statusLabel ?? accessibilityLabel(for: state))
            },
            titleInfo: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(title)
                        .fontWeight(.medium)
                        .layoutPriority(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .fontWeight(.regular)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if showInfo {
                        ProvisioningInfoButton(title: title, detail: detail)
                            .layoutPriority(1)
                    }
                }
            },
            details: {
                if showDetails && isActionable(state) {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(Color.orange)
                        .textSelection(.enabled)
                }
            },
            trailingAction: trailingAction,
            leadingInset: indented ? Layout.childIndent : 0,
            bottomPadding: bottomPadding,
            verticalPadding: verticalPadding
        )
    }

    private func authAttention(_ status: GitHubAuthStatus) -> String? {
        switch status.outcome {
        case .invalidCredentials: return "Credentials could not be verified."
        case .unsupported(let reason):
            switch reason {
            case .invalidHost: return "The authentication host is invalid."
            case .cliVersion: return "A supported GitHub CLI version is required."
            case .capability: return "GitHub CLI does not support this authentication check."
            }
        case .unavailable(let reason):
            switch reason {
            case .cleanupUnconfirmed: return GitHubLoginCoordinator.cleanupMessage
            case .timeout: return "The authentication check timed out."
            case .network: return "The authentication check encountered a network issue."
            case .tls: return "The authentication check encountered a TLS issue."
            }
        default: return nil
        }
    }

    @ViewBuilder
    private static func rowLayout<LeadingStatus: View, TitleInfo: View, Details: View, TrailingAction: View>(
        @ViewBuilder leadingStatus: () -> LeadingStatus,
        @ViewBuilder titleInfo: () -> TitleInfo,
        @ViewBuilder details: () -> Details,
        @ViewBuilder trailingAction: () -> TrailingAction,
        leadingInset: CGFloat = 0,
        bottomPadding: CGFloat? = nil,
        verticalPadding: CGFloat = Layout.rowVerticalPadding
    ) -> some View {
        HStack(alignment: .center, spacing: Layout.itemSpacing) {
            HStack(alignment: .center, spacing: Layout.itemSpacing) {
                leadingStatus()
                    .frame(width: Layout.statusIconWidth, height: Layout.statusIconWidth)
                VStack(alignment: .leading, spacing: 2) {
                    titleInfo()
                    details()
                }
            }
            .padding(.leading, leadingInset)
            Spacer(minLength: 4)
            trailingAction()
        }
        .frame(maxWidth: .infinity, minHeight: Layout.rowMinimumHeight, alignment: .center)
        .padding(.top, verticalPadding)
        .padding(.bottom, bottomPadding ?? verticalPadding)
    }

    @ViewBuilder
    private func rowAction(_ action: ProvisioningModel.ToolRowAction, for id: ProvisioningCheck.ID) -> some View {
        switch action {
        case .none:
            EmptyView()
        case let .progress(label):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(label)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(minWidth: Layout.actionColumnMinimumWidth, alignment: .trailing)
            .accessibilityLabel(label)
        case let .install(label, reason, enabled):
            Button(label) {
                onRequestConsent(id)
            }
            .buttonStyle(.bordered)
            .frame(minWidth: Layout.actionColumnMinimumWidth, alignment: .trailing)
            .disabled(!enabled)
            .help(reason)
            .accessibilityHint(reason)
        case let .check(label, reason, enabled):
            Button(label) {
                Task { await model.checkTool(id) }
            }
            .buttonStyle(.bordered)
            .frame(minWidth: Layout.actionColumnMinimumWidth, alignment: .trailing)
            .disabled(!enabled)
            .help(reason)
            .accessibilityHint(reason)
        }
    }

    private func subtitle(for id: ProvisioningCheck.ID, state: ProvisioningCheck.State) -> String? {
        switch id {
        case .githubDesktop: return "Optional"
        case .githubCLI where state.isReady: return model.githubCLIContext?.version
        default: return nil
        }
    }

    private func checkState(for id: ProvisioningCheck.ID) -> ProvisioningCheck.State {
        model.checks.first(where: { $0.id == id })?.state ?? .checking
    }

    private func detail(for state: ProvisioningCheck.State) -> String {
        switch state {
        case .checking: return "The app is checking this tool."
        case let .waiting(detail), let .unverified(detail), let .ready(detail), let .missing(detail), let .attention(detail): return detail
        }
    }

    private static func isActionable(_ state: ProvisioningCheck.State) -> Bool {
        if case .attention = state { return true }
        return false
    }

    @ViewBuilder
    private static func statusIcon(for state: ProvisioningCheck.State) -> some View {
        switch state {
        case .waiting:
            Image(systemName: "hourglass")
        case .checking:
            Image(systemName: "ellipsis.circle")
        case .ready:
            Image(systemName: "checkmark.circle.fill")
        case .unverified:
            Image(systemName: "circle.dashed")
        case .missing:
            Image(systemName: "circle.dashed")
        case .attention:
            Image(systemName: "exclamationmark.triangle.fill")
        }
    }

    private static func accessibilityLabel(for state: ProvisioningCheck.State) -> String {
        switch state {
        case .checking: return "Checking"
        case .waiting: return "Waiting for external installer"
        case .unverified: return "Not yet verified"
        case .ready: return "Ready"
        case .missing: return "Missing"
        case .attention: return "Needs attention"
        }
    }

    private static func color(for state: ProvisioningCheck.State) -> Color {
        switch state {
        case .checking, .waiting, .unverified, .missing: return .secondary
        case .ready: return .green
        case .attention: return .orange
        }
    }

}

struct ProvisioningInfoButton: View {
    let title: String
    let detail: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Show details for \(title)")
        .accessibilityHint("Opens selectable technical details")
        .help("Show technical details")
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .textSelection(.enabled)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 380, alignment: .leading)
            .padding(12)
        }
    }
}

struct ProjectToolsSection: View {
    @ObservedObject var store: ManagedStoreOperations
    var onRechecked: () -> Void = {}
    @State private var isRefreshing = false

    private var job: ManagedStoreOperations.State? { store.providerJob.flatMap { store.states[$0] } }

    var body: some View {
        let status = presentation
        ProvisioningStatusView.statusRow(title: "Project tools", state: status.state, detail: detail,
                                         showDetails: false, subtitle: status.subtitle) {
            HStack {
                if job == .waiting || job == .working {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Button("Cancel") { if let id = store.providerJob { store.cancel(id) } }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Cancel mise preparation")
                } else {
                    Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Check private mise installation")
                        .accessibilityLabel("Check private mise installation")
                        .disabled(isRefreshing)
                    if store.canReviewProvider, let action = store.provider.action {
                        let title = action == .repair ? "Repair" : "Install"
                        Button(title) { prepareMise(action) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("\(title) mise")
                        .disabled(isRefreshing)
                    }
                }
            }
            .frame(minWidth: ProvisioningStatusView.Layout.actionColumnMinimumWidth, alignment: .trailing)
        }
        .task { await refresh() }
        .onChange(of: job) { _, result in
            if result == .ready { onRechecked() }
        }
    }

    func prepareMise(_ action: PrivateMiseProvisioning.Action) {
        guard !isRefreshing, store.provider.action == action, let approval = store.reviewProvider() else { return }
        store.approve(approval)
    }

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await store.refreshProvider()
        if !Task.isCancelled { onRechecked() }
    }

    var detail: String {
        let status = presentation.detail
        guard !isRefreshing, store.canReviewProvider else { return status }
        let action = store.provider.action == .repair ? "Repair" : "Install"
        return """
        \(status)

        \(action) downloads mise \(PrivateMiseProvisioning.Release.arm64.version) from the official GitHub release and verifies it before installing it in the app’s private store. It does not change shell files or install project tools or dependencies.
        """
    }

    private var presentation: (state: ProvisioningCheck.State, subtitle: String, detail: String) {
        if job == .waiting {
            return (.checking, "Waiting…", "Waiting for private store access…")
        }
        if job == .working {
            if store.provider == .downloading {
                return (.checking, "Preparing mise…", "Preparing and verifying private mise…")
            }
            return (.checking, "Checking…", "Checking private mise…")
        }
        if isRefreshing || !store.hasInspectedProvider {
            return (.checking, "Checking…", "Checking private mise…")
        }
        if case .unresolved(let detail) = job { return (.attention(detail), "Unresolved", detail) }
        if case .unresolved(let detail) = store.provider { return (.attention(detail), "Unresolved", detail) }
        let cancelled = "Mise preparation cancelled."
        if case .cancelled = job { return (.attention(cancelled), "Cancelled", cancelled) }
        if case .failed(let detail, _) = job { return (.attention(detail), "Failed", detail) }
        switch store.provider {
        case .ready:
            let detail = "Ready — private mise verified. This does not install project tools or dependencies."
            return (.ready(detail), "mise \(PrivateMiseProvisioning.Release.arm64.version)", detail)
        case .needsRepair:
            let detail = "The installed copy of mise failed verification. Repair replaces only the private mise executable after verifying the new copy."
            return (.attention(detail), "Repair needed", detail)
        case .missing:
            let detail = "Private mise is not installed. No administrator access, Apple developer tools, or Homebrew is needed."
            return (.missing(detail), "Not installed", detail)
        case .downloading:
            return (.checking, "Preparing mise…", "Preparing and verifying private mise…")
        case .verifying:
            return (.checking, "Verifying…", "Verifying private mise…")
        case .cancelled:
            return (.attention(cancelled), "Cancelled", cancelled)
        case .failed(let detail):
            return (.attention(detail), "Failed", detail)
        case .unresolved(let detail):
            return (.attention(detail), "Unresolved", detail)
        }
    }
}
