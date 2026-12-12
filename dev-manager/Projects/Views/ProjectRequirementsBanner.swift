import SwiftUI

struct ProjectRequirementsBanner: View {
    let project: Project
    let script: String
    @ObservedObject var workflow: ProjectWorkflow
    let canStart: Bool
    let openSetup: () -> Void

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
            Button("Retry", action: checkAgain)
                .buttonStyle(.bordered)
                .help("Check local tools only")
        case .ready:
            checkAgainIcon
        case .unchecked, .deferred, .missing, .failed, .cancelled:
            checkAgainIcon
            Button(phase.isSetupFailure ? "Retry" : "Set up") { workflow.requestSetup(projectID: project.id) }
                .buttonStyle(.bordered)
                .help("May look up compatible versions. Nothing installs without approval.")
                .disabled(!canStart)
        }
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
        case .unresolved: "Cleanup unconfirmed"
        }
    }

    private func values(in summary: ProjectWorkflow.Summary) -> String? {
        if let pairing = summary.pairing { return "Node \(pairing.node.version) · \(pinLabel(pairing.manager))" }
        let resolution = summary.resolution
        let node = resolution.node.map { "Node \($0.version)" }
            ?? policyLabel(resolution.nodeVersionChoice).map { "Node \($0)" }
        let manager: String?
        switch resolution.manager {
        case .exact(let pin): manager = pinLabel(pin)
        case .bundledNpm: manager = "Bundled npm"
        case nil:
            if let requirement = resolution.managerRequirement,
               let policy = policyLabel(resolution.managerVersionChoice) {
                manager = "\(requirement.tool.rawValue) \(policy)"
            } else {
                manager = nil
            }
        }
        let labels = [node, manager].compactMap { $0 }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }

    private func pinLabel(_ pin: ManagedToolchain.Pin) -> String { "\(pin.tool.rawValue) \(pin.version)" }

    private func policyLabel(_ choice: ProjectResolution.VersionChoice?) -> String? {
        guard case .flexible(_, let policy) = choice else { return nil }
        switch policy {
        case .latestLTS: return "Latest LTS"
        case .latestCompatible: return "Latest compatible"
        case .latestSupported: return "Latest supported"
        }
    }

    private func details(_ phase: ProjectWorkflow.Phase, summary: ProjectWorkflow.Summary?) -> String {
        var lines: [String] = []
        switch phase {
        case .unchecked: lines.append("Check locally before starting.")
        case .developmentSetup: lines.append("The private tool provider is missing. Open Development Setup, then check again.")
        case .deferred: lines.append("Set up to look up compatible versions.")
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
            let resolution = summary.resolution
            for diagnostic in resolution.diagnostics where !lines.contains(diagnostic.message) {
                lines.append(diagnostic.message)
            }
            for (label, requirement) in [("Node", resolution.nodeRequirement), ("Package manager", resolution.managerRequirement)] {
                guard let requirement else { continue }
                let source = requirement.origin == .policy ? "Dev Manager default" : declarations(requirement.sources)
                if !source.isEmpty { lines.append("\(label) source: \(source)") }
            }
            if !resolution.checkedInheritedSelectors.isEmpty {
                lines.append("Also checked: \(declarations(resolution.checkedInheritedSelectors))")
            }
            if let workspace = resolution.workspace {
                lines.append("Workspace: \(workspace)")
                lines.append(contentsOf: resolution.membershipSources)
            }
            if resolution.manager == .bundledNpm { lines.append("Uses the npm bundled with the selected Node.") }
            if resolution.managerRequirement?.origin == .markers {
                lines.append("Dev Manager inferred the package manager from the project files above and proposes a compatible version.")
            }
        }
        lines += ["Script: \(script)", "Working folder: \(project.folderPath)",
                  "Project dependencies are not checked or installed here."]
        return lines.joined(separator: "\n")
    }

    private func declarations(_ values: [ProjectMetadata.Declaration]) -> String {
        values.map { "\($0.source): \($0.value)" }.joined(separator: "; ")
    }
}

private extension ProjectWorkflow.Phase {
    var isSetupFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
