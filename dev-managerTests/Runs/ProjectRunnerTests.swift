import Darwin
import Foundation
import Testing
@testable import dev_manager

@Suite(.serialized)
struct ProjectRunnerTests {

@Test @MainActor
func dependencyClaimSurvivesSameBootAndOnlyVerifiedRebootRetiresIt() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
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
        try runner.workspaces.claimDependencyInstall(projectID: project.id, scope: scope, owner: owner)
        try await runner.workspaces.check(projectID: project.id, scope: scope, owner: owner)
        runner.workspaces.releaseSetup(projectID: project.id, owner: owner)
        #expect(!runner.workspaces.finishDependencyInstall(projectID: project.id, owner: UUID(), cleanupConfirmed: true))
        #expect(!runner.canRemove(projectID: project.id))
        #expect(!(await runner.stopAll()))
        #expect(!runner.workspaces.finishDependencyInstall(projectID: project.id, owner: owner, cleanupConfirmed: false))
    }

    let relaunched = ProjectRunner(journal: journal)
    await relaunched.recoverStaleRuns()
    #expect(relaunched.recoveryIssue?.contains("dependency installation") == true)
    let otherID = UUID()
    #expect(throws: WorkspaceLeaseError.conflict) { try relaunched.workspaces.claimSetup(projectID: otherID, scope: aliasScope, owner: UUID()) }
    // An unrelated operation can record and clear alongside the unresolved one.
    let otherOwner = UUID()
    try relaunched.workspaces.claimDependencyInstall(projectID: otherID, scope: independentScope, owner: otherOwner)
    await relaunched.recoverStaleRuns()
    #expect(relaunched.workspaces.finishDependencyInstall(projectID: otherID, owner: otherOwner, cleanupConfirmed: true))
    #expect(relaunched.canRemove(projectID: otherID))
    #expect(!relaunched.canRemove(projectID: project.id))

    let unknownBoot = ProjectRunner(journal: RunJournal(url: url, bootSession: { throw CocoaError(.fileReadUnknown) }))
    await unknownBoot.recoverStaleRuns()
    #expect(!unknownBoot.canRemove(projectID: project.id))

    let rebooted = ProjectRunner(journal: RunJournal(url: url, bootSession: { nextBoot }))
    await rebooted.recoverStaleRuns()
    #expect(rebooted.recoveryIssue == nil)
    #expect(rebooted.canRemove(projectID: project.id))
    try rebooted.workspaces.claimSetup(projectID: otherID, scope: aliasScope, owner: UUID())
}

@Test @MainActor
func gitReservationAllowsQuitButBlocksConflictsUntilVerifiedReboot() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let scope = try GitRepositoryReview(project: project).scope
    let boot = UUID(), nextBoot = UUID(), owner = UUID(), otherID = UUID()
    let url = root.appendingPathComponent("runs.json")
    let journal = RunJournal(url: url, bootSession: { boot })
    let live = ProjectRunner(journal: journal)
    await live.recoverStaleRuns()
    try live.workspaces.claimSetup(projectID: project.id, scope: scope, owner: owner)
    live.workspaces.retainUnconfirmedGitInitialization(projectID: project.id, owner: UUID())
    #expect(!(await live.stopAll()))
    live.workspaces.retainUnconfirmedGitInitialization(projectID: project.id, owner: owner)
    #expect(live.workspaces.mutationProjectIDs.isEmpty)
    #expect(await live.stopAll())
    #expect(journal.recover()?.first?.isGitInitialization == true)

    for sameOrUnknownBoot in [journal, RunJournal(url: url, bootSession: { throw CocoaError(.fileReadUnknown) })] {
        let relaunched = ProjectRunner(journal: sameOrUnknownBoot)
        await relaunched.recoverStaleRuns()
        #expect(relaunched.recoveryIssue?.contains("repository may be partial") == true)
        #expect(!relaunched.canStart(projectID: project.id))
        #expect(throws: WorkspaceLeaseError.conflict) {
            try relaunched.workspaces.claimRun(projectID: otherID, scope: scope, owner: UUID())
        }
        #expect(await relaunched.stopAll())
    }

    let rebooted = ProjectRunner(journal: RunJournal(url: url, bootSession: { nextBoot }))
    await rebooted.recoverStaleRuns()
    #expect(rebooted.recoveryIssue == nil)
    try rebooted.workspaces.claimRun(projectID: otherID, scope: scope, owner: UUID())
}

