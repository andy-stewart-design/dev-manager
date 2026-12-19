import Foundation
import Testing
@testable import dev_manager

func testVersions(_ version: String = "24.2.0") throws -> GuidedVersions {
    try .init(nodeChoice: .exact(.init(tool: .node, version: version)!), managerChoice: .bundledNpm)
}

@MainActor
func verifiedRunFixture(_ project: Project, node: URL = URL(fileURLWithPath: "/bin/echo")) throws -> VerifiedProject {
    let pairing = ManagedToolchain.Selection(node: .init(tool: .node, version: "24.2.0")!,
        nodeExecutable: node, manager: .init(tool: .npm, version: "11.0.0")!,
        managerEntry: URL(fileURLWithPath: "/bin/sh"), bundledNpm: true)
    return try VerifiedProject(snapshot: ProjectSnapshot(project), pairing: pairing)
}

@MainActor
@Suite(.serialized)
struct GuidedRunTests {
    @Test func startReservesThenRechecksScriptBeforeToolPreparation() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")), prepareGuided: { _ in
            Issue.record("Stale script reached tool preparation")
            throw ManagedStoreError.stale
        })
        await runner.recoverStaleRuns()
        let verified = try verifiedRunFixture(project)
        _ = try #require(runner.start(verified))
        #expect(!runner.canRemove(projectID: project.id))
        try Data(#"{"scripts":{"dev":"echo replaced"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
        try await until { runner.activeProjectIDs.isEmpty }
        #expect(runner.state(for: project.id)?.phase == .failed)
        #expect(runner.output.buffer(for: project.id).isEmpty)
        #expect(runner.canRemove(projectID: project.id))
    }

    @Test func streamsLiteralInvocationFromRegisteredFolderAndQuits() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let launch = folder.appendingPathComponent("private-launch")
        try FileManager.default.createDirectory(at: launch, withIntermediateDirectories: false)
        let argument = "$(not-evaluated); *"
        let environmentValue = "literal env=; $(not-evaluated)"
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")), prepareGuided: { verified in
            #expect(verified.script == "dev")
            return .init(invocation: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [
                "-c", #"if read -r line; then exit 11; fi; test "$HOME" = "/fixture/home" || exit 12; /bin/pwd -P; printf '%s\n' "$1" "$FIXTURE_VALUE"; printf 'stderr-ok\n' >&2; exec /bin/sleep 30"#,
                "fixture", argument
            ], folder: verified.snapshot.project.folderURL, environment: ["HOME": "/fixture/home", "FIXTURE_VALUE": environmentValue]), launchDirectory: launch)
        })
        #expect(runner.start(try verifiedRunFixture(project)) == nil) // Can't bypass startup recovery.
        await runner.recoverStaleRuns()
        let run = try #require(runner.start(try verifiedRunFixture(project)))
        #expect(runner.start(try verifiedRunFixture(project)) == nil)
        try await until {
            let logs = runner.output.buffer(for: project.id).entries
            return logs.filter { $0.stream == .stdout }.count == 3 &&
                logs.contains { $0.stream == .stderr && $0.text == "stderr-ok\n" }
        }
        let live = try #require(runner.state(for: project.id))
        let stdout = runner.output.buffer(for: project.id).entries.filter { $0.stream == .stdout }.map(\.text)
        #expect(stdout.first?.contains(folder.resolvingSymlinksInPath().path) == true)
        #expect(Array(stdout.dropFirst()) == [argument + "\n", environmentValue + "\n"])
        // A branch switch while the command is live only affects the next Start.
        try Data("{}".utf8).write(to: folder.appendingPathComponent("package.json"))
        #expect(runner.state(for: project.id)?.phase == .running)
        #expect(live.id == run)
        #expect(FileManager.default.fileExists(atPath: launch.path))
        #expect(runner.beginTermination())
        #expect(await runner.stopAll())
        #expect(runner.activeProjectIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: launch.path))
    }

    @Test(arguments: ["script", "selection", "target", "versions", "executable", "cancel"])
    func pendingRechecksInputsOrWaitsForCancelledPreparation(change: String) async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let launch = folder.appendingPathComponent("private-launch")
        try FileManager.default.createDirectory(at: launch, withIntermediateDirectories: false)
        var current = project
        let initial = current
        var resume: CheckedContinuation<Void, Never>?
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")), prepareGuided: { verified in
            #expect(verified.snapshot.project.guidedVersions == initial.guidedVersions)
            await withCheckedContinuation { resume = $0 }
            return .init(invocation: .init(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["must not start"],
                                           folder: verified.snapshot.project.folderURL, environment: [:]), launchDirectory: launch)
        }, currentProject: { _ in current })
        await runner.recoverStaleRuns()
        let node = folder.appendingPathComponent("node")
        try FileManager.default.copyItem(atPath: "/bin/echo", toPath: node.path)
        _ = try #require(runner.start(try verifiedRunFixture(initial, node: node)))
        try await until { resume != nil }
        let cancel = change == "cancel"
        if cancel {
            runner.stop(projectID: project.id)
            #expect(runner.activeProjectIDs.contains(project.id))
            #expect(runner.start(try verifiedRunFixture(project)) == nil)
        } else if change == "executable" {
            try FileManager.default.removeItem(at: node)
            try FileManager.default.copyItem(atPath: "/bin/echo", toPath: node.path)
        } else if change == "selection" {
            current.guidedScript = "preview"
        } else if change == "versions" {
            current.guidedVersions = try testVersions("24.10.0")
        } else if change == "target" {
            // Keep the same declared script bytes but replace the registered directory.
            let oldFolder = folder.appendingPathExtension("previous")
            defer { try? FileManager.default.removeItem(at: oldFolder) }
            try FileManager.default.moveItem(at: folder, to: oldFolder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: oldFolder.appendingPathComponent("package.json"),
                                             to: folder.appendingPathComponent("package.json"))
        } else {
            // Keep the script name and declarations identical; only its body changed.
            try Data(#"{"scripts":{"dev":"echo changed","preview":"echo preview"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
        }
        resume?.resume()
        try await until { runner.activeProjectIDs.isEmpty }
        #expect(runner.state(for: project.id)?.phase == (cancel ? .exited : .failed))
        #expect(runner.state(for: project.id)?.processID == nil)
        #expect(!FileManager.default.fileExists(atPath: launch.path))
        #expect(await runner.stopAll())
    }

    @Test func hintAndUnselectedScriptEditsDuringPreparationKeepTheOriginalLaunch() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")), prepareGuided: { _ in
            try Data(#"{"scripts":{"dev":"echo original","preview":"changed"},"packageManager":"pnpm@12.6.0"}"#.utf8)
                .write(to: folder.appendingPathComponent("package.json"), options: .atomic)
            try Data("26".utf8).write(to: folder.appendingPathComponent(".nvmrc"))
            return .init(invocation: .init(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["original"],
                                           folder: folder, environment: [:]), launchDirectory: nil)
        })
        await runner.recoverStaleRuns()
        _ = try #require(runner.start(try verifiedRunFixture(project)))
        try await until { runner.activeProjectIDs.isEmpty }
        #expect(runner.output.buffer(for: project.id).entries.contains { $0.text == "original\n" })
    }

    @Test func stopAtSpawnHandoffKeepsOwnershipThroughFinalization() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = RunJournal(url: folder.appendingPathComponent("runs.json"))
        weak var owner: ProcessSupervisor?
        var stopRequested = false
        let workspaces = WorkspaceOperations(journal: journal)
        await workspaces.recover()
        let supervisor = ProcessSupervisor(workspaces: workspaces, output: .init(), prepareGuided: { verified in
            .init(invocation: .init(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                                    folder: verified.snapshot.project.folderURL, environment: [:]), launchDirectory: nil)
        }, stateHandler: { id, state in
            if state.phase == .launching, state.processID != nil, !stopRequested {
                stopRequested = true
                owner?.stop(projectID: id)
                #expect(owner?.canStart(projectID: id) == false)
            }
        })
        owner = supervisor
        _ = try #require(supervisor.start(try verifiedRunFixture(project)))
        try await until { stopRequested }
        #expect(await supervisor.stopAll())
        #expect(supervisor.activeProjectIDs.isEmpty)
        #expect(journal.recover()?.isEmpty == true)
    }

    @Test func unconfirmedLaunchTransfersToRecoveryUntilVerifiedReboot() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("runs.json")
        let boot = UUID(), nextBoot = UUID()
        let journal = RunJournal(url: url, bootSession: { boot })
        let runner = ProjectRunner(journal: journal, prepareGuided: { _ in
            throw ProcessLauncherError.ownershipObservationFailed("fixture")
        })
        await runner.recoverStaleRuns()
        let verified = try verifiedRunFixture(project)
        let runID = try #require(runner.start(verified))
        try await until { runner.state(for: project.id)?.phase == .failed }
        #expect(!runner.canStop(projectID: project.id))
        #expect(!runner.canStart(projectID: project.id))
        #expect(!runner.canRemove(projectID: project.id))
        #expect(!runner.workspaces.finishRun(projectID: project.id, owner: runID))
        #expect(!runner.workspaces.hasDependencyOwnership(projectID: project.id))
        #expect(runner.recoveryIssue?.contains("Restart this Mac") == true)
        #expect(!(await runner.stopAll()))

        let scope = verified.snapshot.inspection.scope
        let relaunched = ProjectRunner(journal: journal)
        await relaunched.recoverStaleRuns()
        #expect(!relaunched.canStart(projectID: project.id))
        #expect(throws: WorkspaceLeaseError.conflict) {
            try relaunched.workspaces.claimDependencyInstall(projectID: UUID(), scope: scope, owner: UUID())
        }
        let unknown = ProjectRunner(journal: RunJournal(url: url, bootSession: { throw CocoaError(.fileReadUnknown) }))
        await unknown.recoverStaleRuns()
        #expect(!unknown.canStart(projectID: project.id))

        let rebooted = ProjectRunner(journal: RunJournal(url: url, bootSession: { nextBoot }))
        await rebooted.recoverStaleRuns()
        #expect(rebooted.recoveryIssue == nil)
        #expect(rebooted.canStart(projectID: project.id))
        #expect(rebooted.canRemove(projectID: project.id))
        #expect(await rebooted.stopAll())
        #expect(journal.recover()?.isEmpty == true)
    }

    @Test func earlyExitPreservesStatusAndOutputWithoutRetry() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var preparations = 0
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")), prepareGuided: { verified in
            preparations += 1
            return .init(invocation: .init(executable: URL(fileURLWithPath: "/bin/sh"),
                                           arguments: ["-c", "printf 'early stderr\\n' >&2; exit 7"],
                                           folder: verified.snapshot.project.folderURL, environment: [:]), launchDirectory: nil)
        })
        await runner.recoverStaleRuns()
        _ = try #require(runner.start(try verifiedRunFixture(project)))
        try await until { runner.activeProjectIDs.isEmpty }
        let state = try #require(runner.state(for: project.id))
        #expect(state.phase == .failed)
        #expect(state.message?.contains("status 7") == true)
        #expect(runner.output.buffer(for: project.id).entries.contains { $0.stream == .stderr && $0.text.contains("early stderr") })
        #expect(preparations == 1)
    }

    @Test func missingMiseDoesNotInstallOrFallBack() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tools = ManagedToolchain(root: folder.appendingPathComponent("missing-tools"), verifiedProvider: { nil }, run: { _, _ in
            Issue.record("Run must not invoke an unverified provider or a workload")
            return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: -1, timedOut: false)
        })
        let mise = PrivateMiseProvisioning(root: folder.appendingPathComponent("missing-mise"), download: { _, _ in
            Issue.record("Run must not acquire a provider")
        })
        let managed = ManagedStoreOperations(mise: mise, tools: tools)
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")),
                                   prepareGuided: { try await managed.prepareGuided($0) })
        await runner.recoverStaleRuns()
        _ = try #require(runner.start(try verifiedRunFixture(project)))
        try await until { runner.activeProjectIDs.isEmpty }
        #expect(runner.state(for: project.id)?.phase == .failed)
        #expect(runner.state(for: project.id)?.message?.contains("verified private mise") == true)
        #expect(runner.state(for: project.id)?.processID == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("missing-tools").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("missing-mise").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("runs.json").path))
        #expect(await runner.stopAll())
    }

    @Test func guidedStartWithoutPreparationFailsWithoutLaunching() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = RunJournal(url: folder.appendingPathComponent("runs.json"))
        let runner = ProjectRunner(journal: journal)
        await runner.recoverStaleRuns()
        _ = try #require(runner.start(try verifiedRunFixture(project)))
        try await until { runner.activeProjectIDs.isEmpty }
        let state = try #require(runner.state(for: project.id))
        #expect(state.phase == .failed)
        #expect(state.message?.contains("tool store is unavailable") == true)
        #expect(state.processID == nil)
        #expect(!FileManager.default.fileExists(atPath: journal.url.path))
    }

    @Test func legacyStartDoesNotSelectDefaultPrepareOrClaimWorkspace() async throws {
        let (folder, guided) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = Project(id: UUID(), folderPath: folder.path)
        let journal = RunJournal(url: folder.appendingPathComponent("runs.json"))
        let runner = ProjectRunner(journal: journal, prepareGuided: { _ in
            Issue.record("Scriptless registrations must not prepare a launch")
            throw CancellationError()
        })
        await runner.recoverStaleRuns()
        #expect(throws: ManagedStoreError.stale) { try verifiedRunFixture(legacy) }
        #expect(runner.states.isEmpty)
        #expect(runner.activeProjectIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: journal.url.path))
        let owner = UUID()
        let scope = try WorkspaceScope(folder: folder, metadata: ProjectMetadataReader.inspect(folder))
        try runner.workspaces.claimSetup(projectID: guided.id, scope: scope, owner: owner)
        runner.workspaces.releaseSetup(projectID: guided.id, owner: owner)
        #expect(runner.canRemove(projectID: legacy.id))
    }

    private func fixture() throws -> (URL, Project) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(#"{"scripts":{"dev":"echo original","preview":"echo preview"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
        let project = Project(id: UUID(), folderPath: folder.path, guidedScript: "dev", guidedVersions: try testVersions())
        return (folder, project)
    }

    private func until(_ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(check())
    }
}
