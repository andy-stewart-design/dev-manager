import Foundation
import Testing
@testable import dev_manager

@MainActor
func verifiedRunFixture(_ project: Project) throws -> VerifiedProject {
    let pairing = ManagedToolchain.Selection(node: .init(tool: .node, version: "24.2.0")!,
        nodeExecutable: URL(fileURLWithPath: "/fixture/node"), manager: .init(tool: .npm, version: "11.0.0")!,
        managerEntry: URL(fileURLWithPath: "/fixture/npm"), bundledNpm: true)
    return try VerifiedProject(snapshot: ProjectSnapshot(project), pairing: pairing)
}

@MainActor
@Suite(.serialized)
struct GuidedRunTests {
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
                "-c", #"if read -r line; then exit 11; fi; test -z "${HOME+x}" || exit 12; /bin/pwd -P; printf '%s\n' "$1" "$FIXTURE_VALUE"; printf 'stderr-ok\n' >&2; exec /bin/sleep 30"#,
                "fixture", argument
            ], folder: verified.snapshot.project.folderURL, environment: ["FIXTURE_VALUE": environmentValue]), launchDirectory: launch)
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
        #expect(live.phase == .running)
        #expect(live.id == run)
        #expect(FileManager.default.fileExists(atPath: launch.path))
        #expect(runner.beginTermination())
        #expect(await runner.stopAll())
        #expect(runner.activeProjectIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: launch.path))
    }

    @Test(arguments: ["script", "selection", "target", "versions", "cancel"])
    func pendingRechecksInputsOrWaitsForCancelledPreparation(change: String) async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let launch = folder.appendingPathComponent("private-launch")
        try FileManager.default.createDirectory(at: launch, withIntermediateDirectories: false)
        var current = project
        current.guidedVersions = try GuidedVersions(node: ManagedToolchain.Pin(tool: .node, version: "24.2.0"))
        let initial = current
        var resume: CheckedContinuation<Void, Never>?
        let runner = ProjectRunner(journal: RunJournal(url: folder.appendingPathComponent("runs.json")), prepareGuided: { verified in
            #expect(verified.snapshot.project.guidedVersions == initial.guidedVersions)
            await withCheckedContinuation { resume = $0 }
            return .init(invocation: .init(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["must not start"],
                                           folder: verified.snapshot.project.folderURL, environment: [:]), launchDirectory: launch)
        }, currentProject: { _ in current })
        await runner.recoverStaleRuns()
        _ = try #require(runner.start(try verifiedRunFixture(initial)))
        try await until { resume != nil }
        let cancel = change == "cancel"
        if cancel {
            runner.stop(projectID: project.id)
            #expect(runner.activeProjectIDs.contains(project.id))
            #expect(runner.start(try verifiedRunFixture(project)) == nil)
        } else if change == "selection" {
            current.guidedScript = "preview"
        } else if change == "versions" {
            current.guidedVersions = try GuidedVersions(node: ManagedToolchain.Pin(tool: .node, version: "24.10.0"))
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

    @Test func stopAtSpawnHandoffKeepsOwnershipThroughFinalization() async throws {
        let (folder, project) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = RunJournal(url: folder.appendingPathComponent("runs.json"))
        weak var owner: ProcessSupervisor?
        var stopRequested = false
        let supervisor = ProcessSupervisor(journal: journal, output: .init(), prepareGuided: { verified in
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
        #expect(throws: ProjectMetadata.Diagnostic.self) { try verifiedRunFixture(legacy) }
        #expect(runner.states.isEmpty)
        #expect(runner.activeProjectIDs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: journal.url.path))
        let owner = UUID()
        let scope = try WorkspaceScope(folder: folder, metadata: ProjectMetadataReader.inspect(folder))
        try runner.claimSetup(projectID: guided.id, scope: scope, owner: owner)
        runner.releaseSetup(projectID: guided.id, owner: owner)
        #expect(runner.canRemove(projectID: legacy.id))
    }

    private func fixture() throws -> (URL, Project) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(#"{"scripts":{"dev":"echo original","preview":"echo preview"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
        let project = Project(id: UUID(), folderPath: folder.path, guidedScript: "dev")
        return (folder, project)
    }

    private func until(_ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(check())
    }
}