@Test @MainActor
func gitReservationVetoesQuitUntilPersistenceCanBeVerified() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let scope = try GitRepositoryReview(project: project).scope
    let boot = UUID(), owner = UUID()
    let url = root.appendingPathComponent("runs.json")
    let runner = ProjectRunner(journal: RunJournal(url: url, bootSession: { boot }))
    await runner.recoverStaleRuns()
    try runner.workspaces.claimSetup(projectID: project.id, scope: scope, owner: owner)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    runner.workspaces.retainUnconfirmedGitInitialization(projectID: project.id, owner: owner)
    #expect(!runner.canStart(projectID: project.id))
    #expect(!(await runner.stopAll()))
    #expect(runner.recoveryIssue?.contains("could not be saved") == true)
    try FileManager.default.removeItem(at: url)
    #expect(await runner.stopAll())
    let saved = try Data(contentsOf: url)

    try FileManager.default.removeItem(at: url)
    #expect(!(await runner.stopAll()))
    for invalidJournal in ["corrupt", "[]"] {
        try Data(invalidJournal.utf8).write(to: url)
        #expect(!(await runner.stopAll()))
        #expect(runner.recoveryIssue?.contains("could not be verified") == true)
    }
    try saved.write(to: url)
    #expect(await runner.stopAll())
}

@Test @MainActor
func gitReservationNeverAdoptsCollidingLaunchOrExcusesNonGitUncertainty() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let scope = try GitRepositoryReview(project: project).scope
    let boot = UUID(), owner = UUID()
    let url = root.appendingPathComponent("runs.json")
    let journal = RunJournal(url: url, bootSession: { boot })
    let runner = ProjectRunner(journal: journal)
    await runner.recoverStaleRuns()
    try runner.workspaces.claimSetup(projectID: project.id, scope: scope, owner: owner)
    let launch = journal.recordUnconfirmed(projectID: project.id, scope: scope, owner: owner)
    #expect(launch.recorded)
    runner.workspaces.retainUnconfirmedGitInitialization(projectID: project.id, owner: owner)
    #expect(!(await runner.stopAll()))
    #expect(journal.recover() == [launch.entry])

    var git = launch.entry
    git.unconfirmedLaunchKind = .gitInitialization
    var unrelatedLaunch = launch.entry
    unrelatedLaunch.unconfirmedLaunch = .init(owner: UUID(), boot: boot)
    var install = unrelatedLaunch
    install.dependencyInstall = install.unconfirmedLaunch
    install.unconfirmedLaunch = nil
    var invalidGit = git
    invalidGit.unconfirmedLaunch = nil
    for records in [[git, git], [git, unrelatedLaunch], [git, install], [launch.entry], [invalidGit]] {
        try JSONEncoder().encode(records).write(to: url)
        let relaunched = ProjectRunner(journal: journal)
        #expect(!(await relaunched.stopAll()))
        #expect(relaunched.recoveryIssue != nil)
    }
    try JSONEncoder().encode([git, git]).write(to: url)
    let nextBoot = UUID()
    let rebooted = ProjectRunner(journal: RunJournal(url: url, bootSession: { nextBoot }))
    #expect(!(await rebooted.stopAll()))
    #expect(!rebooted.canStart(projectID: project.id))
}

