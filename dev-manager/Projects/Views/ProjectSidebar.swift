import SwiftUI

struct ProjectSidebar: View {
    let projects: [Project]
    @Binding var selection: UUID?
    let runPhases: [UUID: RunPhase]
    let isAddDisabled: Bool
    let onAdd: () -> Void

    var body: some View {
        List(selection: $selection) {
            ForEach(projects) { project in
                ProjectRow(project: project, phase: runPhases[project.id])
                    .tag(project.id)
            }
        }
        .navigationTitle("Projects")
        .toolbar {
            ToolbarItem {
                Button(action: onAdd) {
                    Label("Add Project", systemImage: "plus")
                }
                .disabled(isAddDisabled)
                .help("Register a local project folder")
            }
        }
    }
}

private struct ProjectRow: View {
    let project: Project
    let phase: RunPhase?
    @State private var validationError: ProjectValidationError?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(spacing: 8) {
            if project.isGuided {
                RunStatusLabel(phase: phase, colorOverride: .white)
                    .labelStyle(.iconOnly)
            } else {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                    .lineLimit(1)
                Text(project.commandSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let validationError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help(validationError.localizedDescription)
                    .accessibilityLabel("Folder warning: \(validationError.localizedDescription)")
            }
        }
        .padding(.vertical, 2)
        .task(id: scenePhase) {
            let error = await project.folderError()
            if !Task.isCancelled { validationError = error }
        }
    }
}
