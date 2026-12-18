import SwiftUI

struct ProjectDetailView: View {
    let project: Project
    let store: ProjectStore
    @ObservedObject var runner: ProjectRunner
    @ObservedObject var workflow: ProjectWorkflow
    let outputPosition: ProjectOutputPositions.Position
    let openSettings: () -> Void
    let openSetup: () -> Void
    let reviewGitInitialization: (GitRepositoryReview) -> Void

    private var canRun: Bool {
        workflow.canStart(projectID: project.id) && project.validationError == nil
    }

    private var toolsVerified: Bool { workflow.states[project.id]?.readyProject != nil }

    private let executionRowMinimumHeight: CGFloat = 32

    var body: some View {
        Form {
            if project.isGuided {
                Section("Environment") {
                    ProjectToolsBanner(project: project, workflow: workflow,
                                       canStart: runner.canStart(projectID: project.id),
                                       openSetup: openSetup, openSettings: openSettings)
                    DependencyInstallRow(projectID: project.id, toolsVerified: toolsVerified,
                                         history: workflow.lastDependencyInstall(projectID: project.id), workflow: workflow)
                }
                executionSection
                outputSection
            } else {
                Section {
                    HStack {
                        Label(Project.legacySetupMessage, systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        ProjectRemoveButton(project: project, store: store, runner: runner, workflow: workflow)
                            .fixedSize()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .navigationTitle(project.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                GitHubDesktopButton(project: project, openSetup: openSetup, reviewInitialization: reviewGitInitialization)
            }
            if project.isGuided {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: openSettings) {
                        Label("Project Settings", systemImage: "gearshape")
                    }
                    .help("Project Settings")
                }
            }
        }
        .task(id: project.id) {
            if project.isGuided { await workflow.openSelectedProject(projectID: project.id) }
        }
    }

    @ViewBuilder
    private var executionSection: some View {
        let state = runner.state(for: project.id)
        Section("Run") {
            if runner.workspaces.hasExclusiveInstall && !runner.workspaces.hasDependencyOwnership(projectID: project.id) {
                Label("Another project is installing dependencies. Start and setup will be available after cleanup.",
                      systemImage: "lock")
            }
            if project.guidedScript == nil {
                HStack {
                    Label("Start requires a script. Select one in Project Settings when available.", systemImage: "info.circle")
                    Spacer()
                    Button("Project Settings", action: openSettings)
                }
            } else if let script = project.guidedScript,
                      workflow.states[project.id]?.readyProject?.scriptAvailable == false {
                HStack {
                    Label("The script “\(script)” is unavailable. Choose a script in Settings.",
                          systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Project Settings", action: openSettings)
                }
            }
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
                        workflow.start(projectID: project.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRun)
                }
            }
            .frame(minHeight: executionRowMinimumHeight)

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

    private var outputSection: some View {
        ProjectOutputSection(buffer: runner.output.buffer(for: project.id), position: outputPosition,
                             state: runner.state(for: project.id),
                             terminalInput: workflow.dependencyStates[project.id]?.terminalInput)
    }
}
