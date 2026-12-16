import SwiftUI

struct GitRepositoryReviewSheet: View {
    let review: GitRepositoryReview
    let workflow: ProjectWorkflow
    @ObservedObject var workspaces: WorkspaceOperations

    @Environment(\.dismiss) private var dismiss
    @State private var isWorking = false
    @State private var failure: String?

    var body: some View {
        let available = workspaces.canClaim(projectID: review.project.id, scope: review.scope)
        VStack(alignment: .leading, spacing: 14) {
            Label("Initialize Git Repository", image: .gitHubMark)
                .font(.title2.weight(.semibold))
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
            } else {
                Text("This project isn’t in a Git repository. Create a local repository here and open it in GitHub Desktop?")
                VStack(alignment: .leading, spacing: 4) {
                    Text("Location").font(.headline)
                    Text(review.project.folderURL.path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                Text("Dev Manager will run git init. Your project files will stay unchanged. Nothing will be staged, committed, or published.")
                    .foregroundStyle(.secondary)
                if !available && !isWorking {
                    Text("Stop any running project in this workspace and wait for setup or installation to finish before initializing Git.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Spacer()
                if failure != nil {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                } else if isWorking {
                    ProgressView().controlSize(.small)
                    Text("Initializing and opening…")
                } else {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button("Initialize & Open", action: confirm)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!available)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(isWorking)
    }

    private func confirm() {
        guard !isWorking, failure == nil else { return }
        isWorking = true
        workflow.confirmGitInitialization(review, desktop: GitHubDesktop()) { result in
            isWorking = false
            switch result {
            case .success: dismiss()
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }
}