@Test @MainActor
func legacyUnconfirmedLaunchNeedsABootBaselineBeforeRecovery() throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let scope = try ProjectInspection(project.folderURL).scope
    let url = root.appendingPathComponent("runs.json")
    let old = RunJournalEntry(projectID: project.id.uuidString, pid: 0, pgid: 0,
                              OSprocessStartTime: .init(seconds: 0, microseconds: 0), scope: scope)
    try JSONEncoder().encode([old]).write(to: url)
    let unavailable = RunJournal(url: url, bootSession: { throw CocoaError(.fileReadUnknown) })
    #expect(unavailable.recover() == [old])
    let boot = UUID(), nextBoot = UUID()
    let first = RunJournal(url: url, bootSession: { boot })
    let retained = try #require(first.recover()?.first)
    #expect(retained.unconfirmedLaunch?.boot == boot)
    #expect(first.recover() == [retained])
    #expect(RunJournal(url: url, bootSession: { nextBoot }).recover()?.isEmpty == true)
}

@Test @MainActor
func duplicateOrConflictingMarkersStayBlockedAcrossBoots() throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let scope = try ProjectInspection(project.folderURL).scope
    let url = root.appendingPathComponent("runs.json")
    let marker = RunJournalEntry.BootMarker(owner: UUID(), boot: UUID())
    let launch = RunJournalEntry(projectID: project.id.uuidString, pid: 0, pgid: 0,
                                 OSprocessStartTime: .init(seconds: 0, microseconds: 0), scope: scope,
                                 unconfirmedLaunch: marker)
    var install = launch
    install.unconfirmedLaunch = nil
    install.dependencyInstall = marker
    var invalid = launch
    invalid.dependencyInstall = .init(owner: UUID(), boot: marker.boot)
    let nextBoot = UUID()
    let journal = RunJournal(url: url, bootSession: { nextBoot })
    for entries in [[launch, install], [invalid]] {
        try JSONEncoder().encode(entries).write(to: url)
        #expect(journal.recover() == entries)
    }
}

@Test @MainActor
func dependencyClaimFailsClosedOnJournalErrors() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let scope = try WorkspaceScope(folder: project.folderURL, metadata: ProjectMetadataReader.inspect(project.folderURL))
    let url = root.appendingPathComponent("runs.json")
    let backup = root.appendingPathComponent("prior-runs.json")
    let boot = UUID(), owner = UUID()
    let runner = ProjectRunner(journal: RunJournal(url: url, bootSession: { boot }))
    await runner.recoverStaleRuns()
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    #expect(throws: WorkspaceLeaseError.dependencyOwnershipNotRecorded) {
        try runner.workspaces.claimDependencyInstall(projectID: project.id, scope: scope, owner: owner)
    }
    #expect(runner.canStart(projectID: project.id))
    try FileManager.default.removeItem(at: url)

    try runner.workspaces.claimDependencyInstall(projectID: project.id, scope: scope, owner: owner)
    try FileManager.default.moveItem(at: url, to: backup)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    #expect(!runner.workspaces.finishDependencyInstall(projectID: project.id, owner: owner, cleanupConfirmed: true))
    #expect(!runner.canStart(projectID: project.id))
    try FileManager.default.removeItem(at: url)
    try FileManager.default.moveItem(at: backup, to: url)
    let relaunched = ProjectRunner(journal: RunJournal(url: url, bootSession: { boot }))
    await relaunched.recoverStaleRuns()
    #expect(!relaunched.canStart(projectID: project.id))
}

@Test("guided workspace runs block aliases and peers until cleanup")
@MainActor
func guidedWorkspaceRunsBlockAliasesAndPeersUntilCleanup() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: workspace.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try Data(#"{"workspaces":["first","second"]}"#.utf8).write(to: workspace.appendingPathComponent("package.json"))
    let first = try makeProject(in: workspace, scriptBody: "exec /bin/sleep 30", name: "first")
    let second = try makeProject(in: workspace, scriptBody: "exit 0", name: "second")
    let alias = root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first.folderURL)
    let aliasedFirst = Project(id: UUID(), folderPath: alias.path, guidedScript: "dev", guidedVersions: try testVersions())
    let runner = makeRunner(journal: RunJournal(url: root.appendingPathComponent("runs.json")))
    await runner.recoverStaleRuns()
    _ = try #require(runner.start(try verifiedRunFixture(aliasedFirst)))
    for _ in 0..<100 where runner.state(for: aliasedFirst.id)?.phase == .launching {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(runner.state(for: aliasedFirst.id)?.phase == .running)
    for conflicting in [first, second] {
        #expect(runner.start(try verifiedRunFixture(conflicting)) == nil)
        #expect(runner.state(for: conflicting.id)?.message?.contains("overlap") == true)
        #expect(runner.state(for: conflicting.id)?.processID == nil)
    }
    #expect(await runner.stopAll())
    _ = try #require(runner.start(try verifiedRunFixture(second)))
    try await waitForInactiveState(runner, projectID: second.id)
    #expect(runner.state(for: second.id)?.phase == .exited)
    #expect(await runner.stopAll())
}

