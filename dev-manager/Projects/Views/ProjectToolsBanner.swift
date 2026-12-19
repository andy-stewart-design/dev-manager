import SwiftUI

struct ProjectToolsBanner: View {
    let project: Project
    @ObservedObject var workflow: ProjectWorkflow
    let canStart: Bool
    let openSetup: () -> Void
    let openSettings: () -> Void

    var body: some View {
        let state = workflow.states[project.id] ?? .unchecked(nil)
        let label = status(state)
        ProvisioningStatusView.statusRow(
            title: "Project tools", state: iconState(state),
            detail: label + "\n\n" + details(state),
            showDetails: false, subtitle: subtitle(state), statusLabel: label,
            showsProgress: isChecking(state), verticalPadding: 0
        ) {
            HStack { actions(state) }
        }
    }

    private func subtitle(_ state: ProjectWorkflow.State) -> String? {
        switch state {
        case .attention(let reason, _), .failed(let reason, _), .unresolved(let reason, _):
            return reason
        case .ready(_, let project):
            let pairing = project.pairing
            return "Node \(pairing.node.version) · \(pairing.manager.tool.rawValue) \(pairing.manager.version)"
        default:
            return state.summary?.versions.label
        }
    }

    private func isChecking(_ state: ProjectWorkflow.State) -> Bool {
        switch state {
        case .inspecting, .discovering, .waiting, .working, .reinspecting: true
        default: false
        }
    }

    private func iconState(_ state: ProjectWorkflow.State) -> ProvisioningCheck.State {
        switch state {
        case .ready: .ready("")
        case .developmentSetup, .deferred, .missing: .missing("")
        case .attention, .failed, .unresolved: .attention("")
        case .approval: .waiting("")
        default: .unverified("")
        }
    }

    @ViewBuilder
    private func actions(_ state: ProjectWorkflow.State) -> some View {
        switch state {
        case .developmentSetup:
            checkAgainIcon
            Button("Open Setup", action: openSetup).buttonStyle(.bordered)
        case .approval:
            EmptyView()
        case .inspecting, .discovering, .waiting, .working, .reinspecting:
            cancel
        case .unresolved:
            if !workflow.ownedProjectIDs.contains(project.id) { checkAgainIcon }
        case .attention:
            Button("Check again", action: checkAgain)
                .buttonStyle(.bordered)
                .help("Check local tools only")
        case .ready:
            checkAgainIcon
        case .failed:
            Button("Change versions", action: openSettings)
                .buttonStyle(.bordered)
            setupButton("Review again")
        case .unchecked, .deferred, .missing, .cancelled:
            checkAgainIcon
            setupButton("Set up")
        }
    }

    private func setupButton(_ title: String) -> some View {
        Button(title) { workflow.requestSetup(projectID: project.id) }
            .buttonStyle(.bordered)
            .help("Review the saved versions. Nothing installs without approval.")
            .disabled(!canStart)
    }

    private func checkAgain() { workflow.refresh(projectID: project.id) }

    private var checkAgainIcon: some View {
        Button(action: checkAgain) {
            Image(systemName: "arrow.clockwise")
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Check project tools again")
        .help("Check local tools only")
    }

    private var cancel: some View {
        Button("Cancel") { workflow.cancel(projectID: project.id) }
            .buttonStyle(.bordered)
    }

    private func status(_ state: ProjectWorkflow.State) -> String {
        switch state {
        case .unchecked: "Not checked"
        case .inspecting: "Checking…"
        case .discovering: "Looking up versions…"
        case .developmentSetup, .deferred, .missing: "Setup needed"
        case .approval: "Reviewing…"
        case .ready: "Ready"
        case .waiting: "Waiting to install…"
        case .working: "Installing…"
        case .reinspecting: "Verifying…"
        case .attention: "Needs attention"
        case .failed: "Setup failed"
        case .cancelled: "Cancelled"
        case .unresolved: "Setup blocked"
        }
    }

    private func details(_ state: ProjectWorkflow.State) -> String {
        var lines: [String] = []
        switch state {
        case .unchecked: lines.append("Check locally before starting.")
        case .developmentSetup: lines.append("Open Development Setup to install or repair private mise, then check again.")
        case .deferred: lines.append("Set up to look up the selected releases.")
        case .attention(let reason, _):
            lines += [reason, "If the project files or script changed, review them or change the script in Project Settings."]
        case .failed(let reason, _), .unresolved(let reason, _): lines.append(reason)
        case .cancelled: lines.append("Check again to see what is installed.")
        default: break
        }
        if let summary = state.summary {
            for (label, observation): (String, ManagedToolchain.Observation) in [
                ("Verified", .verified), ("Still missing", .missing), ("Could not verify", .unverified)
            ] {
                let pins = summary.observations.compactMap { $0.value == observation ? $0.key.name : nil }.sorted()
                if !pins.isEmpty { lines.append("\(label): \(pins.joined(separator: ", "))") }
            }
            lines.append(summary.versions.label)
        }
        lines += ["Start script: \(project.guidedScript ?? "None")", "Working folder: \(project.folderPath)",
                  "Project dependencies are not checked or installed here."]
        return lines.joined(separator: "\n")
    }
}
