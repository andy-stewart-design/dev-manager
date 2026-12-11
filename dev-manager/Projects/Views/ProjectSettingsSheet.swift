import AppKit
import SwiftUI

struct ProjectSettingsSheet: View {
    let project: Project
    @ObservedObject var store: ProjectStore
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProjectWorkflow.SettingsDraft?
    @State private var scriptDraft: String?
    @State private var draftError: String?
    @State private var versionError: String?
    @State private var errorMessage: String?

    private var canSave: Bool {
        guard canChangeProject, versionError == nil, let draft, let scriptDraft else { return false }
        return draft.resolution.command(for: scriptDraft) != nil &&
            (scriptDraft != project.guidedScript || draft.guidedVersions != project.guidedVersions)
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

                if project.guidedScript != nil {
                    scriptSection
                } else {
                    Section {
                        Text(Project.legacySetupMessage).foregroundStyle(.secondary)
                    }
                }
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

                Button(project.guidedScript == nil ? "Close" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if project.guidedScript != nil {
                    Button("Save", action: saveSettings)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
            .padding()
        }
        .frame(minWidth: 580, minHeight: 500)
        .task { if project.guidedScript != nil { await loadSettings() } }

    }

    private var scriptSection: some View {
        Section("Script and Versions") {
            if !store.isReadOnly, !canChangeProject {
                Text("Wait for the current check, setup, or dependency installation to finish before changing this project.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let draft {
                let resolution = draft.resolution
                let scripts = resolution.scripts.filter { resolution.command(for: $0) != nil }
                if !scripts.isEmpty {
                    Picker("Primary command", selection: $scriptDraft) {
                        if scriptDraft == nil { Text("Choose a script").tag(nil as String?) }
                        ForEach(scripts, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    .pickerStyle(.menu)
                    .disabled(!canChangeProject)
                    ProjectVersionRows(resolution: resolution, versions: draft.guidedVersions, onChoose: chooseVersions)
                        .disabled(!canChangeProject)
                    if let notice = savedVersionNotice(in: resolution) {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                    }
                    if runner.state(for: project.id)?.isActive == true {
                        Text("Changes apply the next time the project is started.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                CompactProjectNotice(resolution: resolution)
                if let versionError { Text(versionError).font(.caption).foregroundStyle(.secondary) }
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
            scriptDraft = project.guidedScript.flatMap { preview.resolution.command(for: $0) == nil ? nil : $0 }
        } catch {
            if !Task.isCancelled { draftError = error.localizedDescription }
        }
    }

    private func savedVersionNotice(in resolution: ProjectResolution) -> String? {
        guard let saved = project.guidedVersions else { return nil }
        var replaced: [String] = []
        if let node = saved.node {
            if case .flexible = resolution.nodeVersionChoice, resolution.nodeRequirement?.matches(node) == true {
                // A compatible missing preference is shown in its row, not replaced.
            } else {
                replaced.append("Node \(node.version)")
            }
        }
        if let pnpm = saved.pnpm {
            if case .flexible = resolution.managerVersionChoice, resolution.managerRequirement?.matches(pnpm) == true {
                // Keep the saved preference until the user chooses a replacement.
            } else {
                replaced.append("pnpm \(pnpm.version)")
            }
        }
        guard !replaced.isEmpty else { return nil }
        return "The project’s requirements supersede the saved choice: \(replaced.joined(separator: ", ")). Select Save to use the versions shown above."
    }

    private func chooseVersions(_ node: ManagedToolchain.Pin?, _ pnpm: ManagedToolchain.Pin?) {
        guard canChangeProject, let draft else { return }
        do {
            self.draft = try workflow.choosingVersions(GuidedVersions(node: node, pnpm: pnpm), in: draft)
            versionError = nil
        } catch {
            versionError = error.localizedDescription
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