@Test("exit observation leaves the child and its status for cleanup")
@MainActor
func observationDoesNotReap() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let process = try spawnFixture(makeProject(in: root, scriptBody: "exit 23"))
    let owned = identity(of: process)
    do {
        try await ProcessLauncher.waitForExitObservation(processID: process.processID)
    } catch {
        _ = ProcessLauncher.stop(identity: owned)
        throw error
    }
    var info = siginfo_t()
    #expect(waitid(P_PID, id_t(process.processID), &info, WEXITED | WNOHANG | WNOWAIT) == 0)
    #expect(info.si_pid == process.processID)
    #expect(ProcessLauncher.stop(identity: owned).exit?.exitCode == 23)
    await #expect(throws: ProcessLauncherError.self) {
        try await ProcessLauncher.waitForExitObservation(processID: process.processID)
    }
}

@Test("cancelling observation neither stops nor reaps the running child")
@MainActor
func cancelExitObservation() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let process = try spawnFixture(makeProject(in: root, scriptBody: "exec /bin/sleep 5"))
    let owned = identity(of: process)
    defer { _ = ProcessLauncher.stop(identity: owned) }

    let observer = Task { try await ProcessLauncher.waitForExitObservation(processID: process.processID) }
    await Task.yield()
    observer.cancel()
    await #expect(throws: CancellationError.self) { try await observer.value }
    // Inspect the leader itself, not the group membership excluding it.
    var info = siginfo_t()
    #expect(waitid(P_PID, id_t(process.processID), &info, WEXITED | WNOHANG | WNOWAIT) == 0)
    #expect(info.si_pid == 0)
}

@Test("stopAll joins cleanup for several active observers")
@MainActor
func stopMultipleLiveRuns() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let runner = makeRunner(journal: RunJournal(url: root.appendingPathComponent("runs.json")))
    await runner.recoverStaleRuns()
    let projects = try (0..<4).map { _ in
        try makeProject(in: root, scriptBody: "echo ready > ready; exec /bin/sleep 15")
    }
    for project in projects {
        #expect(runner.start(try verifiedRunFixture(project)) != nil)
    }
    for project in projects {
        try await waitForFile(project.folderURL.appendingPathComponent("ready"))
    }
    #expect(runner.activeProjectIDs.count == projects.count)
    #expect(await runner.stopAll())
    #expect(runner.activeProjectIDs.isEmpty)
}

@Test("stop owns ordinary children without touching a separate run")
@MainActor
func stopOwnsChildrenAndIsolatesRuns() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let firstProject = try makeProject(in: root, scriptBody: #"/bin/sleep 60 & child=$!; printf '%s\n' "$child" > child.pid; wait "$child""#)
    let secondProject = try makeProject(in: root, scriptBody: "exec /bin/sleep 60")
    let childFile = firstProject.folderURL.appendingPathComponent("child.pid")
    let first = try spawnFixture(firstProject)
    let firstIdentity = identity(of: first)
    defer { _ = ProcessLauncher.stop(identity: firstIdentity) }
    let second = try spawnFixture(secondProject)
    let secondIdentity = identity(of: second)
    defer { _ = ProcessLauncher.stop(identity: secondIdentity) }

    try await waitForFile(childFile)
    let childPID = try #require(Int32(try String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(getpgid(childPID) == first.processGroupID)
    #expect(await Task.detached { ProcessLauncher.stop(identity: firstIdentity) }.value.groupGone)
    #expect(!ProcessLauncher.isGroupAlive(first.processGroupID))
    var secondExit = siginfo_t()
    #expect(waitid(P_PID, id_t(second.processID), &secondExit, WEXITED | WNOHANG | WNOWAIT) == 0)
    #expect(secondExit.si_pid == 0) // The unrelated leader has not exited.
    #expect(await Task.detached { ProcessLauncher.stop(identity: secondIdentity) }.value.groupGone)
}

