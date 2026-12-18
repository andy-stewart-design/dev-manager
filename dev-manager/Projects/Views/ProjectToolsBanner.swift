import SwiftUI

struct ProjectToolsBanner: View {
    let project: Project
    @ObservedObject var workflow: ProjectWorkflow
    let canStart: Bool
    let openSetup: () -> Void
    let openSettings: () -> Void

    var body: some View {
        let state = workflow.states[project.id]
        let phase = state?.phase ?? .unchecked
        let label = status(phase, pairing: state?.summary?.pairing)
        ProvisioningStatusView.statusRow(
            title: "Project tools", state: iconState(phase, ready: state?.summary?.pairing != nil),
            detail: label + "\n\n" + details(phase, summary: state?.summary),
            showDetails: false, subtitle: blockingReason(phase) ?? state?.summary.flatMap { values(in: $0) }, statusLabel: label,
            showsProgress: isChecking(phase), verticalPadding: 0
        ) {
            HStack { actions(phase) }
        }
    }

    private func blockingReason(_ phase: ProjectWorkflow.Phase) -> String? {
        switch phase {
        case .attention(let reason), .failed(let reason), .unresolved(let reason): reason
        default: nil
        }
    }

    private func isChecking(_ phase: ProjectWorkflow.Phase) -> Bool {
        switch phase {
        case .inspecting, .discovering, .waiting, .working, .reinspecting: true
        default: false
        }
    }

    private func iconState(_ phase: ProjectWorkflow.Phase, ready: Bool) -> ProvisioningCheck.State {
        switch phase {
        case .ready where ready: .ready("")
        case .developmentSetup, .deferred, .missing: .missing("")
        case .attention, .failed, .unresolved: .attention("")
        case .approval: .waiting("")
        default: .unverified("")
        }
    }

    @ViewBuilder
    private func actions(_ phase: ProjectWorkflow.Phase) -> some View {
        switch phase {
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

    private func status(_ phase: ProjectWorkflow.Phase, pairing: ManagedToolchain.Selection?) -> String {
        switch phase {
        case .unchecked: "Not checked"
        case .inspecting: "Checking…"
        case .discovering: "Looking up versions…"
        case .developmentSetup, .deferred, .missing: "Setup needed"
        case .approval: "Reviewing…"
        case .ready: pairing == nil ? "Not checked" : "Ready"
        case .waiting: "Waiting to install…"
        case .working: "Installing…"
        case .reinspecting: "Verifying…"
        case .attention: "Needs attention"
        case .failed: "Setup failed"
        case .cancelled: "Cancelled"
        case .unresolved: "Setup blocked"
        }
    }

    private func values(in summary: ProjectWorkflow.Summary) -> String? {
        if let pairing = summary.pairing { return "Node \(pairing.node.version) · \(pinLabel(pairing.manager))" }
        return summary.versions.label
    }

    private func pinLabel(_ pin: ManagedToolchain.Pin) -> String { "\(pin.tool.rawValue) \(pin.version)" }

    private func details(_ phase: ProjectWorkflow.Phase, summary: ProjectWorkflow.Summary?) -> String {
        var lines: [String] = []
        switch phase {
        case .unchecked: lines.append("Check locally before starting.")
        case .developmentSetup: lines.append("Open Development Setup to install or repair private mise, then check again.")
        case .deferred: lines.append("Set up to look up the selected releases.")
        case .attention(let reason):
            lines += [reason, "If the project files or script changed, review them or change the script in Project Settings."]
        case .failed(let reason), .unresolved(let reason): lines.append(reason)
        case .cancelled: lines.append("Check again to see what is installed.")
        default: break
        }
        if let summary {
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
