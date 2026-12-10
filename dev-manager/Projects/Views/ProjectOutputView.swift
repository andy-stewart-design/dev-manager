import SwiftUI

enum ProjectOutputSource: Hashable {
    case run, dependencies
}

extension ProjectWorkflow.DependencyState {
    var isProducingOutput: Bool {
        phase == .pending || phase == .working || (phase == .cancelling && scope != nil)
    }

    var hasOutputHistory: Bool {
        switch phase {
        case .pending, .working, .cancelling, .succeeded, .failed, .cancelled, .unresolved:
            disclosure != nil
        case .reviewing, .approval:
            false
        }
    }
}

/// Bounded terminal output for the selected project. The parent owns the Output
/// section so lifecycle and discovery content remain grouped separately.
struct ProjectOutputView: View {
    let state: RunState?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let state, !state.logs.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(state.logs) { entry in
                                Text("[\(entry.label)] \(entry.text)")
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    } else {
                        Text(state?.isActive == true ? "Waiting for output…" : "No output yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .frame(height: 280)
            .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

            if state?.didTruncateLogs == true {
                Label("Older output was trimmed after the 2 MiB per-project log limit.", systemImage: "scissors")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let cleanupError = state?.cleanupError {
                Label(cleanupError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }
}

struct DependencyInstallOutputView: View {
    let projectID: UUID
    @ObservedObject var workflow: ProjectWorkflow
    let isInstalling: Bool

    var body: some View {
        ScrollView {
            if isInstalling {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in output }
            } else {
                output
            }
        }
        .frame(height: 280)
        .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("Dependency install output")
    }

    private var output: some View {
        let snapshot = workflow.dependencyOutputSnapshot(projectID: projectID)
        return VStack(alignment: .leading, spacing: 8) {
            if snapshot.stdout.isEmpty && snapshot.stderr.isEmpty {
                Text(isInstalling ? "Waiting for output…" : "No output yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !snapshot.stderr.isEmpty { stream("Errors (stderr)", snapshot.stderr) }
            if !snapshot.stdout.isEmpty { stream("Output (stdout)", snapshot.stdout) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }

    private func stream(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold))
            Text(text).font(.caption.monospaced()).textSelection(.enabled)
        }
    }
}