@Test("concurrent stop requests share one cleanup barrier")
@MainActor
func concurrentStopRequestsShareOneCleanupBarrier() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exec /bin/sleep 30")
    let runner = makeRunner(journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = try #require(runner.start(try verifiedRunFixture(project)))
    runner.stop(projectID: project.id)
    runner.stop(projectID: project.id)
    #expect(await runner.stopAll())
    #expect(!runner.activeProjectIDs.contains(project.id))
}

@Test("Guided launch stops rather than retaining an unrecorded process")
@MainActor
func guidedJournalWriteFailureStopsRun() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exec /bin/sleep 30")
    let journalFolder = root.appendingPathComponent("journal")
    let journal = RunJournal(url: journalFolder.appendingPathComponent("runs.json"))
    let runner = makeRunner(journal: journal)
    await runner.recoverStaleRuns()
    // Journal lookup still sees ENOENT, but saving cannot create the parent
    // directory over a dangling link. No permissions assumptions are needed.
    try FileManager.default.createSymbolicLink(at: journalFolder, withDestinationURL: root.appendingPathComponent("absent"))
    try #require(journal.recover()?.isEmpty == true)
    #expect(runner.start(try verifiedRunFixture(project)) != nil)
    try await waitForInactiveState(runner, projectID: project.id)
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

@Test("startup recovers an old journal with a matching identity")
@MainActor
func recoversMatchingOldJournal() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exec /bin/sleep 30")
    let owned = identity(of: try spawnFixture(project))
    defer { _ = ProcessLauncher.stop(identity: owned) }
    let journal = RunJournal(url: root.appendingPathComponent("runs.json"))
    try #require(journal.record(projectID: project.id, identity: owned)) // Legacy entry without a scope.
    let runner = ProjectRunner(journal: journal)
    await runner.recoverStaleRuns()
    #expect(runner.recoveryIssue == nil)
    #expect(runner.canStart(projectID: project.id))
    var exited = siginfo_t()
    #expect(waitid(P_PID, id_t(owned.processID), &exited, WEXITED | WNOHANG | WNOWAIT) == 0)
    #expect(exited.si_pid == owned.processID)
    #expect(journal.recover()?.isEmpty == true)
}

@Test("Quit rechecks startup recovery without trusting a discarded record")
@MainActor
func quitRechecksStartupRecovery() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exec /bin/sleep 30")
    let fixture = try spawnFixture(project)
    let identity = identity(of: fixture)
    defer { _ = ProcessLauncher.stop(identity: identity) }
    let staleIdentity = ProcessIdentity(processID: identity.processID, processGroupID: identity.processGroupID,
                                        startTime: .init(seconds: 0, microseconds: 0))
    let journal = RunJournal(url: root.appendingPathComponent("runs.json"))
    // Older entries carry process identity but no workspace scope.
    try #require(journal.record(projectID: project.id, identity: staleIdentity))
    let runner = ProjectRunner(journal: journal)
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
    let project = try makeProject(in: root, scriptBody: "/usr/bin/yes x | /usr/bin/head -c 500000; sleep 1")
    let runner = makeRunner(journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = try #require(runner.start(try verifiedRunFixture(project)))
    try await waitForInactiveState(runner, projectID: project.id)
    let output = runner.output.buffer(for: project.id)
    let retainedBytes = output.entries.reduce(0) { $0 + $1.text.utf8.count }
    #expect(retainedBytes <= LogBuffer.maximumBytes)
    #expect(output.entries.count <= LogBuffer.maximumEntries)
    #expect(output.didTruncate)
    #expect(output.entries.contains { $0.text.contains("truncated") || $0.text.contains("dropped") })
}

