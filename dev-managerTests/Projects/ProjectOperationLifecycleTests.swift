import Combine
import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ProjectOperationLifecycleTests {
    private typealias Harness = ProjectWorkflowTests.Harness
    private typealias Gate = ProjectWorkflowTests.Gate
    private let node = ManagedToolchain.Pin(tool: .node, version: "24.2.0")!

    @Test func uncertainGitInitializationSettlesWorkflowWithoutReleasingWorkspace() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("uncertain-git-init")
        let review = try GitRepositoryReview(project: project)
        let desktop = GitHubDesktop(findApplication: { _ in review.project.folderURL }, openFolder: { _, _ in
            Issue.record("GitHub Desktop should not open a repository with unverified initialization")
        })
        let error = await withCheckedContinuation { continuation in
            h.workflow.confirmGitInitialization(review, desktop: desktop, initialize: { _, _ in
                throw GitRepositoryInitialization.Failure.cleanupUnconfirmed
            }) { result in
                switch result {
                case .success: continuation.resume(returning: nil as GitRepositoryInitialization.Failure?)
                case .failure(let error): continuation.resume(returning: error as? GitRepositoryInitialization.Failure)
                }
            }
        }
        #expect(error == .cleanupUnconfirmed)
        #expect(await h.workflow.cancelAndWait())
        #expect(await h.runner.finishStoppingRuns())
        #expect(!h.runner.canStart(projectID: project.id))
        #expect(h.runner.recoveryIssue?.contains("Git initialization") == true)
    }

    @Test(arguments: [false, true])
    func changedNodeHintNeverSelectsAnotherVersion(install: Bool) async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        let other = try #require(ManagedToolchain.Pin(tool: .node, version: "24.10.0"))
        try await h.fixture.addInstalled(node)
        try await h.fixture.addInstalled(other)
        let project = try await h.add("branch-switch")
        let original = try await ready(project, in: h)
        #expect(original.pairing.node == node)
        try Data(other.version.utf8).write(to: project.folderURL.appendingPathComponent(".node-version"))

        try Data(#"{"scripts":{"dev":"touch marker","other":"false"},"engines":{"node":"<20"},"packageManager":"pnpm@11.5.0"}"#.utf8)
            .write(to: project.folderURL.appendingPathComponent("package.json"), options: .atomic)
        if install {
            let disclosure = try await review(project, in: h)
            #expect(disclosure.command.selection == original.pairing)
            h.workflow.declineDependencyInstall(projectID: project.id, approvalID: disclosure.id)
        } else {
            let pair = original.pairing
            try Data("#!/bin/sh\necho original-choice\n".utf8).write(to: pair.nodeExecutable)
            _ = try #require(h.workflow.start(projectID: project.id))
            try await h.waitForRunToFinish(project.id)
            #expect(h.runner.output.buffer(for: project.id).entries.contains { $0.text == "original-choice\n" })
        }
        #expect(h.workflow.states[project.id]?.readyProject === original)
        #expect(await h.installs().isEmpty)
        #expect(await h.fixture.calls.allSatisfy { $0.folder != project.folderURL })
    }

    @Test func missingScriptBlocksStartButNotToolChecksOrDependencyReview() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("removed-script")
        let approval = try await h.review(project)
        try Data(#"{"scripts":{"serve":"echo no-replacement"}}"#.utf8)
            .write(to: project.folderURL.appendingPathComponent("package.json"))
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        let ready = try await h.untilReady(project.id)
        #expect(ready.scriptAvailable == false)
        #expect(!h.workflow.canStart(projectID: project.id))
        #expect(h.workflow.start(projectID: project.id) == nil)
        #expect(h.workflow.canReviewDependencies(projectID: project.id))
        let install = try await review(project, in: h)
        h.workflow.declineDependencyInstall(projectID: project.id, approvalID: install.id)
        let draft = try await h.workflow.previewSettings(projectID: project.id)
        #expect(draft.scripts == ["serve"])
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        try await h.workflow.saveSettings(draft, script: "serve")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.untilReady(project.id)
        #expect(h.workflow.canStart(projectID: project.id))
    }

    @Test func missingExecutableInvalidatesReadyWithoutLaunchingOrInstalling() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(node)
        let project = try await h.add("missing-tool")
        let original = try await ready(project, in: h)
        let pair = original.pairing
        try FileManager.default.removeItem(at: pair.nodeExecutable)
        #expect(h.workflow.start(projectID: project.id) == nil)
        let refreshed = try await h.until(project.id) { state in
            switch state {
            case .attention, .missing: true
            default: false
            }
        }
        #expect(refreshed.readyProject == nil)
        #expect(!h.workflow.canStart(projectID: project.id))
        #expect(h.runner.output.buffer(for: project.id).isEmpty)
        #expect(await h.installs().isEmpty)
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
    }

    @Test func changedBundledNpmIsRejectedBeforeLaunchAndRefreshesReady() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(node)
        let project = try await h.add("changed-bundle")
        let original = try await ready(project, in: h)
        let pair = original.pairing
        await h.fixture.overrideVersion(for: pair.managerEntry.path, to: "11.0.3")

        _ = try #require(h.workflow.start(projectID: project.id))
        try await h.waitForRunToFinish(project.id)
        #expect(h.runner.state(for: project.id)?.phase == .failed)
        #expect(h.runner.output.buffer(for: project.id).isEmpty)
        #expect(await h.fixture.calls.allSatisfy { $0.folder != project.folderURL })
        let refreshed = try await h.untilReady(project.id)
        #expect(refreshed.pairing.manager.version == "11.0.3")
    }

    @Test(arguments: [false, true])
    func failedInstallIsRecordedOnlyIfTheCommandStarted(didStart: Bool) throws {
        let folder = FileManager.default.temporaryDirectory
        let scope = try WorkspaceScope(folder: folder, reservationRoot: folder.path, exclusive: false)
        let process = ProvisioningProcessResult(succeeded: false, stdout: "", stderr: "fixture error",
                                                terminationStatus: didStart ? 1 : -1, timedOut: false, didStart: didStart)
        let state = DependencyInstallCoordinator.State.finished(.init(process: process, cancelled: false,
                                                                   inputsChanged: false, scope: scope))
        #expect(state.completedResult == (didStart ? .failed : nil))
        #expect(state.presentation.status == (didStart ? "Last install failed" : "Install not started"))
        #expect(state.presentation.detail?.contains("rolled back") == didStart)
    }

    @Test func suspendedReviewKeepsTheProjectBusyUntilQuitJoinsIt() async throws {
        let gate = Gate()
        let h = try await Harness(dependencyBackend: { projects, store in
            DependencyInstall(projects: projects, select: { node, manager in
                let selection = try await store.withProjectInspection {
                    try await $0.preflight(node: node, manager: manager)
                }
                await gate.pause()
                return selection
            }, prepare: { _, _ in
                Issue.record("A cancelled review must not prepare an install")
                throw CancellationError()
            })
        })
        defer { gate.open(); h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(node)
        let project = try await h.add("suspended-review")
        let verified = try await ready(project, in: h)
        h.workflow.requestDependencyReview(projectID: project.id)
        try await gate.wait()
        #expect(!h.workflow.canChangeProject(projectID: project.id))
        #expect(!h.workflow.canReviewDependencies(projectID: project.id))
        #expect(h.workflow.start(projectID: project.id) == nil)
        h.workflow.requestSetup(projectID: project.id)
        #expect(h.workflow.states[project.id]?.readyProject === verified)

        h.workflow.beginTermination()
        guard case .cancelling = h.workflow.dependencyStates[project.id] else {
            Issue.record("Review must stay active while cancellation settles"); return
        }
        // Release the review only after Quit has yielded the main actor.
        Task { gate.open() }
        #expect(await h.workflow.cancelAndWait())
        guard case .cancelledBeforeStart = h.workflow.dependencyStates[project.id] else {
            Issue.record("A late review must not publish an approval after Quit"); return
        }
        h.workflow.resume()
        #expect(h.workflow.canReviewDependencies(projectID: project.id))
    }

    @Test func workflowPublishesDependencyChangesAndRefreshDeclinesOnlyPendingApproval() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(node)
        let project = try await h.add("review-observation")
        _ = try await ready(project, in: h)
        var changes = 0
        let subscription = h.workflow.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        let approval = try await review(project, in: h)
        #expect(changes >= 2) // Reviewing and approval, without changing tool state.
        #expect(!h.workflow.canStart(projectID: project.id))
        h.workflow.refresh(projectID: project.id)
        _ = try await h.untilReady(project.id)
        guard case .cancelledBeforeStart = h.workflow.dependencyStates[project.id] else {
            Issue.record("Refresh should dismiss the pending approval"); return
        }
        let next = try await review(project, in: h)
        h.workflow.declineDependencyInstall(projectID: project.id, approvalID: approval.id)
        #expect(!h.workflow.canStart(projectID: project.id))
        let beforeDecline = changes
        h.workflow.declineDependencyInstall(projectID: project.id, approvalID: next.id)
        #expect(changes > beforeDecline)
        #expect(h.workflow.canStart(projectID: project.id))
    }

    @Test func installCanAnswerAnUnterminatedPromptOnlyWhileRunning() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(node)
        let project = try await h.add("prompt")
        let pairing = try await ready(project, in: h).pairing
        try Data(#"""
            #!/bin/sh
            [ -t 0 ] || exit 1
            printf '\033[32mContinue?\033[0m'
            read -r answer && [ "$answer" = yes ]
            """#.utf8).write(to: pairing.nodeExecutable)
        let disclosure = try await review(project, in: h)
        let buffer = h.runner.output.buffer(for: project.id)
        #expect(h.workflow.dependencyStates[project.id]?.terminalInput == nil)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: disclosure.id)
        defer { h.workflow.cancelDependencyInstall(projectID: project.id) }
        try await until { buffer.entries.contains { $0.text == "Continue?" } }
        let input = try #require(h.workflow.dependencyStates[project.id]?.terminalInput)
        #expect(input.send(Data("yes\r".utf8)) == 4)
        try await until { if case .completed(.succeeded, _) = h.workflow.dependencyStates[project.id] { true } else { false } }
        #expect(!input.isAvailable)
        #expect(h.workflow.dependencyStates[project.id]?.terminalInput == nil)
        #expect(!buffer.entries.contains { $0.text.contains("yes") })
    }

    @Test func onlyDisplayedApprovalDispatchesAndRunDoesNotNeedHistory() async throws {
        var launches: [StructuredInvocation] = []
        let h = try await Harness(dependencyBackend: { projects, store in
            DependencyInstall(projects: projects, store: store, dispatch: { prepared, timeout, output in
                launches.append(prepared.prepared.invocation)
                return await prepared.run(timeout: timeout, onOutput: output)
            })
        })
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)) // Initialize the fake store context.
        try await h.fixture.addInstalled(node)
        let project = try await h.add("saved")
        let ready = try await ready(project, in: h)
        let pairing = ready.pairing
        try Data("""
            #!/bin/sh
            case "$*" in
                *"run -- dev"*) echo verified-run ;;
                *) printf '%s\\n' "$@"; /bin/pwd -P ;;
            esac
            """.utf8).write(to: pairing.nodeExecutable)
        _ = try #require(h.workflow.start(projectID: project.id))
        try await h.waitForRunToFinish(project.id)
        let output = h.runner.output.buffer(for: project.id)
        #expect(output.entries.contains { $0.text == "verified-run\n" })
        #expect(launches.isEmpty)

        let old = try await review(project, in: h)
        h.workflow.declineDependencyInstall(projectID: project.id, approvalID: old.id)
        let displayed = try await review(project, in: h)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: old.id)
        guard case .approval(let pending) = h.workflow.dependencyStates[project.id] else {
            Issue.record("Stale confirmation dismissed the current approval"); return
        }
        #expect(pending.id == displayed.id)
        #expect(launches.isEmpty)
        #expect(displayed.command.selection == pairing)
        #expect(displayed.folder == project.folderURL)
        #expect(!displayed.scope.exclusive)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: displayed.id)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: displayed.id)
        try await until { if case .completed(.succeeded, _) = h.workflow.dependencyStates[project.id] { true } else { false } }
        let launch = try #require(launches.first)
        #expect(launches.count == 1)
        #expect(launch.executable == displayed.command.executable)
        #expect(launch.arguments == displayed.command.arguments)
        #expect(launch.folder == displayed.folder)
        let installed = output.entries
        #expect(installed.filter { $0.stream == nil }.map(\.text) == ["[RUN] npm run dev\n", "[INSTALL] npm install\n"])
        #expect(installed.filter { $0.text == "verified-run\n" }.count == 1)
        #expect(installed.last?.text == NSString.path(withComponents: displayed.scope.target.path) + "\n")
        _ = try await h.untilReady(project.id)
        _ = try #require(h.workflow.start(projectID: project.id))
        try await h.waitForRunToFinish(project.id)
        #expect(Array(output.entries.prefix(installed.count)) == installed)
        #expect(output.entries.dropFirst(installed.count).map(\.text) == ["[RUN] npm run dev\n", "verified-run\n"])
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions == project.guidedVersions)
        #expect(entries(in: h.journal)?.isEmpty == true)

        let url = DependencyInstallHistory.fileURL(settingsURL: h.projects.settingsURL)
        let historyBytes = try Data(contentsOf: url)
        func reopen() -> ProjectWorkflow {
            ProjectWorkflow(projects: ProjectStore(settingsURL: h.projects.settingsURL), runner: h.runner, store: h.store)
        }
        let reopened = reopen()
        let record = try #require(reopened.lastDependencyInstall(projectID: project.id))
        #expect(record.result == .succeeded)
        #expect(record.finishedAt <= Date())
        #expect(reopened.dependencyStates.isEmpty)
        #expect(ProjectRunner(journal: h.journal).output.buffer(for: project.id).isEmpty)
        let result = h.workflow.dependencyStates[project.id]?.completedResult
        let run = h.runner.state(for: project.id)
        output.clear()
        #expect(output.isEmpty)
        #expect(h.workflow.dependencyStates[project.id]?.completedResult == result)
        #expect(h.runner.state(for: project.id) == run)
        #expect(!String(decoding: historyBytes, as: UTF8.self).contains("install"))
        await reopened.openSelectedProject(projectID: project.id)
        #expect(launches.count == 1)
        #expect(h.runner.activeProjectIDs.isEmpty)
        #expect(await h.installs().isEmpty)

        let declined = try await review(project, in: h)
        h.workflow.declineDependencyInstall(projectID: project.id, approvalID: declined.id)
        #expect(h.workflow.lastDependencyInstall(projectID: project.id) == nil)
        #expect(reopen().lastDependencyInstall(projectID: project.id) == record)

        let stale = try await review(project, in: h)
        try Data().write(to: project.folderURL.appendingPathComponent(".npmrc"))
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: stale.id)
        try await until { if case .notStarted = h.workflow.dependencyStates[project.id] { true } else { false } }
        _ = try await h.untilReady(project.id)
        #expect(launches.count == 1)
        #expect(reopen().lastDependencyInstall(projectID: project.id) == record)
        try FileManager.default.removeItem(at: project.folderURL.appendingPathComponent(".npmrc"))

        // The fake provider still reports the expected versions, but the finite
        // runner cannot spawn an executable with a nonexistent interpreter.
        try Data("#!/nonexistent/dev-manager-test-interpreter\n".utf8).write(to: pairing.nodeExecutable)
        let noSpawn = try await review(project, in: h)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: noSpawn.id)
        try await until { if case .notStarted = h.workflow.dependencyStates[project.id] { true } else { false } }
        let failedLaunch = try #require(h.workflow.dependencyStates[project.id])
        #expect(failedLaunch.presentation.status == "Install not started")
        #expect(failedLaunch.presentation.detail?.contains("rolled back") == false)
        #expect(failedLaunch.completedResult == nil)
        #expect(launches.count == 2)
        #expect(try Data(contentsOf: url) == historyBytes)
        #expect(reopen().lastDependencyInstall(projectID: project.id) == record)
        #expect(entries(in: h.journal)?.isEmpty == true)
        _ = try await h.untilReady(project.id)
        try h.workflow.removeProject(project)
        #expect(reopen().lastDependencyInstall(projectID: project.id) == nil)
    }

    @Test(arguments: [false, true])
    func aliasConflictsInBothDirectionsAndPendingCancelNeverDispatches(workspace: Bool) async throws {
        let active = Gate()
        var launches = 0
        let h = try await Harness(dependencyBackend: { projects, store in
            DependencyInstall(projects: projects, store: store, dispatch: { prepared, _, output in
                launches += 1
                output?(.stdout, Data("active install".utf8))
                output?(.stderr, Data(repeating: 0x78, count: 70 * 1024))
                await active.pause()
                output?(.stdout, Data("after clear\n".utf8))
                try? prepared.prepared.removeLaunchDirectory()
                return .init(succeeded: true, stdout: "", stderr: "", terminationStatus: 0, timedOut: false, didStart: true)
            })
        })
        defer { active.open(); h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)) // Initialize the fake store context.
        try await h.fixture.addInstalled(node)
        let root = try h.folder("workspace", extra: workspace ? ",\"workspaces\":[\"**\",\"!internal\"]" : "")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        let target = root.appendingPathComponent("app")
        let peer = root.appendingPathComponent("peer")
        for path in [target, peer] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            try Data(#"{"scripts":{"dev":"false"}}"#.utf8).write(to: path.appendingPathComponent("package.json"))
        }
        let alias = h.fixture.base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: peer)
        let peerProject = try h.projects.addProject(folderURL: alias, guidedScript: "dev", selection: testVersions())
        let guided = try h.projects.addProject(folderURL: target, guidedScript: "dev", selection: testVersions())
        _ = try await ready(guided, in: h)
        let peerPairing = try await ready(peerProject, in: h).pairing
        try Data("#!/bin/sh\nexec /bin/sleep 20\n".utf8).write(to: peerPairing.nodeExecutable)
        let displayed = try await review(guided, in: h)
        #expect(!displayed.scope.exclusive)
        _ = try #require(h.workflow.start(projectID: peerProject.id)) // owns scope before its launch task executes
        h.workflow.confirmDependencyInstall(projectID: guided.id, approvalID: displayed.id)
        guard case .notStarted(let conflict) = h.workflow.dependencyStates[guided.id] else {
            Issue.record("Expected a workspace conflict"); return
        }
        #expect(conflict.contains("overlap"))
        let secondReview = try await review(guided, in: h)
        try await until { h.runner.state(for: peerProject.id)?.phase == .running }
        h.workflow.confirmDependencyInstall(projectID: guided.id, approvalID: secondReview.id)
        guard case .notStarted(let repeatedConflict) = h.workflow.dependencyStates[guided.id] else {
            Issue.record("Expected another workspace conflict"); return
        }
        #expect(repeatedConflict == conflict)
        h.runner.stop(projectID: peerProject.id)
        try await h.waitForRunToFinish(peerProject.id)

        let next = try await review(guided, in: h)
        h.workflow.confirmDependencyInstall(projectID: guided.id, approvalID: next.id)
        guard case .preparing = h.workflow.dependencyStates[guided.id] else { Issue.record("Expected preparation"); return }
        #expect(h.workflow.start(projectID: peerProject.id) == nil)
        #expect(!h.workflow.canChangeProject(projectID: guided.id))
        h.workflow.cancelDependencyInstall(projectID: guided.id)
        try await until { if case .cancelledBeforeStart = h.workflow.dependencyStates[guided.id] { true } else { false } }
        #expect(h.workflow.dependencyStates[guided.id]?.presentation.detail == nil)
        #expect(launches == 0)
        _ = try await h.untilReady(guided.id)

        let unrelated = try await h.add("unrelated")
        let pairing = try await ready(unrelated, in: h).pairing
        try Data("#!/bin/sh\necho unrelated-run\n".utf8).write(to: pairing.nodeExecutable)
        let final = try await review(guided, in: h)
        h.workflow.confirmDependencyInstall(projectID: guided.id, approvalID: final.id)
        try await active.wait()
        #expect(h.workflow.start(projectID: peerProject.id) == nil)
        let liveOutput = h.runner.output.buffer(for: guided.id)
        try await until { liveOutput.entries.contains { $0.stream == .stderr } }
        #expect(liveOutput.entries.contains { $0.text == "active install" })
        #expect(liveOutput.entries.first { $0.stream == .stderr }?.text.utf8.count == 64 * 1024)
        liveOutput.clear()
        _ = try #require(h.workflow.start(projectID: unrelated.id))
        try await h.waitForRunToFinish(unrelated.id)
        #expect(h.runner.output.buffer(for: unrelated.id).entries.contains { $0.text == "unrelated-run\n" })
        #expect(liveOutput.isEmpty)
        h.workflow.cancelDependencyInstall(projectID: guided.id)
        active.open()
        try await until { h.workflow.dependencyStates[guided.id]?.completedResult == .cancelled }
        #expect(h.workflow.dependencyStates[guided.id]?.presentation.detail?.contains("rolled back") == true)
        #expect(liveOutput.entries.map(\.text) == ["after clear\n"])
        #expect(entries(in: h.journal)?.isEmpty == true)
    }

    @Test(arguments: [false, true]) func inputChangesInvalidateApprovalButNotSuccessfulExit(duringDispatch: Bool) async throws {
        let gate = Gate()
        var launches = 0
        let h = try await Harness(dependencyBackend: { projects, store in
            DependencyInstall(projects: projects, select: { node, manager in
                try await store.withProjectInspection { try await $0.preflight(node: node, manager: manager) }
            }, prepare: { review, target in
                if !duringDispatch { await gate.pause() }
                return try await store.withProjectInspection {
                    try await $0.prepareDependencyInstall(review.command, registeredFolder: review.folder, target: target)
                }
            }, dispatch: { prepared, _, _ in
                launches += 1
                await gate.pause()
                try? prepared.prepared.removeLaunchDirectory()
                return .init(succeeded: true, stdout: "", stderr: "", terminationStatus: 0, timedOut: false, didStart: true)
            })
        })
        defer { gate.open(); h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)) // Initialize the fake store context.
        try await h.fixture.addInstalled(node)
        let project = try await h.add("changing")
        _ = try await ready(project, in: h)
        let stale = try await review(project, in: h)
        try Data(#"{"scripts":{"dev":"touch marker"},"workspaces":["apps/**"]}"#.utf8)
            .write(to: project.folderURL.appendingPathComponent("package.json"))
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: stale.id)
        // The one-shot approval reserves the workspace before yielding for the
        // fingerprint scan. Stale inputs must clear it without dispatching.
        #expect(entries(in: h.journal)?.count == 1)
        try await until { if case .notStarted = h.workflow.dependencyStates[project.id] { true } else { false } }
        #expect(launches == 0)
        #expect(entries(in: h.journal)?.isEmpty == true)
        _ = try await h.untilReady(project.id)
        let current = try await review(project, in: h)
        #expect(!current.scope.exclusive && !stale.scope.exclusive)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: current.id)
        try await gate.wait()
        try Data(#"{"scripts":{"other":"false"}}"#.utf8).write(to: project.folderURL.appendingPathComponent("package.json"))
        gate.open()
        try await until {
            switch h.workflow.dependencyStates[project.id] {
            case .completed(.succeeded, let message): duringDispatch && message.contains("inputs changed")
            case .notStarted: !duringDispatch
            default: false
            }
        }
        let refreshed = try await h.untilReady(project.id)
        let history = ProjectWorkflow(projects: h.projects, runner: h.runner, store: nil)
        #expect(history.lastDependencyInstall(projectID: project.id)?.result == (duringDispatch ? .succeeded : nil))
        #expect(launches == (duringDispatch ? 1 : 0))
        #expect(refreshed.pairing.node == node)
        #expect(refreshed.scriptAvailable == false)
        #expect(entries(in: h.journal)?.isEmpty == true)
    }

    @Test(arguments: [false, true]) func quitJoinsBeforeRecoveryAndUncertainScopeSurvivesRelaunch(uncertain: Bool) async throws {
        let active = Gate()
        let h = try await Harness(dependencyBackend: { projects, store in
            DependencyInstall(projects: projects, store: store, dispatch: { prepared, _, _ in
                await active.pause()
                #expect(Task.isCancelled)
                try? prepared.prepared.removeLaunchDirectory()
                return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false,
                             cancelled: true, cleanupUnconfirmed: uncertain, didStart: true)
            })
        })
        defer { active.open(); h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)) // Initialize the fake store context.
        try await h.fixture.addInstalled(node)
        let project = try await h.add("quit-install")
        _ = try await ready(project, in: h)
        let displayed = try await review(project, in: h)
        h.workflow.confirmDependencyInstall(projectID: project.id, approvalID: displayed.id)
        try await active.wait()
        #expect(h.runner.beginTermination())
        let stopped = await prepareForApplicationTermination(loginCoordinator: nil, workflow: h.workflow, recoverProjects: {
            #expect(entries(in: h.journal)?.isEmpty == !uncertain)
            #expect(h.workflow.ownedProjectIDs.contains(project.id) == uncertain)
            return await h.runner.finishStoppingRuns()
        }) {
            if case .cancelling = h.workflow.dependencyStates[project.id] {
                #expect(h.workflow.dependencyStates[project.id]?.terminalInput == nil)
            } else {
                Issue.record("Expected cancellation in progress")
            }
            #expect(entries(in: h.journal)?.count == 1)
            active.open()
            return await h.runner.stopLiveRuns()
        }
        #expect(stopped == !uncertain)
        h.runner.finishTermination(success: stopped)
        let reopened = ProjectRunner(journal: h.journal)
        await reopened.recoverStaleRuns()
        #expect(reopened.canStart(projectID: project.id) == !uncertain)
        #expect((reopened.recoveryIssue != nil) == uncertain)
        #expect(reopened.canRemove(projectID: project.id) == !uncertain)
        let history = ProjectWorkflow(projects: h.projects, runner: reopened, store: nil)
        #expect(history.lastDependencyInstall(projectID: project.id)?.result == (uncertain ? nil : .cancelled))
        if uncertain {
            guard case .unresolved(_, let retained) = h.workflow.dependencyStates[project.id] else {
                Issue.record("Expected retained install scope"); return
            }
            #expect(retained == entries(in: h.journal)?.first?.scope)
            #expect(!h.workflow.canChangeProject(projectID: project.id))
        }
    }

    private func entries(in journal: RunJournal) -> [RunJournalEntry]? {
        guard FileManager.default.fileExists(atPath: journal.url.path) else { return [] }
        return try? JSONDecoder().decode([RunJournalEntry].self, from: Data(contentsOf: journal.url))
    }

    private func ready(_ project: Project, in h: Harness) async throws -> VerifiedProject {
        h.workflow.refresh(projectID: project.id)
        return try await h.untilReady(project.id)
    }

    private func review(_ project: Project, in h: Harness) async throws -> DependencyInstallCoordinator.Disclosure {
        h.workflow.requestDependencyReview(projectID: project.id)
        try await until { if case .approval = h.workflow.dependencyStates[project.id] { true } else { false } }
        guard case .approval(let disclosure) = h.workflow.dependencyStates[project.id] else { throw ManagedStoreError.stale }
        return disclosure
    }

    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready())
    }
}
