import SwiftUI

struct ProjectAddSheet: View {
    var folder: URL? = nil
    var folderError: String? = nil
    @ObservedObject var workflow: ProjectWorkflow
    let onReselect: () -> Void
    let onAdd: (Project) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProjectWorkflow.Draft?
    @State private var saving = false
    @State private var script: String?
    @State private var errorMessage: String?

    private var canAdd: Bool {
        draft?.canRegister == true && errorMessage == nil && folderError == nil
    }

    var body: some View {
        ProjectFormSheet(title: "Add Project", isLoading: draft == nil && errorMessage == nil && folderError == nil) {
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
        } actions: {
            Button("Choose Another Folder…", action: onReselect)
            Spacer()
            Button(errorMessage == nil && folderError == nil ? "Cancel" : "Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Add & Set Up") { saving = true }
                .keyboardShortcut(.defaultAction)
                .disabled(!canAdd)
        }
        .frame(width: 560, height: 490)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: saving) { if saving { await save() } }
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

    private func save() async {
        defer { saving = false }
        guard canAdd, let draft else { return }
        do {
            let project = try await workflow.save(draft, guidedScript: script)
            onAdd(project)
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}
