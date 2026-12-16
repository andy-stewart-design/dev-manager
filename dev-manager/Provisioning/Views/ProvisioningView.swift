import SwiftUI

struct ProvisioningView: View {
    @StateObject private var model: ProvisioningModel
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingAdvancedSheet = false
    @State private var pendingConsent: ProvisioningCheck.ID?
    private let onProjectToolsRechecked: () -> Void

    init(loginCoordinator: GitHubLoginCoordinator, homebrewInstalls: HomebrewInstallCoordinator,
         managedStore: ManagedStoreOperations? = nil, managedStoreIssue: String? = nil,
         onProjectToolsRechecked: @escaping () -> Void = {}) {
        self.onProjectToolsRechecked = onProjectToolsRechecked
        _model = StateObject(wrappedValue: ProvisioningModel(loginCoordinator: loginCoordinator, homebrewInstalls: homebrewInstalls,
                                                             managedStore: managedStore, managedStoreIssue: managedStoreIssue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Development setup", systemImage: "wrench.and.screwdriver")
                        .font(.title2.weight(.semibold))
                        .contextMenu {
                            Button("Advanced setup…", systemImage: "slider.horizontal.3") {
                                isShowingAdvancedSheet = true
                            }
                        }
                        .help("Right-click the title for Advanced setup…")
                    Text("Check and install development tools on this Mac.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityLabel("Close")
                .help("Close")
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.bottom, 12)

            if !model.hasLoadedInitialInspection {
                VStack {
                    Spacer()
                    inspectionLoadingView
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    ProvisioningStatusView(model: model, onRequestConsent: requestConsent,
                                           onProjectToolsRechecked: onProjectToolsRechecked)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 650, maxWidth: 760, minHeight: 420, idealHeight: 510, maxHeight: 760)
        .task { await model.refreshAdminEligibilityOnOpen() }
        .task {
            if model.checks.isEmpty {
                await model.checkAgain()
            }
        }
        .onDisappear { model.dismissLogin() }
        .sheet(isPresented: $model.isShowingLogin, onDismiss: { model.dismissLogin() }) {
            GitHubLoginView(model: model)
        }
        .sheet(isPresented: $isShowingAdvancedSheet) {
            AdvancedProvisioningSheet(model: model)
        }
        .confirmationDialog(
            toolConsentTitle,
            isPresented: $model.isShowingToolConsent,
            titleVisibility: .visible
        ) {
            if let id = pendingConsent {
                Button(toolConsentButtonTitle(for: id)) {
                    pendingConsent = nil
                    Task { await model.installTool(id) }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingConsent = nil
            }
        } message: {
            Text(toolConsentMessage)
        }
    }

    private var inspectionLoadingView: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Inspecting installed tools…")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Inspecting installed tools…")
    }

    private var toolConsentTitle: String {
        guard let id = pendingConsent else { return "Install selected tool?" }
        return "Install \(id.title)?"
    }

    private var toolConsentMessage: String {
        pendingConsent.map(toolEffect(for:)) ?? "Review the selected tool before continuing."
    }

    private func toolConsentButtonTitle(for id: ProvisioningCheck.ID) -> String {
        switch id {
        case .developerTools: return "Request Apple installer"
        case .homebrew: return "Download and open Homebrew.pkg"
        case .githubCLI: return "Install GitHub CLI"
        case .githubDesktop: return "Install GitHub Desktop"
        }
    }

    private func toolEffect(for id: ProvisioningCheck.ID) -> String {
        switch id {
        case .developerTools:
            return "Dev Manager will request Apple's graphical Command Line Tools installer. Opening the dialog is not completion; finish or cancel it, then use Check installation. No password is collected."
        case .homebrew:
            return "Dev Manager will download the official Homebrew.pkg and open it in macOS Installer. Complete or cancel that external installer, then use Check installation. No project tools will be installed by this action."
        case .githubDesktop:
            return "If GitHub Desktop is missing, Dev Manager will recheck Apple developer tools and Homebrew, then run `brew install --cask github`. This won’t install GitHub CLI or sign you in."
        case .githubCLI:
            return "Dev Manager will ask for consent, recheck Apple developer tools and Homebrew, then run only `brew install gh`. It will reuse a working existing GitHub CLI without upgrading or repairing it. Project tools, authentication, and Git configuration are not involved."
        }
    }

    private func requestConsent(_ id: ProvisioningCheck.ID) {
        pendingConsent = id
        model.isShowingToolConsent = true
    }
}
