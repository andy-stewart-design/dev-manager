import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ProjectWorkflowTests {
    typealias ToolFixture = ManagedToolchainTests.Fixture
    typealias Phase = ProjectWorkflow.Phase
    private let node = ManagedToolchain.Pin(tool: .node, version: "24.2.0")!
    private let npm = ManagedToolchain.Pin(tool: .npm, version: "11.9.0")!

    @Test func stagedDraftIsDeclarativeAndWritesGuidedAtomically() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("draft", selector: ">=24 <25")
        let draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.resolution.status == .deferredDiscovery)
        #expect(draft.resolution.scripts == ["dev"])
        #expect(draft.resolution.suggestedScript == "dev")
        #expect(h.projects.projects.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.projects.settingsURL.path))
        #expect(await h.fixture.calls.isEmpty)
        #expect(throws: ManagedStoreError.stale) { try h.workflow.save(draft, guidedScript: "start") }
        let project = try h.workflow.save(draft, guidedScript: "dev")
        #expect(ProjectStore(settingsURL: h.projects.settingsURL).projects == [project])
        #expect(project.guidedScript == "dev")
        #expect(project.guidedVersions == (try GuidedVersions()))
        #expect(await h.fixture.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("marker").path))
    }

    @Test func dashboardSeedAndSettingsRoundTripStayAdvisory() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let initial = try await h.add("project")
        #expect(h.workflow.states[initial.id]?.phase == .unchecked)
        #expect(h.workflow.states[initial.id]?.summary?.pairing == nil)

        let reopened = ProjectWorkflow(projects: h.projects, runner: h.runner, store: nil)
        await reopened.seedIfNeeded(projectID: initial.id)
        #expect(reopened.states[initial.id]?.summary?.resolution.command(for: "dev") == ["npm", "run-script", "--", "dev"])
        #expect(reopened.states[initial.id]?.phase == .unchecked)

        try Data(#"{"scripts":{"dev":"false","start":"false"}}"#.utf8)
            .write(to: initial.folderURL.appendingPathComponent("package.json"))
        let settings = try await h.workflow.previewSettings(projectID: initial.id)
        try h.workflow.saveSettings(settings, script: "start")
        #expect(h.projects.currentProjectForLaunch(initial.id)?.guidedScript == "start")
        #expect(h.workflow.states[initial.id]?.phase == .unchecked)
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func selectedReopenVerifiesSavedToolsOfflineOnceDespiteCorruptHistory() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let versions = try GuidedVersions(node: node)
        let selected = try h.projects.addProject(folderURL: h.folder("selected", selector: nil), guidedScript: "dev", guidedVersions: versions)
        let other = try await h.add("other")
        let url = DependencyInstallHistory.fileURL(settingsURL: h.projects.settingsURL)
        try Data("{invalid".utf8).write(to: url)
        _ = try await h.tools.discoverForSetup(.node) { _ in true } // Initialize the fake store context.
        try await h.fixture.addInstalled(node)
        let before = await h.fixture.calls.count

        let projects = ProjectStore(settingsURL: h.projects.settingsURL)
        let reopened = ProjectWorkflow(projects: projects, runner: h.runner, store: h.store)
        reopened.warmInstalledVersions()
        await reopened.openSelectedProject(projectID: selected.id)
        #expect(reopened.states[selected.id]?.phase == .ready)
        #expect(reopened.states[selected.id]?.summary?.pairing?.node == node)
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
        #expect(nextSession.states[selected.id]?.phase == .missing)
        #expect(nextSession.states[selected.id]?.summary?.pairing == nil)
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
            #expect(h.workflow.states[project.id]?.phase == .cancelled)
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
        let folder = root.appendingPathComponent("packages/app", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"scripts":{"dev":"not executed by the fake runtime"}}"#.utf8)
            .write(to: folder.appendingPathComponent("package.json"))
        let draft = try await h.workflow.previewAdd(folder: folder)
        let workspace = try #require(draft.resolution.workspace)
        #expect(URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
        let project = try h.workflow.save(draft, guidedScript: "dev")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id, .missing)

        _ = try #require(h.runner.start(project: project))
        try await h.waitForRunToFinish(project.id)
        #expect(h.runner.state(for: project.id)?.phase == .failed)
        #expect(await h.installs().isEmpty)

        let approval = try await h.review(project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: approval)
        let ready = try await h.until(project.id, .ready)
        let node = try #require(ready.summary?.pairing?.nodeExecutable)
        // Fixture preflights return fake version output. A local stub lets the real
        // runner prove cwd and argument handoff without launching any real tool.
        try Data("""
            #!/bin/sh
            while [ "$#" -gt 3 ]; do shift; done
            [ "$1" = run-script ] && [ "$2" = -- ] && [ "$3" = dev ] || exit 1
            printf 'guided-fixture-ok\\n'
            /bin/pwd -P

            """.utf8).write(to: node)
        _ = try #require(h.runner.start(project: project))
        try await h.waitForRunToFinish(project.id)
        let output = h.runner.output.buffer(for: project.id).entries.map(\.text).joined()
        #expect(output.contains("guided-fixture-ok"))
        #expect(output.contains(folder.resolvingSymlinksInPath().path))
        #expect(await h.installs() == ["core:node@24.2.0"])
    }

    @Test(arguments: [nil, "{invalid", #"{"packageManager":"yarn@4.0.0","scripts":{"dev":"false"}}"#,
                      #"{"scripts":{"dev":" "}}"#] as [String?])
    func unsupportedFolderCannotBeSaved(manifest: String?) async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = h.fixture.base.appendingPathComponent("unsupported", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let manifest { try Data(manifest.utf8).write(to: folder.appendingPathComponent("package.json")) }
        let draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.resolution.command(for: "dev") == nil)
        #expect(throws: ManagedStoreError.stale) { try h.workflow.save(draft, guidedScript: "dev") }
        #expect(throws: ProjectStoreError.invalidFormat) { try h.projects.addProject(folderURL: folder, guidedScript: "dev") }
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
        let project = try workflow.save(draft, guidedScript: "dev")
        #expect(project.id != id && project.folderPath == folder.standardizedFileURL.path)
        #expect(workflow.states[project.id]?.phase == .unchecked)
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func replacedFolderRequiresFreshPreviewAndStillUsesDevelopmentSetupRoute() async throws {
        let h = try await Harness(providerReady: false)
        defer { h.fixture.remove() }
        let folder = try h.folder("target")
        let stale = try await h.workflow.previewAdd(folder: folder)
        try FileManager.default.moveItem(at: folder, to: h.fixture.base.appendingPathComponent("original"))
        _ = try h.folder("target")
        #expect(throws: ManagedStoreError.stale) { try h.workflow.save(stale, guidedScript: "dev") }
        #expect(h.projects.projects.isEmpty)
        let current = try await h.workflow.previewAdd(folder: folder)
        let project = try h.workflow.save(current, guidedScript: "dev")
        h.workflow.requestSetup(projectID: project.id)
        _ = try await h.until(project.id, .developmentSetup)
        #expect(await h.fixture.calls.isEmpty)
    }

    @Test func discoveryIsExplicitAndExactApprovalIsSingleUseAndReusable() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("first", selector: ">=24 <25")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id, .deferred)
        #expect(await h.fixture.cliCalls.allSatisfy { $0[0] != "ls-remote" && $0[0] != "latest" })
        h.workflow.requestSetup(projectID: project.id)
        h.workflow.requestSetup(projectID: project.id)
        let review = try await h.until(project.id, .approval)
        let id = try #require(review.approvalID)
        let selected = try #require(review.summary?.resolution.node)
        #expect(selected.version == "24.10.0")
        #expect(review.summary?.missing == [selected])
        #expect(await h.fixture.cliCalls.filter { $0[0] == "ls-remote" }.count == 1)
        #expect(await h.installs().isEmpty)
        h.workflow.confirmSetup(projectID: project.id, approvalID: UUID())
        #expect(h.workflow.states[project.id]?.phase == .approval)
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let ready = try await h.until(project.id, .ready)
        #expect(ready.summary?.pairing?.manager.version == "11.0.2")
        #expect(ready.summary?.pairing?.bundledNpm == true)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == selected)
        let second = try await h.add("second", selector: selected.version)
        h.workflow.requestSetup(projectID: second.id)
        let reuse = try await h.until(second.id, .ready)
        #expect(reuse.approvalID == nil)
        #expect(await h.installs() == ["core:node@24.10.0"])
    }

    @Test func resolvesDeferredNodeBeforeQueryingManager() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setRemoteVersions(["11.3.0", "11.9.0", "12.1.0"], for: .pnpm)
        let folder = try h.folder("pnpm", selector: ">=24 <25", extra: ",\"engines\":{\"pnpm\":\"^11\"}")
        try Data().write(to: folder.appendingPathComponent("pnpm-lock.yaml"))
        let draft = try await h.workflow.previewAdd(folder: folder)
        let project = try h.workflow.save(draft, guidedScript: "dev")
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id, .deferred)
        #expect(await h.fixture.cliCalls.isEmpty)
        let review = try await h.review(project)
        let summary = try #require(h.workflow.states[project.id]?.summary)
        #expect(Set(summary.missing.map(\.name)) == ["node@24.10.0", "pnpm@11.9.0"])
        #expect(await h.fixture.cliCalls.filter { $0[0] == "ls-remote" }.map { $0[2] } == ["core:node", "aqua:pnpm/pnpm"])
        #expect(await h.installs().isEmpty)
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: review)
        _ = try await h.until(project.id, .ready)
        let saved = h.projects.currentProjectForLaunch(project.id)?.guidedVersions
        #expect(saved?.node?.version == "24.10.0")
        #expect(saved?.pnpm?.version == "11.9.0")
    }

    @Test func deferredLTSRequiresSetupAndIsSavedOnlyAfterVerification() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        await h.fixture.setLatest("24.10.0")
        let folder = try h.folder("lts", selector: nil)
        let project = try h.workflow.save(await h.workflow.previewAdd(folder: folder), guidedScript: "dev")
        _ = try #require(h.runner.start(project: project))
        try await h.waitForRunToFinish(project.id)
        #expect(h.runner.state(for: project.id)?.message?.contains("Set up requirements") == true)
        #expect(await h.fixture.calls.isEmpty)
        let review = try await h.review(project)
        #expect(await h.fixture.cliCalls.filter { ["latest", "ls-remote"].contains($0[0]) } == [["latest", "core:node@lts"]])
        let selected = try #require(h.workflow.states[project.id]?.summary?.resolution.node)
        #expect(selected.version == "24.10.0")
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        h.workflow.confirmSetup(projectID: project.id, approvalID: review)
        _ = try await h.until(project.id, .ready)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == selected)
    }

    @Test func installedMenuAndSettingsKeepExactChoicesAndRejectStaleReviews() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let newer = try #require(ManagedToolchain.Pin(tool: .node, version: "24.10.0"))
        // Prime the fake private directory without adding an installed candidate to the snapshot.
        _ = try await h.tools.discoverForSetup(.node) { _ in true }
        let gate = Gate()
        defer { gate.open() }
        try await h.fixture.addInstalled(node)
        try await h.fixture.addInstalled(newer)
        try await h.fixture.overrideInstalledVersion(newer, entry: "npm-cli.js", to: "12.0.0")
        let folder = try h.folder("choose", selector: nil)
        let constrained = try h.folder("constrained", selector: nil, extra: ",\"engines\":{\"npm\":\"^11.0.0\"}")
        await h.fixture.pauseNextInventory { await gate.pause() }
        h.workflow.warmInstalledVersions()
        h.workflow.warmInstalledVersions()
        try await gate.wait()
        let concurrentPreview = Task { try await h.workflow.previewAdd(folder: constrained) }
        await Task.yield()
        gate.open()
        let compatible = try await concurrentPreview.value
        #expect(compatible.guidedVersions.node == node)
        #expect(compatible.resolution.bundledNpmVersion?.version == "11.0.2")
        #expect(compatible.resolution.status == .needsVerification)
        let calls = await h.fixture.calls.count
        let draft = try await h.workflow.previewAdd(folder: folder)
        #expect(draft.resolution.node == newer)
        #expect(await h.fixture.calls.count == calls)
        #expect(await h.fixture.cliCalls.map { $0[0] } == ["ls-remote", "ls", "which", "which", "which", "which", "ls"])
        let oldDraft = try h.workflow.choosingVersions(GuidedVersions(node: node), in: draft)
        let project = try h.workflow.save(oldDraft, guidedScript: "dev")
        try await h.fixture.removeInstalled(node)
        _ = try await h.tools.refreshInstalledVersions()
        let settings = try await h.workflow.previewSettings(projectID: project.id)
        #expect(settings.guidedVersions.node == node)
        let replacement = try h.workflow.choosingVersions(GuidedVersions(node: newer), in: settings)
        h.workflow.requestSetup(projectID: project.id)
        let review = try await h.until(project.id, .approval)
        #expect(review.summary?.missing == [node])
        try h.workflow.saveSettings(replacement, script: "dev")
        #expect(throws: ManagedStoreError.stale) { try h.workflow.saveSettings(settings, script: "dev") }
        h.workflow.confirmSetup(projectID: project.id, approvalID: try #require(review.approvalID))
        #expect(await h.installs().isEmpty)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == newer)

        try Data(node.version.utf8).write(to: folder.appendingPathComponent(".node-version"))
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id) { if case .attention = $0 { true } else { false } }
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == newer)
        let repair = try await h.workflow.previewSettings(projectID: project.id)
        #expect(repair.resolution.node == node)
        #expect(repair.guidedVersions.node == nil)
        try h.workflow.saveSettings(repair, script: "dev")
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == nil)
    }

    @Test func failedInventoryWarmDiscardsInstalledChoicesAndVerifiedPairings() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("warm", selector: nil)
        _ = try await h.tools.discoverForSetup(.node) { _ in true }
        try await h.fixture.addInstalled(node)
        _ = try await h.tools.preflight(node: node)
        h.workflow.warmInstalledVersions()
        let warm = try await h.workflow.previewAdd(folder: folder)
        #expect(warm.resolution.nodeVersionChoice == .flexible(installed: [node], deferred: .latestLTS))
        #expect(warm.resolution.status == .ready)
        let project = try h.workflow.save(warm, guidedScript: "dev")
        let candidates = await h.tools.snapshot().candidates
        try #require(!candidates.isEmpty)

        // Fail the second inventory read, after the Node probes have succeeded.
        await h.fixture.failInventory(for: .pnpm)
        h.workflow.warmInstalledVersions()
        let fresh = try await h.workflow.previewAdd(folder: try h.folder("after-failure", selector: nil))
        #expect(fresh.resolution.nodeVersionChoice == .flexible(installed: [], deferred: .latestLTS))
        #expect(fresh.guidedVersions.node == nil)
        #expect(fresh.resolution.status == .deferredDiscovery)
        let snapshot = await h.tools.snapshot()
        #expect(snapshot.nodes.isEmpty)
        #expect(snapshot.selections.isEmpty)
        #expect(snapshot.bundledNpmVersions.isEmpty)
        #expect(snapshot.candidates == candidates)

        let calls = await h.fixture.calls.count
        let saved = try await h.workflow.previewSettings(projectID: project.id)
        #expect(saved.guidedVersions.node == node)
        #expect(saved.resolution.status == .needsVerification)
        #expect(saved.resolution.bundledNpmVersion == nil)
        #expect(await h.fixture.calls.count == calls)
    }

    @Test func settingsPreserveDeferredFieldsUntilExplicitlyChosen() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("deferred-settings", selector: nil)
        try Data(#"{"scripts":{"dev":"a","start":"b"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
        try Data().write(to: folder.appendingPathComponent("pnpm-lock.yaml"))
        let project = try h.workflow.save(await h.workflow.previewAdd(folder: folder), guidedScript: "dev")
        let pnpm = try #require(ManagedToolchain.Pin(tool: .pnpm, version: "11.0.0"))
        _ = try await h.tools.discoverForSetup(.node) { _ in true }
        try await h.fixture.addInstalled(node)
        try await h.fixture.addInstalled(pnpm)
        h.workflow.warmInstalledVersions()
        let preview = try await h.workflow.previewSettings(projectID: project.id)
        #expect(preview.guidedVersions == project.guidedVersions)
        #expect(preview.resolution.nodeVersionChoice == .flexible(installed: [node], deferred: .latestLTS))
        #expect(preview.resolution.managerVersionChoice == .flexible(installed: [pnpm], deferred: .latestSupported))
        let calls = await h.fixture.calls.count
        try h.workflow.saveSettings(preview, script: "start")
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions == project.guidedVersions)
        let reopened = try await h.workflow.previewSettings(projectID: project.id)
        let chosen = try h.workflow.choosingVersions(GuidedVersions(pnpm: pnpm), in: reopened)
        try h.workflow.saveSettings(chosen, script: "start")
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions == (try GuidedVersions(pnpm: pnpm)))
        #expect(await h.fixture.calls.count == calls)
    }

    @Test func explicitSetupChecksAndSavesADeferredChoiceThatIsNowInstalled() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let folder = try h.folder("now-installed", selector: nil)
        let project = try h.workflow.save(await h.workflow.previewAdd(folder: folder), guidedScript: "dev")
        _ = try await h.tools.discoverForSetup(.node) { _ in true }
        let beforeSetup = await h.fixture.cliCalls.count
        try await h.fixture.addInstalled(node)
        h.workflow.refresh(projectID: project.id)
        _ = try await h.until(project.id, .deferred)
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        h.workflow.requestSetup(projectID: project.id)
        _ = try await h.until(project.id, .ready)
        #expect(h.projects.currentProjectForLaunch(project.id)?.guidedVersions?.node == node)
        #expect(await h.fixture.cliCalls.dropFirst(beforeSetup).allSatisfy { !["latest", "ls-remote", "install"].contains($0[0]) })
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
        _ = try await h.until(second.id, .waiting)
        gate.open()
        _ = try await h.until(first.id, .ready)
        _ = try await h.until(second.id, .ready)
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
        #expect(h.workflow.states[second.id]?.phase == .cancelled)
        let replacement = try await h.review(second)
        #expect(replacement != dismissed)
        h.workflow.declineSetup(projectID: second.id, approvalID: dismissed)
        #expect(h.workflow.states[second.id]?.approvalID == replacement)
        #expect(await h.installs().isEmpty)
        h.workflow.confirmSetup(projectID: first.id, approvalID: firstReview)
        try await gate.wait()
        h.workflow.confirmSetup(projectID: second.id, approvalID: replacement)
        _ = try await h.until(second.id, .waiting)
        h.workflow.declineSetup(projectID: second.id, approvalID: replacement)
        gate.open()
        _ = try await h.until(second.id, .ready)
    }

    @Test func changedMetadataRejectsDisplayedApprovalBeforeEnqueue() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("first")
        let id = try await h.review(project)
        try Data("24.3.0\n".utf8).write(to: project.folderURL.appendingPathComponent(".node-version"))
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        _ = try await h.until(project.id, .attention(ManagedStoreError.stale.localizedDescription))
        #expect(h.workflow.ownedProjectIDs.isEmpty)
        #expect(await h.installs().isEmpty)
    }

    @Test func waitingLeaseCancellationAndStaleActiveResult() async throws {
        let gate = Gate()
        let h = try await Harness(beforeInstall: { _ in await gate.pause(); return nil })
        defer { gate.open(); h.fixture.remove() }
        let localNode = try #require(ManagedToolchain.Pin(tool: .node, version: "24.5.0"))
        _ = try await h.tools.discoverForSetup(.node) { _ in true }
        try await h.fixture.addInstalled(localNode)
        let local = try await h.add("local", selector: localNode.version)
        h.workflow.refresh(projectID: local.id)
        let ready = try await h.until(local.id, .ready)
        let pairing = try #require(ready.summary?.pairing)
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
        _ = try await h.until(second.id, .waiting)
        _ = try await h.until(third.id, .waiting)
        #expect(!h.runner.canRemove(projectID: second.id))
        #expect(!h.workflow.canChangeProject(projectID: second.id))
        #expect(throws: (any Error).self) { try h.workflow.removeProject(second) }
        #expect(h.runner.start(project: second) == nil)
        h.workflow.cancel(projectID: second.id)
        _ = try await h.until(second.id, .cancelled)
        #expect(h.runner.canRemove(projectID: second.id))
        #expect(h.workflow.canChangeProject(projectID: second.id))
        _ = try #require(h.runner.start(project: local, preferredPairing: pairing))
        try await h.waitForRunToFinish(local.id)
        #expect(FileManager.default.fileExists(atPath: local.folderURL.appendingPathComponent("marker").path))
        #expect(h.workflow.ownedProjectIDs.contains(first.id))
        try h.projects.selectGuidedScript("start", for: first.id)
        try FileManager.default.moveItem(at: third.folderURL, to: h.fixture.base.appendingPathComponent("previous-third"))
        _ = try h.folder("third", selector: "24.4.0")
        gate.open()
        let stale = Phase.failed(ManagedStoreError.stale.localizedDescription)
        _ = try await h.until(first.id, stale)
        _ = try await h.until(third.id, stale)
        #expect(await h.installs() == ["core:node@24.2.0"])
        #expect(h.workflow.ownedProjectIDs.isEmpty)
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
        let project = try await h.add("pinned", extra: ",\"packageManager\":\"npm@11.9.0\"")
        let id = try await h.review(project)
        #expect(h.workflow.states[project.id]?.summary?.missing == [node, npm])
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let failed = try await h.until(project.id) { if case .failed = $0 { true } else { false } }
        #expect(failed.summary?.observations[node] == .verified)
        #expect(failed.summary?.missing == [npm])
        #expect(failed.summary?.pairing == nil)
        let retry = try await h.review(project)
        #expect(retry != id)
        #expect(h.workflow.states[project.id]?.summary?.missing == [npm])
        h.workflow.confirmSetup(projectID: project.id, approvalID: retry)
        let ready = try await h.until(project.id, .ready)
        #expect(ready.summary?.pairing?.manager == npm)
        #expect(ready.summary?.pairing?.bundledNpm == false)
        #expect(await h.installs() == ["core:node@24.2.0", "aqua:npm/cli@11.9.0", "aqua:npm/cli@11.9.0"])
    }

    @Test func incompatibleBundledNpmCannotEarnReadyOrInstallStandaloneNpm() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("bundled", selector: nil, extra: ",\"engines\":{\"npm\":\">=12\"}")
        let id = try await h.review(project)
        #expect(h.workflow.states[project.id]?.summary?.missing == [node])
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        let failed = try await h.until(project.id) { if case .failed = $0 { true } else { false } }
        #expect(failed.summary?.pairing == nil)
        #expect(h.projects.currentProjectForLaunch(project.id) == project)
        #expect(await h.installs() == ["core:node@24.2.0"])
    }

    @Test func uncertainInstallRetainsLeaseAndBlocksQuit() async throws {
        let h = try await Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("first")
        let id = try await h.review(project)
        await h.fixture.interruptNextInstall()
        h.workflow.confirmSetup(projectID: project.id, approvalID: id)
        _ = try await h.until(project.id, .unresolved(ManagedStoreError.cleanupUnconfirmed.localizedDescription))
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
        let project = try await h.add("discovery", selector: ">=25 <26")
        h.workflow.requestSetup(projectID: project.id)
        _ = try await h.until(project.id, .unresolved(ManagedStoreError.unresolved.localizedDescription))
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
        _ = try await h.until(seed.id, .ready)
        let folder = try h.folder("defaults", selector: nil)
        try Data().write(to: folder.appendingPathComponent("pnpm-lock.yaml"))
        let draft = try await h.workflow.previewAdd(folder: folder)
        let project = try h.workflow.save(draft, guidedScript: "dev")
        h.workflow.refresh(projectID: project.id)
        let shown = try await h.until(project.id, .ready)
        let pairing = try #require(shown.summary?.pairing)
        #expect(pairing.node == node)
        #expect(pairing.manager.version == "11.3.0")

        let newer = try await h.add("newer", selector: "24.10.0", extra: #", "packageManager":"pnpm@11.9.0""#)
        let newApproval = try await h.review(newer)
        h.workflow.confirmSetup(projectID: newer.id, approvalID: newApproval)
        _ = try await h.until(newer.id, .ready)
        let metadata = ProjectMetadataReader.inspect(folder)
        let withoutPreference = ProjectResolution.resolve(metadata, using: await h.tools.snapshot())
        #expect(withoutPreference.node?.version == "24.10.0")
        #expect(withoutPreference.manager == .exact(try #require(ManagedToolchain.Pin(tool: .pnpm, version: "11.9.0"))))
        try Data("#!/bin/sh\nprintf 'retained-pnpm\\n'\n".utf8).write(to: pairing.managerEntry)

        for refresh in [false, true] {
            if refresh {
                let remote = try #require(ManagedToolchain.Pin(tool: .pnpm, version: "12.0.0"))
                await h.fixture.setRemoteVersions([remote.version], for: .pnpm)
                let candidate = try await h.tools.discoverForSetup(.pnpm, on: node) { $0 == remote }
                #expect(candidate == remote)
                try await h.tools.refreshOffline(.node) // Clears pairings but keeps cached candidates.
                let snapshot = await h.tools.snapshot()
                #expect(snapshot.proposal(for: .pnpm, on: node) { _ in true } == remote)
                #expect(snapshot.selections.isEmpty)
            }
            let before = await h.fixture.calls.count
            _ = try #require(h.runner.start(project: project))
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
                                   prepareGuided: { try await store.prepareGuided($0, script: $1, preferredPairing: $2, preferredVersions: $3) },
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
            return try workflow.save(draft, guidedScript: "dev")
        }

        func review(_ project: Project) async throws -> UUID {
            workflow.requestSetup(projectID: project.id)
            let state = try await until(project.id, .approval)
            return try #require(state.approvalID)
        }

        func until(_ id: UUID, _ phase: Phase) async throws -> ProjectWorkflow.State {
            try await until(id) { $0 == phase }
        }

        func until(_ id: UUID, _ predicate: (Phase) -> Bool) async throws -> ProjectWorkflow.State {
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                if let state = workflow.states[id], predicate(state.phase) { return state }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Workflow did not settle as expected: \(String(describing: workflow.states[id]?.phase))")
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
