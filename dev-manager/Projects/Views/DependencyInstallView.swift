import SwiftUI

struct DependencyInstallRow: View {
    let projectID: UUID
    let toolsVerified: Bool
    let history: DependencyInstallHistory.Record?
    @ObservedObject var workflow: ProjectWorkflow

    private var phase: ProjectWorkflow.DependencyPhase? { workflow.dependencyStates[projectID]?.phase }
    private var canCancel: Bool { phase == .reviewing || phase == .pending || phase == .working }
    private var isActive: Bool { canCancel || phase == .cancelling }

    var body: some View {
        ProvisioningStatusView.statusRow(
            title: "Dependencies", state: iconState, detail: [status, detail].compactMap { $0 }.joined(separator: "\n\n"),
            showDetails: false, subtitle: blockingReason, statusLabel: status, showsProgress: isActive, verticalPadding: 0
        ) {
            if canCancel {
                Button("Cancel") { workflow.cancelDependencyInstall(projectID: projectID) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Cancel dependency installation")
            } else if toolsVerified && workflow.canReviewDependencies(projectID: projectID) {
                Button("Install") { workflow.requestDependencyReview(projectID: projectID) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Install dependencies")
            }
        }
    }

    private var iconState: ProvisioningCheck.State {
        switch phase {
        case .approval: .waiting("")
        case .failed, .unresolved: .attention("")
        // The checkmark describes the last install, not current dependency readiness.
        case .succeeded: .ready("")
        case nil where history?.result == .succeeded: .ready("")
        case nil where history?.result == .failed: .attention("")
        default: .unverified("")
        }
    }

    private var status: String {
        if phase == nil, let history {
            let date = history.finishedAt.formatted(.dateTime.month(.abbreviated).day())
            return "Last install \(history.result.rawValue) · \(date)"
        }
        return switch phase {
        case nil: toolsVerified ? "Not checked" : "Waiting for verified project tools"
        case .reviewing: "Checking install plan…"
        case .approval: "Waiting for approval"
        case .pending: "Preparing install…"
        case .working: "Installing…"
        case .cancelling: "Cancelling…"
        case .succeeded: "Last install succeeded"
        case .failed where workflow.dependencyStates[projectID]?.scope == nil: "Install not started"
        case .failed: "Last install failed"
        case .cancelled: "Cancelled"
        case .unresolved: "Cleanup unconfirmed"
        }
    }

    private var blockingReason: String? {
        switch phase {
        case .failed(let reason), .unresolved(let reason): reason
        default: nil
        }
    }

    private var detail: String? {
        switch phase {
        case .succeeded(let message): message
        case .cancelled where workflow.dependencyStates[projectID]?.scope != nil:
            "Changes may remain; nothing was rolled back."
        default: blockingReason
        }
    }
}

struct DependencyInstallReviewView: View {
    let projectName: String
    let disclosure: ProjectWorkflow.DependencyDisclosure
    let canConfirm: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @State private var showsDetails = false

    var body: some View {
        let command = disclosure.command
        let manager = command.selection.manager
        return VStack(alignment: .leading, spacing: 12) {
            Text("Install dependencies for \(projectName)?")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(Text(command.outputCommand).monospaced()) may update lockfiles and run scripts with your permissions.")
                .fixedSize(horizontal: false, vertical: true)
            if disclosure.scope.exclusive {
                Label("Other projects can’t start, set up tools or install dependencies until cleanup finishes.", systemImage: "lock.fill")
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Details", isExpanded: $showsDetails) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Node \(command.selection.node.version) · \(manager.tool.rawValue) \(manager.version)")
                        reviewValue("Working folder", disclosure.folder.path)
                        if let root = disclosure.scope.workspace, !disclosure.scope.exclusive {
                            let path = NSString.path(withComponents: root.path)
                            reviewValue("Reserved in Dev Manager", path == disclosure.folder.path ? "Working folder" : path)
                        }
                        Text("Shared dependencies may change. Cancelling won’t undo changes.")
                            .fixedSize(horizontal: false, vertical: true)
                        reviewValue("Full command", ([command.executable.path] + command.arguments).map(shellArgument).joined(separator: " "))
                        if manager.tool == .pnpm {
                            reviewValue("Node executable", command.selection.nodeExecutable.path)
                        }
                        Text("The reservation prevents conflicting operations in Dev Manager. It does not restrict where scripts or tools can write.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                }
                .frame(height: 220)
            }
            if !canConfirm {
                Text(disclosure.scope.exclusive ? "Stop other projects or wait for their operations to finish first." : "Stop conflicting projects or wait for cleanup before installing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Install", action: onConfirm).buttonStyle(.borderedProminent).disabled(!canConfirm)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func reviewValue(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// For display only; the workflow launches the original executable and literal arguments.
    private func shellArgument(_ value: String) -> String {
        let unquoted = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_/.:=+@"
        if !value.isEmpty && value.allSatisfy({ unquoted.contains($0) }) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
