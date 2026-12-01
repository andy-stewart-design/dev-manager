import SwiftUI

struct GitHubLoginView: View {
    @ObservedObject var model: ProvisioningModel
    @FocusState private var hostFocused: Bool
    private let codeBoxMinHeight: CGFloat = 68

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Sign in to GitHub CLI").font(.title2.weight(.semibold))
            switch model.loginState {
            case let .entry(error):
                Text("Choose a GitHub host. Continuing allows GitHub CLI to save credentials and prefer HTTPS for this host. Keychain is preferred, but the CLI may fall back to plaintext storage. GitHub CLI tries to copy the device code, and the app opens the browser when ready.")
                TextField("Hostname", text: $model.loginHostInput)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled(true)
                    .writingToolsBehavior(.disabled)
                    .focused($hostFocused)
                    .onSubmit { model.continueLogin() }
                if error { Text("Enter a valid hostname or HTTPS root URL without credentials, a port, query, or fragment.").foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { model.dismissLogin() }.keyboardShortcut(.cancelAction)
                    Button("Continue") { model.continueLogin() }.keyboardShortcut(.defaultAction)
                }
            case .preflight:
                progressRow("Checking existing credentials for \(model.selectedAuthHost)…")
                cancelButton
            case let .waiting(code, url):
                Text("Paste this code in your browser to finish signing in to \(model.selectedAuthHost).")
                if let code {
                    HStack {
                        Text(code).font(.title.monospaced()).textSelection(.enabled)
                        Spacer()
                        Button("Copy code") { model.copyLoginDeviceCode() }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, minHeight: codeBoxMinHeight, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary)
                        .frame(maxWidth: .infinity, minHeight: codeBoxMinHeight, maxHeight: codeBoxMinHeight)
                        .accessibilityHidden(true)
                }
                progressRow(code == nil ? "Waiting for device code…" : (model.loginCodeCopied ? "Code copied to clipboard. Waiting for sign-in…" : "Waiting for sign-in…"))
                Divider()
                HStack {
                    Button("Cancel") { model.dismissLogin() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Open browser") { model.openLoginBrowser() }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                        .keyboardShortcut(.defaultAction)
                        .disabled(url == nil)
                }
            case .verifying:
                progressRow("Verifying credentials for \(model.selectedAuthHost)…")
                cancelButton
            case let .blocked(message), let .error(message):
                Text(message)
                HStack {
                    if !model.loginCoordinator.cleanupUnconfirmed {
                        Button("Choose another host") { model.chooseLoginHost() }
                        Button("Retry") { model.continueLogin() }
                    }
                    Spacer()
                    Button("Close") { model.dismissLogin() }.keyboardShortcut(.cancelAction)
                }
            case let .success(login):
                Text("Signed in as \(login) on \(model.selectedAuthHost).")
                HStack { Spacer(); Button("Done") { model.dismissLogin() }.keyboardShortcut(.defaultAction) }
            case let .verifiedAfterAttempt(login, source, reason):
                Text(reason)
                Text("The follow-up check verified \(login) as the active account on \(model.selectedAuthHost). This check does not attribute the credentials to this attempt.")
                if case let .environment(name) = source { Text("Credential source: app environment (\(name.rawValue)).") }
                HStack { Spacer(); Button("Done") { model.dismissLogin() }.keyboardShortcut(.defaultAction) }
            case .cancelled:
                Text("Sign-in was cancelled; no authenticated account was confirmed.")
                Button("Close") { model.dismissLogin() }.keyboardShortcut(.cancelAction)
            }
            switch model.loginState {
            case .entry, .preflight, .waiting: EmptyView()
            default:
                if model.plaintextWarningHosts.contains(model.selectedAuthHost) {
                    Text("GitHub CLI reported plaintext credential storage for this host.").foregroundStyle(.orange)
                }
                if model.nonExpiringWarningHosts.contains(model.selectedAuthHost) {
                    Text("GitHub CLI reported non-expiring token use or fallback for this host.").foregroundStyle(.orange)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear { hostFocused = true }
        .onExitCommand { model.dismissLogin() }
    }

    private func progressRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var cancelButton: some View {
        HStack { Spacer(); Button("Cancel") { model.dismissLogin() }.keyboardShortcut(.cancelAction) }
    }
}
