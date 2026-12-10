import Foundation
import Testing
@testable import dev_manager

@Suite(.serialized)
struct ProjectRunnerTests {

@Test @MainActor
func dependencyClaimSurvivesSameBootAndOnlyVerifiedRebootRetiresIt() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "exit 0")
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project.folderURL)
    let aliasScope = try WorkspaceScope(folder: alias, metadata: ProjectMetadataReader.inspect(alias))
    let scope = try WorkspaceScope(folder: project.folderURL, metadata: ProjectMetadataReader.inspect(project.folderURL))
    let independent = root.appendingPathComponent("independent")
    try FileManager.default.createDirectory(at: independent, withIntermediateDirectories: false)
    let independentScope = try WorkspaceScope(folder: independent, metadata: ProjectMetadataReader.inspect(independent))
    let boot = UUID(), nextBoot = UUID(), owner = UUID()
    let url = root.appendingPathComponent("runs.json")
    let journal = RunJournal(url: url, bootSession: { boot })
    do {
        let runner = ProjectRunner(journal: journal)
        await runner.recoverStaleRuns()
        try runner.claimDependencyInstall(projectID: project.id, scope: scope, owner: owner)
        try runner.checkSetup(projectID: project.id, scope: scope, owner: owner)
        runner.releaseSetup(projectID: project.id, owner: owner)
        #expect(!runner.finishDependencyInstall(projectID: project.id, owner: UUID(), cleanupConfirmed: true))
        #expect(!runner.canRemove(projectID: project.id))
        #expect(!(await runner.stopAll()))
        #expect(!runner.finishDependencyInstall(projectID: project.id, owner: owner, cleanupConfirmed: false))
    }

    let relaunched = ProjectRunner(journal: journal)
    await relaunched.recoverStaleRuns()
    #expect(relaunched.recoveryIssue?.contains("dependency installation") == true)
    let otherID = UUID()
    #expect(throws: WorkspaceLeaseError.conflict) { try relaunched.claimSetup(projectID: otherID, scope: aliasScope, owner: UUID()) }
    // An unrelated operation can record and clear alongside the unresolved one.
    let otherOwner = UUID()
    try relaunched.claimDependencyInstall(projectID: otherID, scope: independentScope, owner: otherOwner)
    await relaunched.recoverStaleRuns()
    #expect(relaunched.finishDependencyInstall(projectID: otherID, owner: otherOwner, cleanupConfirmed: true))
    #expect(relaunched.canRemove(projectID: otherID))
    #expect(!relaunched.canRemove(projectID: project.id))

    let unknownBoot = ProjectRunner(journal: RunJournal(url: url, bootSession: { throw CocoaError(.fileReadUnknown) }))
    await unknownBoot.recoverStaleRuns()
    #expect(!unknownBoot.canRemove(projectID: project.id))

    let rebooted = ProjectRunner(journal: RunJournal(url: url, bootSession: { nextBoot }))
    await rebooted.recoverStaleRuns()
    #expect(rebooted.recoveryIssue == nil)
    #expect(rebooted.canRemove(projectID: project.id))
    try rebooted.claimSetup(projectID: otherID, scope: aliasScope, owner: UUID())
}

@Test @MainActor
func dependencyClaimFailsClosedOnJournalErrors() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "exit 0")
    let scope = try WorkspaceScope(folder: project.folderURL, metadata: ProjectMetadataReader.inspect(project.folderURL))
    let url = root.appendingPathComponent("runs.json")
    let backup = root.appendingPathComponent("prior-runs.json")
    let boot = UUID(), owner = UUID()
    let runner = ProjectRunner(journal: RunJournal(url: url, bootSession: { boot }))
    await runner.recoverStaleRuns()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    #expect(throws: ProjectRunnerError.dependencyOwnershipNotRecorded) {
        try runner.claimDependencyInstall(projectID: project.id, scope: scope, owner: owner)
    }
    #expect(runner.canStart(projectID: project.id))
    try FileManager.default.removeItem(at: url)

    try runner.claimDependencyInstall(projectID: project.id, scope: scope, owner: owner)
    try FileManager.default.moveItem(at: url, to: backup)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    #expect(!runner.finishDependencyInstall(projectID: project.id, owner: owner, cleanupConfirmed: true))
    #expect(!runner.canStart(projectID: project.id))
    try FileManager.default.removeItem(at: url)
    try FileManager.default.moveItem(at: backup, to: url)
    let relaunched = ProjectRunner(journal: RunJournal(url: url, bootSession: { boot }))
    await relaunched.recoverStaleRuns()
    #expect(!relaunched.canStart(projectID: project.id))
}

