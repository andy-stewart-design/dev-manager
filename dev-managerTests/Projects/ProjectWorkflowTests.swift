import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ProjectWorkflowTests {
    typealias ToolFixture = ManagedToolchainTests.Fixture

    private let node = ManagedToolchain.Pin(tool: .node, version: "24.2.0")!
    private let npm = ManagedToolchain.Pin(tool: .npm, version: "11.9.0")!

    @Test func stagedDraftIsDeclarativeAndWritesGuidedAtomically() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("draft", selector: ">=24 <25")
        var draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.selection == nil)
        draft.nodeVersion = "24"
        #expect(draft.scripts == ["dev"])
        #expect(draft.suggestedScript == "dev")
        #expect(h.projects.projects.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.projects.settingsURL.path))
        #expect(await h.fixture.calls.isEmpty)
        await #expect(throws: ManagedStoreError.stale) { try await h.workflow.save(draft, guidedScript: "start") }
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        #expect(ProjectStore(settingsURL: h.projects.settingsURL).projects == [project])
        #expect(project.guidedScript == "dev")
        #expect(project.guidedVersions == draft.selection)
        #expect(await h.fixture.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("marker").path))
    }

    @Test func scriptlessProjectCanSetUpAndReviewInstallButCannotStart() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setLatest("24.2.0")
        let folder = try h.folder("scriptless", selector: "24")
        let manifest = folder.appendingPathComponent("package.json")
        try Data(#"{"name":"scriptless"}"#.utf8).write(to: manifest)
        let draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.canRegister)
        #expect(draft.suggestedScript == nil)
        let project = try await h.workflow.save(draft, guidedScript: nil)
        #expect(project.isGuided)
        #expect(project.guidedScript == nil)
        #expect(await h.installs().isEmpty)

        let setupApproval = try await h.review(project)
        #expect(await h.installs().isEmpty)
        h.workflow.confirmSetup(projectID: project.id, approvalID: setupApproval)
        let ready = try await h.untilReady(project.id)
        #expect(ready.scriptAvailable == false)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == node)
        #expect(h.workflow.start(projectID: project.id) == nil)

        #expect(h.workflow.canReviewDependencies(projectID: project.id))
        h.workflow.requestDependencyReview(projectID: project.id)
        let deadline = ContinuousClock.now + .seconds(4)
        while case .reviewing = h.workflow.dependencyStates[project.id], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .approval(let disclosure) = h.workflow.dependencyStates[project.id] else {
            Issue.record("Expected dependency approval"); return
        }
        h.workflow.declineDependencyInstall(projectID: project.id, approvalID: disclosure.id)
        #expect(h.runner.activeProjectIDs.isEmpty)

        try Data(#"{"scripts":{"dev":"false"}}"#.utf8).write(to: manifest)
        let withScript = try await h.workflow.previewSettings(projectID: project.id)
        try await h.workflow.saveSettings(withScript, script: "dev")
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedScript == "dev")
        let withoutScript = try await h.workflow.previewSettings(projectID: project.id)
        try await h.workflow.saveSettings(withoutScript, script: nil)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedScript == nil)
    }

    @Test func dashboardSeedAndSettingsRoundTripStayAdvisory() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let initial = try await h.add("project")
        guard case .unchecked = h.workflow.states[initial.id] else { Issue.record("Expected .unchecked"); return }
        #expect(h.workflow.states[initial.id]?.readyProject == nil)

        let reopened = ProjectWorkflow(projects: h.projects, runner: h.runner, store: nil)
        await reopened.seedIfNeeded(projectID: initial.id)
        #expect(reopened.states[initial.id]?.summary?.versions == initial.guidedVersions)
        guard case .unchecked = reopened.states[initial.id] else { Issue.record("Expected .unchecked"); return }

        try Data(#"{"scripts":{"dev":"false","start":"false"}}"#.utf8)
            .write(to: initial.folderURL.appendingPathComponent("package.json"))
        let settings = try await h.workflow.previewSettings(projectID: initial.id)
        try await h.workflow.saveSettings(settings, script: "start")
        #expect(h.projects.currentProjectForLaunch(initial.id)?.guidedScript == "start")
        guard case .unchecked = h.workflow.states[initial.id] else { Issue.record("Expected .unchecked"); return }
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func selectedReopenVerifiesSavedToolsOfflineOnceDespiteCorruptHistory() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let versions = try testVersions()
        let selected = try h.projects.addProject(folderURL: h.folder("selected", selector: nil), guidedScript: "dev", selection: versions)
        let other = try await h.add("other")
        let url = DependencyInstallHistory.fileURL(settingsURL: h.projects.settingsURL)
        try Data("{invalid".utf8).write(to: url)
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)) // Initialize the fake store context.
        try await h.fixture.addInstalled(node)
        let before = await h.fixture.calls.count

        let projects = ProjectStore(settingsURL: h.projects.settingsURL)
        let reopened = ProjectWorkflow(projects: projects, runner: h.runner, store: h.store)
        reopened.warmInstalledVersions()
        await reopened.openSelectedProject(projectID: selected.id)
        guard case .ready = reopened.states[selected.id] else { Issue.record("Expected .ready"); return }
        #expect(reopened.states[selected.id]?.readyProject?.pairing.node == node)
        #expect(reopened.states[other.id] == nil)
        #expect(reopened.lastDependencyInstall(projectID: selected.id) == nil)
        #expect(reopened.dependencyStates.isEmpty)
        #expect(h.runner.activeProjectIDs.isEmpty)
        let calls = await h.fixture.calls
        #expect(calls.dropFirst(before).contains { $0.arguments == ["--version"] && $0.executable.lastPathComponent == "node" })
        #expect(calls.dropFirst(before).allSatisfy { $0.environment["MISE_OFFLINE"] != "0" })
        await reopened.openSelectedProject(projectID: selected.id)
        #expect(await h.fixture.calls.count == calls.count)

        try await h.fixture.removeInstalled(node)
        let nextSession = ProjectWorkflow(projects: projects, runner: h.runner, store: h.store)
        await nextSession.openSelectedProject(projectID: selected.id)
        guard case .missing = nextSession.states[selected.id] else { Issue.record("Expected .missing"); return }
        #expect(nextSession.states[selected.id]?.readyProject == nil)
        #expect(projects.currentProjectForLaunch(selected.id) == selected)
        #expect(await h.installs().isEmpty)
        #expect(await h.fixture.cliCalls.dropFirst().allSatisfy { !["latest", "ls-remote", "install"].contains($0[0]) })
    }

    @Test func quitDiscardsApprovalBeforeAwaitAndVetoResumesWorkflowAndStore() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("quit")
        let oldApproval = try await h.review(project)
        let quit = await prepareForApplicationTermination(loginCoordinator: nil, workflow: h.workflow) {
            guard case .cancelled = h.workflow.states[project.id] else { Issue.record("Expected .cancelled"); return false }
            #expect(!h.workflow.canChangeProject(projectID: project.id))
            h.workflow.requestSetup(projectID: project.id)
            h.workflow.confirmSetup(projectID: project.id, approvalID: oldApproval)
            return false
        }
        #expect(!quit)
        #expect(h.workflow.canChangeProject(projectID: project.id))
        let newApproval = try await h.review(project)
        #expect(newApproval != oldApproval)
        #expect(await h.installs().isEmpty)
    }

    @Test func approvedSetupHandsOffToGuidedRunInSelectedWorkspacePackage() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let root = try h.folder("workspace", extra: ",\"workspaces\":[\"packages/*\"]")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        let folder = root.appendingPathComponent("packages/app", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"scripts":{"dev":"not executed by the fake runtime"}}"#.utf8)
            .write(to: folder.appendingPathComponent("package.json"))
        let draft = try await h.workflow.previewAdd(folder: folder)
        let workspace = try #require(draft.inspection.metadata.repository?.folder)
        #expect(URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id) { if case .missing = $0 { true } else { false } }

        #expect(h.workflow.start(projectID: project.id) == nil)
        #expect(h.runner.state(for: project.id) == nil)
        #expect(await h.installs().isEmpty)

        let approval = try await h.review(project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        let ready = try await h.untilReady(project.id)
        let node = ready.pairing.nodeExecutable
        // Fixture preflights return fake version output. A local stub lets the real
        // runner prove cwd and argument handoff without launching any real tool.
        try Data("""
            #!/bin/sh
            while [ "$#" -gt 3 ]; do shift; done
            [ "$1" = run ] && [ "$2" = -- ] && [ "$3" = dev ] || exit 1
            printf 'guided-fixture-ok\\n'
            /bin/pwd -P

            """.utf8).write(to: node)
        _ = try #require(h.workflow.start(projectID: project.id))
        try await h.waitForRunToFinish(project.id)
        let output = h.runner.output.buffer(for: project.id).entries.map(\.text).joined()
        #expect(output.contains("guided-fixture-ok"))
        #expect(output.contains(folder.resolvingSymlinksInPath().path))
        #expect(await h.installs() == ["core:node@24.2.0"])
    }

    @Test func unsupportedManagerRequiresExplicitChoice() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("unsupported", extra: #","packageManager":"yarn@4.0.0""#)
        var draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.selection == nil)
        await #expect(throws: ManagedStoreError.stale) { try await h.workflow.save(draft, guidedScript: "dev") }
        draft.managerTool = .npm
        draft.managerVersion = "bundled"
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        #expect(project.guidedVersions?.manager == .bundledNpm)
    }

    @Test(arguments: [nil, "{invalid",
                      #"{"scripts":{"dev":" "}}"#] as [String?])
    func unavailableStartScriptCannotBeSaved(manifest: String?) async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = h.fixture.base.appendingPathComponent("unsupported", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let manifest { try Data(manifest.utf8).write(to: folder.appendingPathComponent("package.json")) }
        let draft = try await h.workflow.previewAdd(folder: folder)
        #expect(!draft.scripts.contains("dev"))
        if !draft.inspection.metadata.recognized {
            #expect(!draft.canRegister)
            await #expect(throws: ManagedStoreError.stale) { try await h.workflow.save(draft, guidedScript: nil) }
            #expect(throws: ProjectStoreError.invalidFormat) { try h.projects.addProject(folderURL: folder, guidedScript: nil, selection: testVersions()) }
        }
        await #expect(throws: ManagedStoreError.stale) { try await h.workflow.save(draft, guidedScript: "dev") }
        #expect(throws: ProjectStoreError.invalidFormat) { try h.projects.addProject(folderURL: folder, guidedScript: "dev", selection: testVersions()) }
        #expect(h.projects.projects.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.projects.settingsURL.path))
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func oldRegistrationStaysInertUntilRemovedAndAddedAgain() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("old")
        let manifestURL = folder.appendingPathComponent("package.json")
        let manifest = try Data(contentsOf: manifestURL)
        let id = UUID()
        let bytes = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "projects": [
            ["id": id.uuidString, "folderPath": folder.path, "command": "printf obsolete"]
        ]])
        try bytes.write(to: h.projects.settingsURL)
        let projects = ProjectStore(settingsURL: h.projects.settingsURL)
        let workflow = ProjectWorkflow(projects: projects, runner: h.runner, store: h.store)
        let old = try #require(projects.currentProjectForLaunch(id))
        #expect(old.id == id && old.folderPath == folder.path)
        #expect(old.guidedScript == nil && old.commandSummary == "Needs attention")
        await workflow.openSelectedProject(projectID: id)
        workflow.requestSetup(projectID: id)
        workflow.requestDependencyReview(projectID: id)
        #expect(workflow.states[id] == nil && workflow.dependencyStates[id] == nil)
        await #expect(throws: (any Error).self) { try await workflow.previewSettings(projectID: id) }
        #expect(try Data(contentsOf: projects.settingsURL) == bytes)
        #expect(await h.fixture.calls.isEmpty)

        try workflow.removeProject(old)
        #expect(try Data(contentsOf: manifestURL) == manifest)
        let draft = try await workflow.previewAdd(folder: folder)
        let project = try await workflow.save(draft, guidedScript: "dev")
        #expect(project.id != id && project.folderPath == folder.standardizedFileURL.path)
        guard case .unchecked = workflow.states[project.id] else { Issue.record("Expected .unchecked"); return }
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func replacedFolderRequiresFreshPreviewAndStillUsesDevelopmentSetupRoute() async throws {
        let h = try await Harness(providerReady: false)
        defer { h.fixture.remove() }
        let folder = try h.folder("target")
        let stale = try await h.workflow.previewAdd(folder: folder)
        try FileManager.default.moveItem(at: folder, to: h.fixture.base.appendingPathComponent("original"))
        _ = try h.folder("target")
        await #expect(throws: ManagedStoreError.stale) { try await h.workflow.save(stale, guidedScript: "dev") }
        #expect(h.projects.projects.isEmpty)
        let current = try await h.workflow.previewAdd(folder: folder)
        let project = try await h.workflow.save(current, guidedScript: "dev")
        h.workflow.requestSetup(projectID: project.id)
        _ = try await h.until(project.id) { if case .developmentSetup = $0 { true } else { false } }
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func discoveryIsExplicitAndExactApprovalIsSingleUseAndReusable() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setLatest("24.10.0")
        let project = try await h.add("first", selector: "24")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id) { if case .deferred = $0 { true } else { false } }
        #expect(await h.fixture.cliCalls.allSatisfy { $0[0] != "ls-remote" && $0[0] != "latest" })
        h.workflow.requestSetup(projectID: project.id)
        h.workflow.requestSetup(projectID: project.id)
        let (id, summary) = try await h.untilApproval(project.id)
        let selected = try #require(summary.versions.node)
        #expect(selected.version == "24.10.0")
        #expect(summary.missing == [selected])
        #expect(await h.fixture.cliCalls.filter { $0[0] == "latest" }.count == 1)
        #expect(await h.installs().isEmpty)
        h.workflow.confirmSetup(projectID: project.id, approvalID: UUID())
        #expect(try await h.untilApproval(project.id).id == id)
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let ready = try await h.untilReady(project.id)
        #expect(ready.pairing.manager.version == "11.0.2")
        #expect(ready.pairing.bundledNpm == true)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == selected)
        let second = try await h.add("second", selector: selected.version)
        h.workflow.requestSetup(projectID: second.id)
        let reuse = try await h.untilReady(second.id)
        #expect(reuse.pairing.node == selected)
        #expect(await h.installs() == ["core:node@24.10.0"])
    }

    @Test func resolvesDeferredNodeBeforeQueryingManager() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setLatest("24.10.0")
        let folder = try h.folder("pnpm", selector: "24", extra: ",\"engines\":{\"pnpm\":\"^11\"}")
        try Data().write(to: folder.appendingPathComponent("pnpm-lock.yaml"))
        let draft = try await h.workflow.previewAdd(folder: folder)
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id) { if case .deferred = $0 { true } else { false } }
        #expect(await h.fixture.cliCalls.isEmpty)
        let review = try await h.review(project)
        let summary = try #require(h.workflow.states[project.id]?.summary)
        #expect(Set(summary.missing.map(\.name)) == ["node@24.10.0", "pnpm@12.1.0"])
        #expect(await h.fixture.cliCalls.filter { $0[0] == "latest" }.map { $0[1] } == ["core:node@24", "aqua:pnpm/pnpm@12"])
        #expect(await h.installs().isEmpty)
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: review)
        _ = try await h.untilReady(project.id)
        let saved = h.projects.currentProjectForLaunch(project.id)?.guidedVersions
        #expect(saved?.node?.version == "24.10.0")
        #expect(saved?.managerChoice.value == "12.1.0")
    }

    @Test func deferredLTSRequiresSetupAndIsSavedOnlyOnConfirmation() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setLatest("24.10.0")
        let folder = try h.folder("lts", selector: nil)
        let project = try await h.workflow.save(await h.workflow.previewAdd(folder: folder), guidedScript: "dev")
        #expect(h.workflow.start(projectID: project.id) == nil)
        #expect(h.runner.state(for: project.id) == nil)
        #expect(await h.fixture.calls.isEmpty)
        let review = try await h.review(project)
        #expect(await h.fixture.cliCalls.filter { ["latest", "ls-remote"].contains($0[0]) } == [["latest", "core:node@lts"]])
        let selected = try #require(h.workflow.states[project.id]?.summary?.versions.node)
        #expect(selected.version == "24.10.0")
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: review)
        _ = try await h.untilReady(project.id)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == selected)
    }

    @Test func settingsCanOverrideExactDeclarationsAndRememberChoicesOffline() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("override", selector: "22.1.0", extra: #", "packageManager":"pnpm@11.4.0","engines":{"node":"<23"}"#)
        var draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.managerTool == .pnpm)
        draft.nodeVersion = "24.2.0"
        draft.managerTool = .npm
        draft.managerVersion = "11.9.0"
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        #expect(project.guidedVersions?.manager == .exact(npm))
        let reopened = ProjectStore(settingsURL: h.projects.settingsURL)
        #expect(reopened.projects == [project])
        try Data("26".utf8).write(to: folder.appendingPathComponent(".node-version"))
        var settings = try await h.workflow.previewSettings(projectID: project.id)
        #expect(settings.selection == project.guidedVersions)
        #expect(settings.suggestions.node?.value == "26")
        settings.managerVersion = "bundled"
        try await h.workflow.saveSettings(settings, script: "dev")
        await #expect(throws: ManagedStoreError.stale) { try await h.workflow.saveSettings(settings, script: "dev") }
        #expect(await h.fixture.calls.isEmpty)
        let approval = try await h.review(project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        let ready = try await h.untilReady(project.id)
        #expect(ready.pairing.node == node)
        #expect(ready.pairing.bundledNpm == true)
    }

    @Test func alreadyInstalledReleaseStillRequiresConfirmation() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(node)
        h.workflow.warmInstalledVersions()
        let folder = try h.folder("pending", selector: nil)
        let draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.inventory.installedVersions(for: .node) == [node])
        #expect(draft.selection?.nodeChoice == .lts)
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        let declined = try await h.review(project)
        #expect(h.workflow.states[project.id]?.summary?.missing.isEmpty == true)
        h.workflow.declineSetup(projectID: project.id, approvalID: declined)
        #expect(h.workflow.states[project.id]?.summary?.versions.nodeChoice == .lts)
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        let approval = try await h.review(project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        _ = try await h.untilReady(project.id)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == node)
        #expect(await h.installs().isEmpty)
    }

    @Test func emptyLookupLeavesPendingChoiceAndOffersManualSelection() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setLatest("")
        let project = try await h.add("offline", selector: nil)
        h.workflow.requestSetup(projectID: project.id)
        _ = try await h.until(project.id) { if case .attention = $0 { true } else { false } }
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        var draft = try await h.workflow.previewSettings(projectID: project.id)
        draft.nodeVersion = node.version
        try await h.workflow.saveSettings(draft, script: "dev")
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == node)
        #expect(await h.installs().isEmpty)
    }

    @Test(arguments: [false, true])
    func setupOwnsConfirmationScanUntilCancellationOrExternalEditSettles(cancel: Bool) async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("pending-confirmation", selector: nil)
        let approval = try await h.review(project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        #expect(h.workflow.ownedProjectIDs.contains(project.id))
        #expect(!h.workflow.canChangeProject(projectID: project.id))
        #expect(h.projects.currentProjectForLaunch(project.id) == project)

        // Do this on the same main-actor turn, before the confirmation task can commit.
        if cancel {
            h.workflow.beginTermination()
            #expect(h.workflow.ownedProjectIDs.contains(project.id))
            #expect(await h.workflow.cancelAndWait())
            guard case .cancelled = h.workflow.states[project.id] else {
                Issue.record("Cancelled confirmation published a result"); return
            }
        } else {
            let external = Data("external edit".utf8)
            try external.write(to: h.projects.settingsURL)
            _ = try await h.until(project.id) { if case .attention = $0 { true } else { false } }
            #expect(try Data(contentsOf: h.projects.settingsURL) == external)
        }
        #expect(!h.workflow.ownedProjectIDs.contains(project.id))
        #expect(h.projects.projects == [project])
        #expect(await h.installs().isEmpty)
    }

    @Test func failedConfirmationSaveCannotQueueInstall() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("pending", selector: nil)
        let approval = try await h.review(project)
        try Data("external edit".utf8).write(to: h.projects.settingsURL)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        #expect(h.projects.projects == [project])
        #expect(await h.installs().isEmpty)
        guard case .attention = h.workflow.states[project.id] else { Issue.record("Expected failed save to end approval"); return }
    }

    @Test func twoQueuedApprovalsReuseSameExactPinBeforeReadinessIsCredited() async throws {
        let gate = Gate()
        let h = try await Harness(beforeInstall: { _ in await gate.pause(); return nil })
        defer { gate.open(); h.fixture.remove() }
        let first = try await h.add("first")
        let second = try await h.add("second")
        try Data(#"{"scripts":{"dev":"touch marker","start":"false"}}"#.utf8)
            .write(to: first.folderURL.appendingPathComponent("package.json"))
        let firstReview = try await h.review(first)
        let secondReview = try await h.review(second)
        h.workflow.confirmSetup(projectID: first.id, approvalID: firstReview)
        try await gate.wait()
        h.workflow.confirmSetup(projectID: second.id, approvalID: secondReview)
        _ = try await h.until(second.id) { if case .waiting = $0 { true } else { false } }
        gate.open()
        _ = try await h.untilReady(first.id)
        _ = try await h.untilReady(second.id)
        #expect(await h.installs() == ["core:node@24.2.0"])
    }

    @Test func dismissingReviewDoesNotAffectReplacementOrQueuedInstall() async throws {
        let gate = Gate()
        let h = try await Harness(beforeInstall: { _ in await gate.pause(); return nil })
        defer { gate.open(); h.fixture.remove() }
        let first = try await h.add("first")
        let second = try await h.add("second")
        let firstReview = try await h.review(first)
        let dismissed = try await h.review(second)
        h.workflow.declineSetup(projectID: second.id, approvalID: dismissed)
        guard case .cancelled = h.workflow.states[second.id] else { Issue.record("Expected .cancelled"); return }
        let replacement = try await h.review(second)
        #expect(replacement != dismissed)
        h.workflow.declineSetup(projectID: second.id, approvalID: dismissed)
        #expect(try await h.untilApproval(second.id).id == replacement)
        #expect(await h.installs().isEmpty)
        h.workflow.confirmSetup(projectID: first.id, approvalID: firstReview)
        try await gate.wait()
        h.workflow.confirmSetup(projectID: second.id, approvalID: replacement)
        _ = try await h.until(second.id) { if case .waiting = $0 { true } else { false } }
        h.workflow.declineSetup(projectID: second.id, approvalID: replacement)
        gate.open()
        _ = try await h.untilReady(second.id)
    }

    @Test func hintOnlyEditDoesNotChangeDisplayedApproval() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("first")
        let id = try await h.review(project)
        try Data("24.3.0\n".utf8).write(to: project.folderURL.appendingPathComponent(".node-version"))
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let ready = try await h.untilReady(project.id)
        #expect(ready.pairing.node == node)
        #expect(await h.installs() == ["core:node@24.2.0"])
    }

    @Test func waitingLeaseCancellationAndStaleActiveResult() async throws {
        let gate = Gate()
        let h = try await Harness(beforeInstall: { _ in await gate.pause(); return nil })
        defer { gate.open(); h.fixture.remove() }
        let localNode = try #require(ManagedToolchain.Pin(tool: .node, version: "24.5.0"))
        _ = try await h.tools.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        try await h.fixture.addInstalled(localNode)
        let local = try await h.add("local", selector: localNode.version)
        h.workflow.refresh(projectID: local.id)
        let ready = try await h.untilReady(local.id)
        let pairing = ready.pairing
        try Data("#!/bin/sh\nprintf guided-local > marker\n".utf8).write(to: pairing.nodeExecutable)
        let first = try await h.add("first")
        let second = try await h.add("second", selector: "24.3.0")
        let third = try await h.add("third", selector: "24.4.0")
        try Data(#"{"scripts":{"dev":"touch marker","start":"false"}}"#.utf8)
            .write(to: first.folderURL.appendingPathComponent("package.json"))
        let firstReview = try await h.review(first)
        let secondReview = try await h.review(second)
        let thirdReview = try await h.review(third)
        h.workflow.confirmSetup(projectID: first.id, approvalID: firstReview)
        try await gate.wait()
        h.workflow.confirmSetup(projectID: second.id, approvalID: secondReview)
        h.workflow.confirmSetup(projectID: third.id, approvalID: thirdReview)
        _ = try await h.until(second.id) { if case .waiting = $0 { true } else { false } }
        _ = try await h.until(third.id) { if case .waiting = $0 { true } else { false } }
        #expect(!h.runner.canRemove(projectID: second.id))
        #expect(!h.workflow.canChangeProject(projectID: second.id))
        #expect(throws: (any Error).self) { try h.workflow.removeProject(second) }
        #expect(h.workflow.start(projectID: second.id) == nil)
        h.workflow.cancel(projectID: second.id)
        _ = try await h.until(second.id) { if case .cancelled = $0 { true } else { false } }
        #expect(h.runner.canRemove(projectID: second.id))
        #expect(h.workflow.canChangeProject(projectID: second.id))
        _ = try #require(h.workflow.start(projectID: local.id))
        try await h.waitForRunToFinish(local.id)
        #expect(FileManager.default.fileExists(atPath: local.folderURL.appendingPathComponent("marker").path))
        #expect(h.workflow.ownedProjectIDs.contains(first.id))
        try h.projects.saveSelection(try #require(first.guidedVersions), script: "start", for: first.id)
        try FileManager.default.moveItem(at: third.folderURL, to: h.fixture.base.appendingPathComponent("previous-third"))
        _ = try h.folder("third", selector: "24.4.0")
        gate.open()
        for project in [first, third] {
            _ = try await h.until(project.id) {
                guard case .failed(let reason, _) = $0 else { return false }
                return reason == ManagedStoreError.stale.localizedDescription
            }
        }
        #expect(await h.installs() == ["core:node@24.2.0"])
        #expect(h.workflow.ownedProjectIDs.isEmpty)
    }

    @Test func unavailableNpmCanBeCorrectedToOlderNodeAndBundledNpm() async throws {
        let h = try await Harness(beforeInstall: { request in
            guard request == "aqua:npm/cli@22.24.0" else { return nil }
            return .init(succeeded: false, stdout: "", stderr: "HTTP status client error (404 Not Found) for url (private-url)",
                         terminationStatus: 1, timedOut: false, cancelled: false)
        })
        defer { h.fixture.remove() }
        let project = try await h.add("starter", selector: "26.15.0", extra: #","packageManager":"npm@22.24.0""#)
        let approval = try await h.review(project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        let failed = try await h.until(project.id) { if case .failed = $0 { true } else { false } }
        guard case .failed(let detail, _) = failed else { return }
        #expect(detail.contains("npm 22.24.0"))
        #expect(detail.contains("404") && detail.contains("Bundled with Node"))
        #expect(!detail.contains("private-url"))

        var settings = try await h.workflow.previewSettings(projectID: project.id)
        settings.nodeVersion = "22.24.0"
        settings.managerVersion = "bundled"
        try await h.workflow.saveSettings(settings, script: "dev")
        let corrected = try await h.review(project)
        #expect(corrected != approval)
        #expect(h.workflow.states[project.id]?.summary?.missing.map(\.name) == ["node@22.24.0"])
        #expect(await h.installs() == ["core:node@26.15.0", "aqua:npm/cli@22.24.0"])
        h.workflow.confirmSetup(projectID: project.id, approvalID: corrected)
        let ready = try await h.untilReady(project.id)
        #expect(ready.pairing.node.version == "22.24.0")
        #expect(ready.pairing.bundledNpm == true)
    }

    @Test func partialFailureNeedsFreshReviewAndStandaloneNpmNeverFallsBack() async throws {
        let failure = FailOnce()
        let h = try await Harness(beforeInstall: { request in
            if request.contains("npm/cli"), await failure.take() {
                return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1,
                             timedOut: false, cancelled: false)
            }
            return nil
        })
        defer { h.fixture.remove() }
        let project = try await h.add("pinned", selector: nil, extra: #","packageManager":"npm@11.9.0""#)
        #expect(project.guidedVersions?.nodeChoice == .lts)
        let id = try await h.review(project)
        #expect(h.workflow.states[project.id]?.summary?.missing == [node, npm])
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let failed = try await h.until(project.id) { if case .failed = $0 { true } else { false } }
        #expect(failed.summary?.observations[node] == .verified)
        #expect(failed.summary?.missing == [npm])
        #expect(ProjectStore(settingsURL: h.projects.settingsURL).projects.first?.guidedVersions?.node == node)
        await h.fixture.remoteUnavailable()
        #expect(failed.readyProject == nil)
        let retry = try await h.review(project)
        #expect(retry != id)
        #expect(h.workflow.states[project.id]?.summary?.missing == [npm])
        h.workflow.confirmSetup(projectID: project.id, approvalID: retry)
        let ready = try await h.untilReady(project.id)
        #expect(ready.pairing.manager == npm)
        #expect(ready.pairing.bundledNpm == false)
        #expect(await h.installs() == ["core:node@24.2.0", "aqua:npm/cli@11.9.0", "aqua:npm/cli@11.9.0"])
    }

    @Test func enginesDoNotOverrideBundledNpm() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("bundled", selector: nil, extra: ",\"engines\":{\"npm\":\">=12\"}")
        let id = try await h.review(project)
        #expect(h.workflow.states[project.id]?.summary?.missing == [node])
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let ready = try await h.untilReady(project.id)
        #expect(ready.pairing.bundledNpm == true)
        #expect(await h.installs() == ["core:node@24.2.0"])
    }

    @Test func uncertainInstallRetainsLeaseAndBlocksQuit() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("first")
        let id = try await h.review(project)
        await h.fixture.interruptNextInstall()
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        _ = try await h.until(project.id) {
            guard case .unresolved(let reason, _) = $0 else { return false }
            return reason == ManagedStoreError.cleanupUnconfirmed.localizedDescription
        }
        #expect(!h.runner.canRemove(projectID: project.id))
        #expect(!(await h.workflow.cancelAndWait()))
        #expect(h.workflow.ownedProjectIDs == [project.id])
    }

    @Test(arguments: [true, false])
    func discoveryRecoveryOnlyVetoesQuitForOwnedUncertainProbe(priorBoot: Bool) async throws {
        let boot = UUID()
        let previousBoot = priorBoot ? UUID() : boot
        let h = try await Harness(boot: { boot })
        defer { h.fixture.remove() }
        let previous = h.fixture.store(boot: { previousBoot })
        await h.fixture.interruptNextInstall()
        let interrupted = await previous.perform([.init(pin: node, node: node)], approvedMissing: [node], revalidate: {})
        #expect(interrupted.problem as? ManagedStoreError == .cleanupUnconfirmed)
        await h.fixture.interruptNextLookup()
        let project = try await h.add("discovery", selector: "24")
        h.workflow.requestSetup(projectID: project.id)
        _ = try await h.until(project.id) {
            guard case .unresolved(let reason, _) = $0 else { return false }
            return reason == ManagedStoreError.unresolved.localizedDescription
        }
        #expect(await h.fixture.cliCalls.contains { $0[0] == "which" } == priorBoot)
        #expect(await h.fixture.cliCalls.allSatisfy { $0[0] != "ls-remote" })
        #expect(await h.installs() == ["core:node@24.2.0"])
        #expect(h.workflow.ownedProjectIDs.isEmpty)
        let quit = await prepareForApplicationTermination(loginCoordinator: nil, workflow: h.workflow) { true }
        #expect(quit == !priorBoot)
    }

    @Test func guidedStartRetainsDisplayedDefaultsAfterAnotherProjectAddsNewerTools() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let seed = try await h.add("seed", extra: #", "packageManager":"pnpm@11.3.0""#)
        let approval = try await h.review(seed)
        h.workflow.confirmSetup(projectID: seed.id, approvalID: approval)
        _ = try await h.untilReady(seed.id)
        let folder = try h.folder("defaults", selector: nil)
        try Data().write(to: folder.appendingPathComponent("pnpm-lock.yaml"))
        var draft = try await h.workflow.previewAdd(folder: folder)
        draft.nodeVersion = node.version
        draft.managerVersion = "11.3.0"
        let project = try await h.workflow.save(draft, guidedScript: "dev")
        h.workflow.refresh(projectID: project.id)
        let shown = try await h.untilReady(project.id)
        let pairing = shown.pairing
        #expect(pairing.node == node)
        #expect(pairing.manager.version == "11.3.0")

        let newer = try await h.add("newer", selector: "24.10.0", extra: #", "packageManager":"pnpm@11.9.0""#)
        let newApproval = try await h.review(newer)
        h.workflow.confirmSetup(projectID: newer.id, approvalID: newApproval)
        _ = try await h.untilReady(newer.id)

        try Data("#!/bin/sh\nprintf 'retained-pnpm\\n'\n".utf8).write(to: pairing.managerEntry)

        for refresh in [false, true] {
            if refresh {
                _ = try await h.tools.refreshInstalledVersions()
                h.workflow.refresh(projectID: project.id)
                let checked = try await h.untilReady(project.id)
                #expect(checked.pairing == pairing)
            }
            let before = await h.fixture.calls.count
            _ = try #require(h.workflow.start(projectID: project.id))
            try await h.waitForRunToFinish(project.id)
            let logs = h.runner.output.buffer(for: project.id).entries.map(\.text).joined()
            #expect(logs.contains("retained-pnpm"))
            let calls = await h.fixture.calls.dropFirst(before)
            #expect(calls.contains { $0.executable == pairing.nodeExecutable && $0.arguments == ["--version"] })
            #expect(calls.allSatisfy { $0.environment["MISE_OFFLINE"] != "0" })
        }
        let refreshed = await h.tools.snapshot()
        #expect(refreshed.selections.contains { $0.node == node && $0.manager == pairing.manager })
        #expect(await h.installs() == ["core:node@24.2.0", "aqua:pnpm/pnpm@11.3.0", "core:node@24.10.0", "aqua:pnpm/pnpm@11.9.0"])
    }

    @MainActor final class Harness {
        let fixture: ToolFixture
        let tools: ManagedToolchain
        let store: ManagedStoreOperations
        let projects: ProjectStore
        let runner: ProjectRunner
        let journal: RunJournal
        let workflow: ProjectWorkflow

        init(providerReady: Bool = true, boot: @escaping @Sendable () throws -> UUID = { try PrivateMiseProvisioning.bootSession() },
             dependencyBackend: ((ProjectStore, ManagedStoreOperations) -> DependencyInstall)? = nil,
             beforeInstall: @escaping @Sendable (String) async -> ProvisioningProcessResult? = { _ in nil }) async throws {
            let fixture = try ToolFixture()
            self.fixture = fixture
            let projects = ProjectStore(settingsURL: fixture.base.appendingPathComponent("projects.json"))
            self.projects = projects
            let mise = PrivateMiseProvisioning(root: fixture.base.appendingPathComponent("provider"), download: { _, _ in
                Issue.record("Project setup cannot fetch a provider")
            })
            tools = fixture.store(boot: boot, beforeInstall: beforeInstall)
            let store = ManagedStoreOperations(mise: mise, tools: tools, inspectProvider: {
                providerReady ? .ready(fixture.base.appendingPathComponent("fake-mise")) : .missing
            })
            self.store = store
            journal = RunJournal(url: fixture.base.appendingPathComponent("runs.json"))
            runner = ProjectRunner(journal: journal,
                                   prepareGuided: { try await store.prepareGuided($0) },
                                   currentProject: { projects.currentProjectForLaunch($0) })
            workflow = ProjectWorkflow(projects: projects, runner: runner, store: store, dependencyInstall: dependencyBackend?(projects, store))
            await runner.recoverStaleRuns()
        }

        func folder(_ name: String, selector: String? = "24.2.0", extra: String = "") throws -> URL {
            let folder = fixture.base.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("{\"scripts\":{\"dev\":\"touch marker\"}\(extra)}".utf8).write(to: folder.appendingPathComponent("package.json"))
            if let selector { try Data((selector + "\n").utf8).write(to: folder.appendingPathComponent(".node-version")) }
            return folder
        }

        func add(_ name: String, selector: String? = "24.2.0", extra: String = "") async throws -> Project {
            let draft = try await workflow.previewAdd(folder: folder(name, selector: selector, extra: extra))
            return try await workflow.save(draft, guidedScript: "dev")
        }

        func review(_ project: Project) async throws -> UUID {
            workflow.requestSetup(projectID: project.id)
            return try await untilApproval(project.id).id
        }

        func untilApproval(_ id: UUID) async throws -> (id: UUID, summary: ProjectWorkflow.Summary) {
            let state = try await until(id) { if case .approval = $0 { true } else { false } }
            guard case .approval(let token, let summary) = state else { throw ManagedStoreError.stale }
            return (token, summary)
        }

        func untilReady(_ id: UUID) async throws -> VerifiedProject {
            let state = try await until(id) { $0.readyProject != nil }
            return try #require(state.readyProject)
        }

        func until(_ id: UUID, _ predicate: (ProjectWorkflow.State) -> Bool) async throws -> ProjectWorkflow.State {
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                if let state = workflow.states[id], predicate(state) { return state }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Workflow did not settle as expected: \(String(describing: workflow.states[id]))")
            throw CancellationError()
        }

        func waitForRunToFinish(_ id: UUID) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while runner.activeProjectIDs.contains(id), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!runner.activeProjectIDs.contains(id))
        }

        func installs() async -> [String] { await fixture.cliCalls.filter { $0[0] == "install" }.map { $0[1] } }
    }

    @MainActor final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        func pause() async { await withCheckedContinuation { continuation = $0 } }
        func wait() async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while continuation == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(continuation != nil)
        }
        func open() { continuation?.resume(); continuation = nil }
    }

    private actor FailOnce {
        private var pending = true
        func take() -> Bool { defer { pending = false }; return pending }
    }
}
