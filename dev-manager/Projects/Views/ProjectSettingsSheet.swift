import AppKit
import SwiftUI

struct ProjectSettingsSheet: View {
    let project: Project
    @ObservedObject var store: ProjectStore
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProjectWorkflow.Draft?
    @State private var scriptDraft: String?
    @State private var draftError: String?
    @State private var errorMessage: String?

    private var canSave: Bool {
        guard canChangeProject, let draft, let scriptDraft, let selection = draft.selection else { return false }
        return draft.scripts.contains(scriptDraft) && (scriptDraft != project.guidedScript || selection != project.guidedVersions)
    }

    private var canChangeProject: Bool {
        !store.isReadOnly && workflow.canChangeProject(projectID: project.id)
    }

    private var folderExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: project.folderURL.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings for \(project.name)")
                .font(.title2)
                .padding(.horizontal)
                .padding(.top)

            Form {
                Section("Project") {
                    ProjectInfoRow(title: "Name") {
                        Text(project.name)
                            .textSelection(.enabled)
                    }

                    ProjectInfoRow(title: "Folder") {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([project.folderURL])
                        } label: {
                            Text(project.folderPath)
                                .font(.body.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(folderExists ? Color.accentColor : Color.secondary)
                        .disabled(!folderExists)
                        .help(folderExists ? "Reveal folder in Finder" : "The project folder is unavailable.")
                        .accessibilityLabel("Folder")
                        .accessibilityValue(project.folderPath)
                        .accessibilityHint(folderExists ? "Reveals this folder in Finder." : "The project folder is unavailable.")
                    }

                    if !folderExists {
                        Label("The saved project folder is unavailable.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                scriptSection
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                ProjectRemoveButton(project: project, store: store, runner: runner, workflow: workflow,
                                    onRemoved: { dismiss() }, onError: { errorMessage = $0 })

                Spacer(minLength: 16)

                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: saveSettings)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding()
        }
        .frame(minWidth: 580, minHeight: 560)
        .task { await loadSettings() }

    }

    private var scriptSection: some View {
        Section("Script and Versions") {
            if !store.isReadOnly, !canChangeProject {
                Text("Wait for the current check, setup, or dependency installation to finish before changing this project.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let draft = Binding($draft) {
                ProjectVersionRows(draft: draft, script: $scriptDraft)
                    .disabled(!canChangeProject)
                if runner.state(for: project.id)?.isActive == true {
                    Text("Changes apply the next time the project is started.").font(.caption).foregroundStyle(.secondary)
                }
            } else if draftError == nil {
                ProgressView("Reading project metadata…")
            }
            if let draftError {
                Label(draftError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    private func loadSettings() async {
        do {
            let preview = try await workflow.previewSettings(projectID: project.id)
            try Task.checkCancellation()
            guard store.projects.first(where: { $0.id == project.id }) == project else { throw ManagedStoreError.stale }
            draft = preview
            scriptDraft = project.guidedScript.flatMap { preview.scripts.contains($0) ? $0 : nil }
        } catch {
            if !Task.isCancelled { draftError = error.localizedDescription }
        }
    }

    private func saveSettings() {
        guard canSave, let draft, let scriptDraft else { return }
        do {
            try workflow.saveSettings(draft, script: scriptDraft)
            dismiss()
        } catch {
            self.draft = nil
            draftError = "\(error.localizedDescription) Close and reopen Project Settings to review again."
        }
    }
}

struct ProjectRemoveButton: View {
    let project: Project
    @ObservedObject var store: ProjectStore
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    var onRemoved: () -> Void = {}
    var onError: (String) -> Void = { _ in }
    @State private var isShowingRemoveConfirmation = false

    private var canRemove: Bool {
        !store.isReadOnly && workflow.canChangeProject(projectID: project.id) && runner.canRemove(projectID: project.id)
    }

    private var removalHint: String {
        store.isReadOnly ? "Project settings are read-only." : "Stop this project and wait for cleanup before removing it."
    }

    var body: some View {
        Button("Remove Project", role: .destructive) {
            isShowingRemoveConfirmation = true
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .disabled(!canRemove)
        .help(removalHint)
        .accessibilityHint(removalHint)
        .alert("Remove \(project.name)?", isPresented: $isShowingRemoveConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Project", role: .destructive, action: removeProject)
        } message: {
            Text("This removes only the saved project entry from Dev Manager. The folder and all files on disk will be left untouched.")
        }
    }

    private func removeProject() {
        // Confirmation can outlive a run or setup state change; recheck ownership in the workflow.
        do {
            try workflow.removeProject(project)
            onRemoved()
        } catch {
            onError(error.localizedDescription)
            store.report(error: error)
        }
    }
}

private struct ProjectInfoRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .frame(width: 72, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