@Test("real run captures cwd and both streams and blocks duplicate start")
@MainActor
func realRunCapturesOutputAndBlocksDuplicateStart() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "printf 'cwd=%s\\n' \"$PWD\"; printf 'stdout-ok\\n'; printf 'stderr-ok\\n' >&2; sleep 30")
    let shell = try makeTestShell(in: root)
    let spawned = try ProcessLauncher.spawn(shell: shell, folder: project.folderURL, command: project.command)
    let stdoutTask = Task.detached { String(data: (try? spawned.stdout.readToEnd()) ?? Data(), encoding: .utf8) ?? "" }
    let stderrTask = Task.detached { String(data: (try? spawned.stderr.readToEnd()) ?? Data(), encoding: .utf8) ?? "" }
    try await Task.sleep(for: .milliseconds(200))
    let stopResult = await Task.detached { ProcessLauncher.stop(identity: ProcessIdentity(processID: spawned.processID, processGroupID: spawned.processGroupID, startTime: spawned.startTime)) }.value
    let stdout = await stdoutTask.value
    let stderr = await stderrTask.value
    #expect(stopResult.groupGone)
    #expect(stdout.contains("cwd=") && stdout.contains(project.folderURL.lastPathComponent))
    #expect(stdout.contains("stdout-ok"))
    #expect(stderr.contains("stderr-ok"))

    let runner = ProjectRunner(shellEnvironment: shell, journal: RunJournal(url: root.appendingPathComponent("runs.json")))
    await runner.recoverStaleRuns()
    _ = runner.start(project: project)
    #expect(runner.start(project: project) == nil)
    _ = await runner.stopAll()
}

@Test("stop owns ordinary children without touching a separate run")
@MainActor
func stopOwnsChildrenAndIsolatesRuns() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let firstFolder = root.appendingPathComponent("first", isDirectory: true)
    let secondFolder = root.appendingPathComponent("second", isDirectory: true)
    try FileManager.default.createDirectory(at: firstFolder, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: false)
    let childFile = root.appendingPathComponent("child.pid")
    let shell = try makeTestShell(in: root)
    let first = try ProcessLauncher.spawn(shell: shell, folder: firstFolder, command: "sleep 60 & child=$!; printf '%s\\n' \"$child\" > '\(childFile.path)'; wait $child")
    let second = try ProcessLauncher.spawn(shell: shell, folder: secondFolder, command: "sleep 60")
    defer {
        _ = ProcessLauncher.stop(identity: ProcessIdentity(processID: first.processID, processGroupID: first.processGroupID, startTime: first.startTime))
        _ = ProcessLauncher.stop(identity: ProcessIdentity(processID: second.processID, processGroupID: second.processGroupID, startTime: second.startTime))
    }

    try await waitForFile(childFile)
    let childPID = Int32(try String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
    _ = await Task.detached { ProcessLauncher.stop(identity: ProcessIdentity(processID: first.processID, processGroupID: first.processGroupID, startTime: first.startTime)) }.value
    // The child is the safety proof. macOS may briefly retain a killed group's
    // zombie bookkeeping after the finite escalation, which is reported rather
    // than hidden by the launcher.
    #expect(!ProcessLauncher.isGroupAlive(childPID))
    #expect(ProcessLauncher.isGroupAlive(second.processGroupID))
    _ = await Task.detached { ProcessLauncher.stop(identity: ProcessIdentity(processID: second.processID, processGroupID: second.processGroupID, startTime: second.startTime)) }.value
}

@Test("concurrent stop requests share one cleanup barrier")
@MainActor
func concurrentStopRequestsShareOneCleanupBarrier() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "sleep 30")
    let runner = ProjectRunner(shellEnvironment: try makeTestShell(in: root), journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = runner.start(project: project)
    runner.stop(projectID: project.id)
    runner.stop(projectID: project.id)
    #expect(await runner.stopAll())
    #expect(!runner.activeProjectIDs.contains(project.id))
}

@Test("Custom launch stops rather than retaining an unrecorded process")
@MainActor
func customJournalWriteFailureStopsRun() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "sleep 30")
    let journalFolder = root.appendingPathComponent("journal")
    let journal = RunJournal(url: journalFolder.appendingPathComponent("runs.json"))
    let runner = ProjectRunner(shellEnvironment: try makeTestShell(in: root), journal: journal)
    await runner.recoverStaleRuns()
    // Journal lookup still sees ENOENT, but saving cannot create the parent
    // directory over a dangling link. No permissions assumptions are needed.
    try FileManager.default.createSymbolicLink(at: journalFolder, withDestinationURL: root.appendingPathComponent("absent"))
    try #require(journal.recover()?.isEmpty == true)
    #expect(runner.start(project: project) != nil)
    for _ in 0..<120 where runner.activeProjectIDs.contains(project.id) {
        try await Task.sleep(for: .milliseconds(25))
    }
    let state = runner.state(for: project.id)
    #expect(state?.phase == .failed)
    #expect(state?.message?.contains("process ownership could not be recorded") == true)
    #expect(runner.canStart(projectID: project.id))
    #expect(await runner.stopAll())
}

@Test("Child identity requires the expected parent")
func childIdentityRequiresExpectedParent() {
    let pid = getpid()
    var group: pid_t = 0
    var seconds: UInt64 = 0
    var micros: UInt32 = 0
    #expect(dm_child_process_identity(pid, getppid(), &group, &seconds, &micros) == 1)
    #expect(group == getpgrp())
    #expect(seconds > 0)
    #expect(dm_child_process_identity(pid, pid, &group, &seconds, &micros) == -ESTALE)
}

