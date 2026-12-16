import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var store: ProjectStore
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    var loginCoordinator: GitHubLoginCoordinator = GitHubLoginCoordinator()
    let homebrewInstalls: HomebrewInstallCoordinator
    var managedStore: ManagedStoreOperations? = nil
    var managedStoreIssue: String? = nil
    @State private var selectedProjectID: UUID?
    @State private var outputPositions = ProjectOutputPositions()
    @State private var isShowingFolderPicker = false
    @State private var sheet: Sheet?
    @State private var reselectFolder = false
    @State private var pendingAdd: Sheet?

    // Keep the active route until onDismiss, even after the sheet binding clears.
    @State private var presentedSheet: Sheet?

    private struct InstallReview: Equatable {
        let projectID: UUID
        let approvalID: UUID
        let versions: GuidedVersions
        let missing: [ManagedToolchain.Pin]
    }

    private struct DependencyReview: Equatable {
        let projectID: UUID
        let disclosure: ProjectWorkflow.DependencyDisclosure

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.projectID == rhs.projectID && lhs.disclosure.id == rhs.disclosure.id
        }
    }

    private enum Sheet: Identifiable {
        case add(URL), folderError(String), settings(Project), setup, install(InstallReview), dependencies(DependencyReview)
        case initializeGit(GitRepositoryReview)

        var id: String {
            switch self {
            case .add, .folderError: "add"
            case .settings: "settings"
            case .setup: "setup"
            case .initializeGit(let review): "initialize-git-\(review.id)"
            case .install(let review): "install-\(review.approvalID)"
            case .dependencies(let review): "dependencies-\(review.disclosure.id)"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            ProjectSidebar(
                projects: store.projects,
                selection: $selectedProjectID,
                runPhases: runner.states.mapValues(\.phase),
                isAddDisabled: store.isReadOnly || !canPresentSheet,
                onAdd: { isShowingFolderPicker = true }
            )
            .navigationSplitViewColumnWidth(ideal: 280)
        } detail: {
            if let selectedProjectID,
               let project = store.projects.first(where: { $0.id == selectedProjectID }) {
                ProjectDetailView(project: project, store: store, runner: runner, workflow: workflow,
                                  outputPosition: outputPositions.position(for: project.id),
                                  openSettings: { present(.settings(project)) }, openSetup: { present(.setup) },
                                  reviewGitInitialization: { review in
                                      guard self.selectedProjectID == review.project.id else { return }
                                      present(.initializeGit(review))
                                  })
                    .id(project.id)
            } else {
                ContentUnavailableView(
                    "No Project Selected",
                    systemImage: "folder",
                    description: Text("Add a project folder or select one from the list.")
                )
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let errorMessage = store.errorMessage {
                StoreErrorBanner(message: errorMessage)
            }
        }
        .fileImporter(
            isPresented: $isShowingFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false,
            onCompletion: handleFolderSelection
        )
        .onChange(of: isShowingFolderPicker) { _, _ in
            presentPendingAdd()
            updateApprovalSheets()
        }
        .onChange(of: selectedReview, initial: true) { _, _ in updateApprovalSheets() }
        .onChange(of: selectedDependencyReview, initial: true) { _, _ in updateApprovalSheets() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    present(.setup)
                } label: {
                    Label("Setup", systemImage: "wrench.and.screwdriver")
                }
                .help("Open tool setup and diagnostics")
                .disabled(!canPresentSheet)
            }
        }
        .sheet(item: $sheet, onDismiss: {
            if case .install(let review) = presentedSheet {
                workflow.declineSetup(projectID: review.projectID, approvalID: review.approvalID)
            }
            if case .dependencies(let review) = presentedSheet {
                workflow.declineDependencyInstall(projectID: review.projectID, approvalID: review.disclosure.id)
            }
            presentedSheet = nil
            if reselectFolder {
                reselectFolder = false
                isShowingFolderPicker = true
            } else {
                presentPendingAdd()
                updateApprovalSheets()
            }
        }) { item in
            switch item {
            case .add(let folder):
                ProjectAddSheet(folder: folder, workflow: workflow, onReselect: chooseAnotherFolder) { project in
                    selectedProjectID = project.id
                    sheet = nil
                    workflow.requestSetup(projectID: project.id)
                }
            case .folderError(let message):
                ProjectAddSheet(folderError: message, workflow: workflow, onReselect: chooseAnotherFolder) { _ in }
            case .settings(let project):
                ProjectSettingsSheet(project: project, store: store, runner: runner, workflow: workflow)
            case .setup:
                ProvisioningView(loginCoordinator: loginCoordinator, homebrewInstalls: homebrewInstalls,
                                 managedStore: managedStore, managedStoreIssue: managedStoreIssue,
                                 onProjectToolsRechecked: workflow.warmInstalledVersions)
                    .onDisappear { workflow.warmInstalledVersions() }
            case .initializeGit(let review):
                GitRepositoryReviewSheet(review: review, workflow: workflow, workspaces: runner.workspaces)
            case .install(let review):
                installSheet(review)
            case .dependencies(let review):
                DependencyInstallReviewView(
                    projectName: dependencyProjectName(review),
                    disclosure: review.disclosure, canConfirm: canConfirmDependencies(review),
                    onCancel: {
                        if case .dependencies(let displayed) = sheet, displayed == review { sheet = nil }
                    }, onConfirm: {
                        guard canConfirmDependencies(review) else { return }
                        workflow.confirmDependencyInstall(projectID: review.projectID, approvalID: review.disclosure.id)
                        sheet = nil
                    })
            }
        }
        .onChange(of: store.projects.first { $0.id == selectedProjectID }) { _, project in
            if case .initializeGit(let review) = sheet, project != review.project { sheet = nil }
        }
        .onChange(of: store.projects) { _, projects in
            outputPositions.retain(Set(projects.map(\.id)))
            if let selectedProjectID, projects.contains(where: { $0.id == selectedProjectID }) {
                return
            }
            selectedProjectID = projects.first?.id
        }
        .onAppear {
            selectedProjectID = selectedProjectID ?? store.projects.first?.id
        }
    }

    private func dependencyProjectName(_ review: DependencyReview) -> String {
        store.projects.first(where: { $0.id == review.projectID })?.name ?? review.disclosure.folder.lastPathComponent
    }

    private var canPresentSheet: Bool {
        sheet == nil && presentedSheet == nil && !isShowingFolderPicker && pendingAdd == nil && !reselectFolder
    }

    private var selectedReview: InstallReview? {
        guard let id = selectedProjectID,
              store.projects.contains(where: { $0.id == id && $0.guidedScript != nil }),
              let state = workflow.states[id], state.phase == .approval,
              let approvalID = state.approvalID, let summary = state.summary else { return nil }
        return InstallReview(projectID: id, approvalID: approvalID, versions: summary.versions,
                             missing: summary.missing.sorted { $0.name < $1.name })
    }

    private var selectedDependencyReview: DependencyReview? {
        guard let id = selectedProjectID,
              store.projects.contains(where: { $0.id == id && $0.guidedScript != nil }),
              let state = workflow.dependencyStates[id], state.phase == .approval,
              let disclosure = state.disclosure else { return nil }
        return DependencyReview(projectID: id, disclosure: disclosure)
    }

    private func canConfirmDependencies(_ review: DependencyReview) -> Bool {
        guard case .dependencies(let displayed) = sheet, displayed == review else { return false }
        return selectedDependencyReview == review && runner.workspaces.canClaim(projectID: review.projectID, scope: review.disclosure.scope)
    }

    private func updateApprovalSheets() {
        let review = selectedReview
        if case .install(let displayed) = presentedSheet {
            if review != displayed { sheet = nil }
            return
        }
        if case .dependencies(let displayed) = presentedSheet {
            if selectedDependencyReview != displayed { sheet = nil }
            return
        }
        if let review { present(.install(review)) }
        else if let dependencyReview = selectedDependencyReview { present(.dependencies(dependencyReview)) }
    }

    private func installSheet(_ review: InstallReview) -> some View {
        let canStart = runner.canStart(projectID: review.projectID)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Confirm project tools").font(.title2)
            Text(review.versions.label)
            Text(review.missing.isEmpty ? "These tools are already installed." :
                    "Only the missing tools below will be installed in Dev Manager’s private store.")
                .foregroundStyle(.secondary)
            ForEach(review.missing, id: \.self) { pin in
                Text(pin.name).font(.body.monospaced()).textSelection(.enabled)
            }
            if !canStart {
                Text("Stop the project or wait for cleanup before installing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") {
                    if case .install(let displayed) = sheet, displayed == review { sheet = nil }
                }
                .keyboardShortcut(.cancelAction)
                Button(review.missing.isEmpty ? "Use versions" : "Install tools") { confirmInstall(review) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canStart || selectedReview != review)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func confirmInstall(_ review: InstallReview) {
        guard case .install(let displayed) = sheet, displayed == review, selectedReview == review,
              runner.canStart(projectID: review.projectID) else { return }
        workflow.confirmSetup(projectID: review.projectID, approvalID: review.approvalID)
        sheet = nil
    }

    private func present(_ item: Sheet) {
        guard canPresentSheet else { return }
        showSheet(item)
    }

    private func showSheet(_ item: Sheet) {
        presentedSheet = item
        sheet = item
    }

    private func chooseAnotherFolder() {
        reselectFolder = true
        sheet = nil
    }

    private func handleFolderSelection(_ result: Result<[URL], Error>) {
        switch result {
        case let .success(urls):
            if let folder = urls.first { pendingAdd = .add(folder) }
        case let .failure(error):
            pendingAdd = .folderError(error.localizedDescription)
        }
        presentPendingAdd()
    }

    private func presentPendingAdd() {
        guard !isShowingFolderPicker, sheet == nil, presentedSheet == nil, let pendingAdd else { return }
        self.pendingAdd = nil
        showSheet(pendingAdd)
    }
}

private struct StoreErrorBanner: View {
    let message: String

    var body: some View {
        Label {
            Text(message)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(.orange)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }
}

#Preview {
    let projects = ProjectStore(settingsURL: URL(fileURLWithPath: "/tmp/dev-manager-preview-settings.json"))
    let runner = ProjectRunner()
    ContentView(store: projects, runner: runner, workflow: ProjectWorkflow(projects: projects, runner: runner, store: nil),
                homebrewInstalls: HomebrewInstallCoordinator())
}