@Test("unterminated output is capped and marked")
@MainActor
func unterminatedOutputIsCappedAndMarked() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "/usr/bin/head -c 131072 /dev/zero | /usr/bin/tr '\\0' x; sleep 1")
    let runner = makeRunner(journal: RunJournal(url: root.appendingPathComponent("runs.json")))

    await runner.recoverStaleRuns()
    _ = try #require(runner.start(try verifiedRunFixture(project)))
    try await waitForInactiveState(runner, projectID: project.id)
    let output = runner.output.buffer(for: project.id)
    let retainedBytes = output.entries.reduce(0) { $0 + $1.text.utf8.count }
    #expect(retainedBytes <= LogBuffer.maximumBytes)
    #expect(output.entries.contains { $0.text.contains("unterminated") || $0.text.contains("truncated") })
}

@Test("missing prepared executable fails to spawn without fallback")
@MainActor
func missingExecutableIsVisible() async throws {
    let root = try makeRunnerTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root, scriptBody: "exit 0")
    let runner = ProjectRunner(journal: RunJournal(url: root.appendingPathComponent("runs.json")), prepareGuided: { verified in
        .init(invocation: .init(executable: root.appendingPathComponent("missing-executable"), arguments: [],
                                folder: verified.snapshot.project.folderURL, environment: [:]), launchDirectory: nil)
    })
    await runner.recoverStaleRuns()
    _ = try #require(runner.start(try verifiedRunFixture(project)))
    try await waitForInactiveState(runner, projectID: project.id)
    let state = try #require(runner.state(for: project.id))
    #expect(state.phase == .failed)
    #expect(state.processID == nil)
    #expect(state.message?.contains("Could not launch the command") == true)
    #expect(await runner.stopAll())
}
}

@MainActor
private func waitForInactiveState(_ runner: ProjectRunner, projectID: UUID) async throws {
    for _ in 0..<160 {
        if runner.state(for: projectID) != nil, !runner.activeProjectIDs.contains(projectID) { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("Timed out waiting for command exit: \(runner.state(for: projectID)?.message ?? runner.recoveryIssue ?? "no state")")
}

@MainActor
private func waitForFile(_ url: URL) async throws {
    for _ in 0..<100 {
        if let bytes = try? Data(contentsOf: url), bytes.last == 10 { return }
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
private func makeProject(in root: URL, scriptBody: String, name: String = UUID().uuidString) throws -> Project {
    let folder = root.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try Data(#"{"name":"fixture","scripts":{"dev":"/bin/sh fixture.sh"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
    try Data(scriptBody.utf8).write(to: folder.appendingPathComponent("fixture.sh"))
    return Project(id: UUID(), folderPath: folder.path, guidedScript: "dev", guidedVersions: try testVersions())
}

private func fixtureInvocation(folder: URL) -> StructuredInvocation {
    .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["fixture.sh"], folder: folder, environment: [:])
}

@MainActor
private func makeRunner(journal: RunJournal) -> ProjectRunner {
    ProjectRunner(journal: journal, prepareGuided: { verified in
        #expect(verified.script == "dev")
        return .init(invocation: fixtureInvocation(folder: verified.snapshot.project.folderURL), launchDirectory: nil)
    })
}

@MainActor
private func spawnFixture(_ project: Project) throws -> SpawnedProcess {
    let scope = try WorkspaceScope.Directory(project.folderURL)
    guard let target = scope.ancestry.last else { throw WorkspaceLeaseError.changed }
    return try ProcessLauncher.spawn(fixtureInvocation(folder: project.folderURL), target: target)
}

private func identity(of process: SpawnedProcess) -> ProcessIdentity {
    .init(processID: process.processID, processGroupID: process.processGroupID, startTime: process.startTime)
}