@Test("Quit rechecks startup recovery without trusting a discarded record")
@MainActor
func quitRechecksStartupRecovery() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "sleep 30")
    let shell = try makeTestShell(in: root)
    let fixture = try ProcessLauncher.spawn(shell: shell, folder: project.folderURL, command: project.command)
    let identity = ProcessIdentity(processID: fixture.processID, processGroupID: fixture.processGroupID, startTime: fixture.startTime)
    defer { _ = ProcessLauncher.stop(identity: identity) }
    let staleIdentity = ProcessIdentity(processID: identity.processID, processGroupID: identity.processGroupID,
                                        startTime: .init(seconds: 0, microseconds: 0))
    let journal = RunJournal(url: root.appendingPathComponent("runs.json"))
    let scope = try WorkspaceScope(folder: project.folderURL, metadata: ProjectMetadataReader.inspect(project.folderURL))
    try #require(journal.record(projectID: project.id, identity: staleIdentity, scope: scope))
    let runner = ProjectRunner(shellEnvironment: shell, journal: journal)
    await runner.recoverStaleRuns()
    #expect(runner.recoveryIssue != nil)
    #expect(!runner.canStart(projectID: project.id))
    try FileManager.default.removeItem(at: journal.url)
    #expect(!(await runner.stopAll()))
    #expect(kill(identity.processID, 0) == 0)

    #expect(await Task.detached { ProcessLauncher.stop(identity: identity) }.value.groupGone)
    #expect(await runner.stopAll())
    #expect(runner.recoveryIssue == nil)
    #expect(runner.canStart(projectID: project.id))
}

@Test("high-rate short lines stay bounded")
@MainActor
func highRateShortLinesStayBounded() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "/usr/bin/yes x | /usr/bin/head -c 500000; sleep 1")
    let runner = ProjectRunner(shellEnvironment: try makeTestShell(in: root), journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = runner.start(project: project)
    try await waitForInactiveState(runner, projectID: project.id)
    let state = runner.state(for: project.id)
    let retainedBytes = state?.logs.reduce(0) { $0 + $1.text.utf8.count } ?? 0
    #expect(retainedBytes <= LogBuffer.maximumBytes)
    #expect(state?.logs.count ?? 0 <= LogBuffer.maximumEntries)
    #expect(state?.didTruncateLogs == true)
    #expect(state?.logs.contains { $0.text.contains("truncated") || $0.text.contains("dropped") } == true)
}

@Test("unterminated output is capped and marked")
@MainActor
func unterminatedOutputIsCappedAndMarked() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "/usr/bin/head -c 131072 /dev/zero | /usr/bin/tr '\\0' x; sleep 1")
    let runner = ProjectRunner(shellEnvironment: try makeTestShell(in: root), journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = runner.start(project: project)
    try await waitForInactiveState(runner, projectID: project.id)
    let state = runner.state(for: project.id)
    let retainedBytes = state?.logs.reduce(0) { $0 + $1.text.utf8.count } ?? 0
    #expect(retainedBytes <= LogBuffer.maximumBytes)
    #expect(state?.logs.contains { $0.text.contains("unterminated") || $0.text.contains("truncated") } == true)
}

@Test("missing command reports an actionable launch result")
@MainActor
func missingCommandIsVisible() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, command: "dev-manager-command-that-does-not-exist-\(UUID().uuidString)")
    let runner = ProjectRunner(shellEnvironment: try makeTestShell(in: root), journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = runner.start(project: project)
    try await waitForInactiveState(runner, projectID: project.id)
    let state = runner.state(for: project.id)
    #expect(state?.message?.contains("127") == true || state?.logs.contains { $0.text.contains("command not found") } == true)
    #expect(state?.logs.contains { $0.stream == .stderr } == true)
}
}

@MainActor
private func waitForInactiveState(_ runner: ProjectRunner, projectID: UUID) async throws {
    for _ in 0..<160 {
        if let state = runner.state(for: projectID), !state.isActive { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("Timed out waiting for command exit: \(runner.state(for: projectID)?.message ?? runner.recoveryIssue ?? "no state")")
}

@MainActor
private func waitForFile(_ url: URL) async throws {
    for _ in 0..<100 {
        if FileManager.default.fileExists(atPath: url.path) { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("Timed out waiting for child PID file")
}

@MainActor
private func makeRunnerTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("dev-manager-runner-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

@MainActor
private func makeTestShell(in root: URL) throws -> ShellEnvironment {
    let zshDirectory = root.appendingPathComponent("empty-zsh", isDirectory: true)
    let homeDirectory = root.appendingPathComponent("empty-home", isDirectory: true)
    try FileManager.default.createDirectory(at: zshDirectory, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: homeDirectory, withIntermediateDirectories: false)
    return try ShellEnvironment.currentZsh(homeDirectory: homeDirectory, zdotdir: zshDirectory)
}

@MainActor
private func makeProject(in root: URL, command: String) throws -> Project {
    let folder = root.appendingPathComponent("project-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return try Project(folderURL: folder, command: command)
}
