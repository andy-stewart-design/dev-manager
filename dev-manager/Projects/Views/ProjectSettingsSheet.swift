import AppKit
import SwiftUI

struct ProjectSettingsSheet: View {
    let project: Project
    @ObservedObject var store: ProjectStore
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    @Environment(\.dismiss) private var dismiss
    @State private var adoption: ProjectWorkflow.Adoption?
    @State private var scriptDraft: String?
    @State private var adoptionError: String?
    @State private var versionError: String?
    @State private var commandDraft: String
    @State private var errorMessage: String?
    @State private var isShowingRemoveConfirmation = false

    init(project: Project, store: ProjectStore, runner: ProjectRunner, workflow: ProjectWorkflow) {
        self.project = project
        self.store = store
        self.runner = runner
        self.workflow = workflow
        _commandDraft = State(initialValue: project.command)
    }

    private var trimmedCommand: String {
        commandDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasCommandChanges: Bool {
        commandDraft != project.command || project.guidedScript != nil
    }

    private var canSave: Bool {
        canEditMode && !trimmedCommand.isEmpty && hasCommandChanges
    }

    private var canEditMode: Bool {
        !store.isReadOnly && workflow.canEditMode(projectID: project.id)
    }

    private var folderExists: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: project.folderURL.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private var canRemove: Bool {
        canEditMode && runner.canRemove(projectID: project.id)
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

                Section("Development Command") {
                    LabeledContent("Run mode", value: project.guidedScript.map { "Guided: \($0)" } ?? "Custom")
                    Text("Custom commands use your shell’s tools.")
                        .font(.caption).foregroundStyle(.secondary)
                    if project.guidedScript != nil {
                        Text("Switching to Custom uses the command below on the next run.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !store.isReadOnly, !canEditMode {
                        Text("Wait for the current requirements check or setup to finish before changing or removing this project.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent {
                        TextField("Custom command", text: $commandDraft)
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .background {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(.background)
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(.quaternary)
                            }
                            .accessibilityLabel("Custom command")
                            .disabled(!canEditMode)
                            .onSubmit { if project.guidedScript == nil { saveCommand() } }
                    } label: {
                        Text("Custom command")
                    }
                    .labeledContentStyle(LeadingCommandLabeledContentStyle())

                    if trimmedCommand.isEmpty {
                        Label("The development command cannot be blank.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }

                    if hasCommandChanges, runner.state(for: project.id)?.isActive == true {
                        Label("This change applies the next time the project is started.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
                guidedSection
            }
            .formStyle(.grouped)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                Button("Remove Project…", role: .destructive) {
                    isShowingRemoveConfirmation = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!canRemove)
                .help(store.isReadOnly ? "Project settings are read-only." : "Stop this project and wait for cleanup before removing it.")
                .accessibilityHint(store.isReadOnly ? "Project settings are read-only." : "Stop this project and wait for cleanup before removing it.")

                Spacer(minLength: 16)

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(project.guidedScript == nil ? "Save" : "Switch to Custom", action: saveCommand)
                    .keyboardShortcut(project.guidedScript == nil ? .defaultAction : nil)
                    .disabled(!canSave)
            }
            .padding()
        }
        .frame(minWidth: 580, minHeight: 500)
        .task { await loadAdoption() }
        .alert("Remove \(project.name)?", isPresented: $isShowingRemoveConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Project", role: .destructive, action: removeProject)
        } message: {
            Text("This removes only the saved project entry from Dev Manager. The folder and all files on disk will be left untouched.")
        }
    }

    private var guidedSection: some View {
        Section("Guided") {
            Text("Choose a declared package script and use Dev Manager’s Node and package manager. Your saved Custom command is kept.")
                .font(.caption).foregroundStyle(.secondary)
            if let adoption {
                let resolution = adoption.resolution
                let scripts = resolution.scripts.filter { resolution.command(for: $0) != nil }
                if !scripts.isEmpty {
                    Picker("Primary command", selection: $scriptDraft) {
                        if scriptDraft == nil { Text("Choose a script").tag(nil as String?) }
                        ForEach(scripts, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    .pickerStyle(.menu)
                    .disabled(!canEditMode)
                    if project.guidedScript != nil {
                        ProjectVersionRows(resolution: resolution, versions: adoption.guidedVersions, onChoose: chooseVersions)
                            .disabled(!canEditMode)
                        if let notice = savedVersionNotice(in: resolution) {
                            Text(notice).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                CompactProjectNotice(resolution: resolution)
                if let versionError {
                    Text(versionError).font(.caption).foregroundStyle(.secondary)
                }
                if !scripts.isEmpty {
                    Button(project.guidedScript == nil ? "Use Guided" : "Save", action: saveGuided)
                        .disabled(!canEditMode || (scriptDraft == project.guidedScript && adoption.guidedVersions == project.guidedVersions) ||
                                  scriptDraft.flatMap { resolution.command(for: $0) } == nil)
                    if runner.state(for: project.id)?.isActive == true {
                        Text("This change applies the next time the project is started.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else if adoptionError == nil {
                ProgressView("Reading project metadata…")
            }
            if let adoptionError {
                Label(adoptionError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
        }
    }

    private func loadAdoption() async {
        do {
            let preview = try await workflow.previewAdoption(projectID: project.id)
            try Task.checkCancellation()
            guard store.projects.first(where: { $0.id == project.id }) == project else { throw ManagedStoreError.stale }
            adoption = preview
            scriptDraft = project.guidedScript.flatMap { preview.resolution.command(for: $0) == nil ? nil : $0 }
                ?? preview.resolution.suggestedScript
                ?? (preview.resolution.scripts.count == 1 ? preview.resolution.scripts.first(where: { preview.resolution.command(for: $0) != nil }) : nil)
        } catch {
            if !Task.isCancelled { adoptionError = error.localizedDescription }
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
        guard canEditMode, let adoption else { return }
        do {
            self.adoption = try workflow.choosingVersions(GuidedVersions(node: node, pnpm: pnpm), in: adoption)
            versionError = nil
        } catch {
            versionError = error.localizedDescription
        }
    }

    private func saveGuided() {
        guard canEditMode, let adoption, let scriptDraft else { return }
        do {
            try workflow.selectGuidedScript(scriptDraft, from: adoption)
            dismiss()
        } catch {
            self.adoption = nil
            adoptionError = "\(error.localizedDescription) Close and reopen Project Settings to review again."
        }
    }

    private func saveCommand() {
        guard canSave else { return }
        do {
            try workflow.saveCustomCommand(for: project, command: commandDraft)
            errorMessage = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            store.report(error: error)
        }
    }

    private func removeProject() {
        // Confirmation can outlive a run or setup state change; recheck ownership in the workflow.
        do {
            try workflow.removeProject(project)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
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

private struct LeadingCommandLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            configuration.label
            configuration.content
            Spacer(minLength: 0)
        }
    }
}
