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
    @State private var command = Project.defaultCommand
    @State private var errorMessage: String?
    @State private var versionError: String?
    private let horizontalInset: CGFloat = 16

    private var scripts: [String] {
        guard let resolution = draft?.resolution else { return [] }
        return resolution.scripts.filter { resolution.command(for: $0) != nil }
    }

    private var guidedScript: String? {
        script.flatMap { scripts.contains($0) ? $0 : nil }
    }

    private var canAdd: Bool {
        guard draft != nil, errorMessage == nil else { return false }
        if !scripts.isEmpty { return guidedScript != nil }
        return !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add Project")
                .font(.title2)
                .padding(.horizontal, horizontalInset)
                .padding(.top)
            Form {
                if let folder {
                    LabeledContent("Folder", value: folder.path).textSelection(.enabled)
                }
                if let draft {
                    if scripts.isEmpty {
                        TextField("Primary command", text: $command)
                    } else {
                        Picker("Primary command", selection: $script) {
                            if script == nil { Text("Choose a script").tag(nil as String?) }
                            ForEach(scripts, id: \.self) { Text($0).tag(Optional($0)) }
                        }
                        .pickerStyle(.menu)
                        ProjectVersionRows(resolution: draft.resolution, versions: draft.guidedVersions, onChoose: chooseVersions)
                    }
                    CompactProjectNotice(resolution: draft.resolution)
                    if let versionError {
                        Text(versionError).font(.caption).foregroundStyle(.secondary)
                    }
                } else if errorMessage == nil, folderError == nil {
                    ProgressView("Reading project metadata…")
                }
                if let message = errorMessage ?? folderError {
                    Label("\(message) Choose a folder again or close this sheet.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            // The grouped form already insets its rows by 20 points.
            .padding(.horizontal, horizontalInset - 20)
            Divider()
            HStack {
                Button("Choose Another Folder…", action: onReselect)
                Spacer()
                Button(errorMessage == nil && folderError == nil ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(guidedScript == nil ? "Add" : "Add & Set Up", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canAdd)
            }
            .padding(.horizontal, horizontalInset)
            .padding(.vertical)
        }
        .frame(width: 560, height: 310)
        .task {
            guard let folder, draft == nil, errorMessage == nil else { return }
            do {
                let result = try await workflow.previewAdd(folder: folder)
                try Task.checkCancellation()
                draft = result
                script = result.resolution.suggestedScript ?? (scripts.count == 1 ? scripts.first : nil)
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func chooseVersions(_ node: ManagedToolchain.Pin?, _ pnpm: ManagedToolchain.Pin?) {
        guard let draft else { return }
        do {
            self.draft = try workflow.choosingVersions(GuidedVersions(node: node, pnpm: pnpm), in: draft)
            versionError = nil
        } catch {
            versionError = error.localizedDescription
        }
    }

    private func save() {
        guard canAdd, let draft else { return }
        do {
            let guidedScript = self.guidedScript
            let project = try workflow.save(draft, command: guidedScript == nil ? command : Project.defaultCommand,
                                            guidedScript: guidedScript)
            onAdd(project)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
