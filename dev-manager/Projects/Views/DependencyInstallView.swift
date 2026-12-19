import SwiftUI

struct DependencyInstallRow: View {
    let projectID: UUID
    let toolsVerified: Bool
    let history: DependencyInstallHistory.Record?
    @ObservedObject var workflow: ProjectWorkflow

    private var state: DependencyInstallCoordinator.State? { workflow.dependencyStates[projectID] }
    private var canCancel: Bool {
        switch state {
        case .reviewing, .preparing, .installing: true
        default: false
        }
    }
    private var isActive: Bool {
        if case .cancelling = state { return true }
        return canCancel
    }

    var body: some View {
        let presentation = state?.presentation
        let label = presentation?.status ?? idleStatus
        return ProvisioningStatusView.statusRow(
            title: "Dependencies", state: iconState,
            detail: [label, presentation?.detail].compactMap { $0 }.joined(separator: "\n\n"),
            showDetails: false, subtitle: blockingReason, statusLabel: label, showsProgress: isActive, verticalPadding: 0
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
        switch state {
        case .approval: .waiting("")
        case .notStarted, .completed(.failed, _), .unresolved: .attention("")
        // The checkmark describes the last install, not current dependency readiness.
        case .completed(.succeeded, _): .ready("")
        case nil where history?.result == .succeeded: .ready("")
        case nil where history?.result == .failed: .attention("")
        default: .unverified("")
        }
    }

    private var idleStatus: String {
        guard let history else { return toolsVerified ? "Not checked" : "Waiting for verified project tools" }
        let date = history.finishedAt.formatted(.dateTime.month(.abbreviated).day())
        return "Last install \(history.result.rawValue) · \(date)"
    }

    private var blockingReason: String? {
        switch state {
        case .notStarted, .completed(.failed, _), .unresolved: state?.presentation.detail
        default: nil
        }
    }
}

extension DependencyInstallCoordinator.State {
    var presentation: (status: String, detail: String?) {
        let noRollback = "Changes may remain; nothing was rolled back."
        return switch self {
        case .reviewing: ("Checking install plan…", nil)
        case .approval: ("Waiting for approval", nil)
        case .preparing: ("Preparing install…", nil)
        case .installing: ("Installing…", nil)
        case .cancelling: ("Cancelling…", nil)
        case .cancelledBeforeStart: ("Cancelled", nil)
        case .notStarted(let reason): ("Install not started", reason)
        case .completed(.succeeded, let message): ("Last install succeeded", message)
        case .completed(.failed, let reason): ("Last install failed", reason + " " + noRollback)
        case .completed(.cancelled, _): ("Cancelled", noRollback)
        case .unresolved(let reason, _): ("Cleanup unconfirmed", reason)
        }
    }
}

struct DependencyInstallReviewView: View {
    let projectName: String
    let disclosure: DependencyInstallCoordinator.Disclosure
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
                        Text("Dev Manager blocks detected conflicts. It does not restrict where scripts or tools can write.")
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
