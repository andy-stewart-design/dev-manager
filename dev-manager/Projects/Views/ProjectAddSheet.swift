import SwiftUI

struct ProjectAddSheet: View {
    var folder: URL? = nil
    var folderError: String? = nil
    @ObservedObject var workflow: ProjectWorkflow
    let onReselect: () -> Void
    let onAdd: (Project) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProjectWorkflow.Draft?
    @State private var script: String?
    @State private var errorMessage: String?
    private let horizontalInset: CGFloat = 16

    private var canAdd: Bool {
        guard let draft, let script else { return false }
        return draft.scripts.contains(script) && draft.selection != nil && errorMessage == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add Project")
                .font(.title2)
                .padding(.horizontal, horizontalInset)
                .padding(.top)
            if draft == nil, errorMessage == nil, folderError == nil {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Reading project metadata")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    if let folder {
                        LabeledContent("Folder", value: folder.path).textSelection(.enabled)
                    }
                    if let draft = Binding($draft) {
                        ProjectVersionRows(draft: draft, script: $script)
                    }
                    if let message = errorMessage ?? folderError {
                        Label("\(message) Choose a folder again or close this sheet.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
                .formStyle(.grouped)
                // The grouped form already insets its rows by 20 points.
                .padding(.horizontal, horizontalInset - 20)
            }
            Divider()
            HStack {
                Button("Choose Another Folder…", action: onReselect)
                Spacer()
                Button(errorMessage == nil && folderError == nil ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add & Set Up", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canAdd)
            }
            .padding(.horizontal, horizontalInset)
            .padding(.vertical)
        }
        .frame(width: 560, height: 490)
        .task {
            guard let folder, draft == nil, errorMessage == nil else { return }
            do {
                let result = try await workflow.previewAdd(folder: folder)
                try Task.checkCancellation()
                draft = result
                script = result.suggestedScript
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func save() {
        guard canAdd, let draft, let guidedScript = script else { return }
        do {
            let project = try workflow.save(draft, guidedScript: guidedScript)
            onAdd(project)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
