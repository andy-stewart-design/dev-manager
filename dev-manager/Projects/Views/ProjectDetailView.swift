import SwiftUI

struct ProjectDetailView: View {
    let project: Project
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    let openSettings: () -> Void
    let openSetup: () -> Void

    private var canRun: Bool {
        guard runner.canStart(projectID: project.id), project.validationError == nil else { return false }
        if project.guidedScript == nil { return true }
        return readyPairing != nil
    }

    private var readyPairing: ManagedToolchain.Selection? {
        guard project.guidedScript != nil, let requirements = workflow.states[project.id],
              requirements.phase == .ready else { return nil }
        return requirements.summary?.pairing
    }
    private let executionRowMinimumHeight: CGFloat = 32

    var body: some View {
        Form {
            if let script = project.guidedScript {
                ProjectRequirementsBanner(project: project, script: script, workflow: workflow,
                                          canStart: runner.canStart(projectID: project.id), openSetup: openSetup)
            }
            executionSection
            outputSection
        }
        .formStyle(.grouped)
        .padding()
        .navigationTitle(project.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: openSettings) {
                    Label("Project Settings", systemImage: "gearshape")
                }
                .accessibilityLabel("Project Settings")
                .help("Project Settings")
            }
        }
        .task(id: project.guidedScript) {
            if project.guidedScript != nil { await workflow.seedIfNeeded(projectID: project.id) }
        }
    }

    @ViewBuilder
    private var executionSection: some View {
        let state = runner.state(for: project.id)
        Section("Execution") {
            HStack {
                RunStatusLabel(phase: state?.phase)
                if let message = state?.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if runner.canStop(projectID: project.id) {
                    Button("Stop", systemImage: "stop.fill") {
                        runner.stop(projectID: project.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(state?.phase == .stopping)
                } else {
                    Button("Start", systemImage: "play.fill") {
                        guard canRun else { return }
                        _ = runner.start(project: project, preferredPairing: readyPairing)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRun)
                }
            }
            .frame(minHeight: executionRowMinimumHeight)

            if project.guidedScript == nil {
                Text("Custom · Tools are controlled by your shell.").font(.caption).foregroundStyle(.secondary)
            }

            if let issue = runner.recoveryIssue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }

            SiteStatusView(
                state: state?.siteState ?? .inactive,
                isOpeningWebsite: state?.isOpeningWebsite ?? false,
                canOpenWebsite: state?.phase == .running,
                siteActionError: state?.siteActionError,
                onOpen: { site in
                    Task { await runner.openWebsite(projectID: project.id, site: site) }
                }
            )
            .frame(minHeight: executionRowMinimumHeight, alignment: .leading)
        }
    }

    @ViewBuilder
    private var outputSection: some View {
        let state = runner.state(for: project.id)
        Section("Output") {
            ProjectOutputView(state: state)
        }
    }
}
