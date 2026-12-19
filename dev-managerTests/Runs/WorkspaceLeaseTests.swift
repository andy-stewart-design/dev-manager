import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite struct WorkspaceLeaseTests {
    @Test func conflictsByAliasAncestryAndWorkspaceButNotPrefix() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("repo")
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let separate = base.appendingPathComponent("repo-other")
        for folder in [first, second, separate] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        let manifest = root.appendingPathComponent("package.json")
        try Data(#"{"workspaces":["first","second"]}"#.utf8).write(to: manifest)

        func scope(_ folder: URL) throws -> WorkspaceScope {
            try WorkspaceScope(folder: folder, metadata: ProjectMetadataReader.inspect(folder))
        }
        let leases = WorkspaceLeaseRegistry()
        let owner = UUID()
        try leases.acquire(scope(first), owner: owner) // No package.json, still shares workspace.
        for conflict in [alias, second, root] {
            #expect(throws: WorkspaceLeaseError.conflict) { try leases.acquire(scope(conflict), owner: UUID()) }
        }
        try leases.acquire(scope(separate), owner: UUID())

        leases.release(owner: owner)
        try Data(#"{"workspaces":true}"#.utf8).write(to: manifest)
        try leases.acquire(scope(first), owner: owner)
        try leases.acquire(scope(second), owner: UUID())
    }

    @Test func installReservesOuterWorkspaceWithoutBlockingUnrelatedProjects() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"workspaces":["**"]}"#, "outer/package.json")
        try fixture.write("gitdir: unused", "outer/checkout/.git")
        for path in ["outer/checkout/app", "outer/sibling", "unrelated"] {
            try fixture.write("{}", path + "/package.json")
        }
        let leases = WorkspaceLeaseRegistry()
        func scope(_ path: String) throws -> WorkspaceScope {
            try ProjectMetadataReader.dependencyInputs(fixture.url(path), tool: .npm).scope
        }
        try leases.acquire(scope("outer/checkout/app"), owner: UUID())
        #expect(throws: WorkspaceLeaseError.conflict) { try leases.acquire(scope("outer/sibling"), owner: UUID()) }
        try leases.acquire(scope("unrelated"), owner: UUID())
    }

    @Test(arguments: ["node_modules", "pnpm-lock.yaml"])
    func linkedInstallOutputsConflictAcrossSeparateProjects(name: String) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        for project in ["first", "second", "third"] { try fixture.write("{}", project + "/package.json") }
        if name == "node_modules" {
            _ = try fixture.directory("first/node_modules")
        } else {
            try fixture.write("", "first/pnpm-lock.yaml")
        }
        try FileManager.default.createSymbolicLink(at: fixture.url("second/" + name), withDestinationURL: fixture.url("first/" + name))
        func install(_ project: String) throws -> WorkspaceScope {
            try ProjectMetadataReader.dependencyInputs(fixture.url(project), tool: .pnpm).scope
        }
        let leases = WorkspaceLeaseRegistry()
        try leases.acquire(install("first"), owner: UUID())
        #expect(throws: WorkspaceLeaseError.conflict) { try leases.acquire(install("second"), owner: UUID()) }
        try leases.acquire(install("third"), owner: UUID())
    }

    @Test func liveCheckDetectsWorkspaceExpansionAfterReservation() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{}", "repo/first/package.json")
        try fixture.write("{}", "repo/second/package.json")
        let first = try ProjectInspection(fixture.url("repo/first")).scope
        let second = try ProjectInspection(fixture.url("repo/second")).scope
        let leases = WorkspaceLeaseRegistry()
        let owner = UUID()
        try leases.acquire(first, owner: UUID())
        try leases.acquire(second, owner: owner)
        try await leases.check(second, owner: owner)
        try fixture.write(#"{"workspaces":["first","second"]}"#, "repo/package.json")
        await #expect(throws: WorkspaceLeaseError.conflict) { try await leases.check(second, owner: owner) }
    }

    @Test func missingRegistrationKeepsPhysicalScopeWithoutBlockingUnrelatedVisits() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let physical = base.appendingPathComponent("physical")
        let unrelated = base.appendingPathComponent("unrelated")
        let alias = base.appendingPathComponent("registration")
        for directory in [physical, unrelated] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physical)
        func scope(_ folder: URL) throws -> WorkspaceScope {
            try WorkspaceScope(folder: folder, metadata: ProjectMetadataReader.inspect(folder))
        }
        let leases = WorkspaceLeaseRegistry()
        try leases.acquire(scope(alias), owner: UUID())
        try FileManager.default.removeItem(at: alias)
        try await leases.check(scope(unrelated), owner: UUID())
        await #expect(throws: WorkspaceLeaseError.conflict) { try await leases.check(scope(physical), owner: UUID()) }

        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: base.appendingPathComponent("absent"))
        await #expect(throws: WorkspaceLeaseError.conflict) { try await leases.check(scope(unrelated), owner: UUID()) }
    }

    @Test func exclusiveInstallConflictsInBothDirectionsAndSurvivesRecovery() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let exclusive = try WorkspaceScope(folder: first, reservationRoot: first.path, exclusive: true)
        let ordinary = try WorkspaceScope(folder: second, reservationRoot: second.path, exclusive: false)
        let run = try WorkspaceScope(folder: second, metadata: ProjectMetadataReader.inspect(second))
        let boot = UUID(), nextBoot = UUID(), installID = UUID(), otherID = UUID(), owner = UUID()
        let url = base.appendingPathComponent("runs.json")
        let journal = RunJournal(url: url, bootSession: { boot })
        let live = WorkspaceOperations(journal: journal)
        await live.recover()

        try live.claimRun(projectID: otherID, scope: run, owner: owner)
        #expect(throws: WorkspaceLeaseError.conflict) {
            try live.claimDependencyInstall(projectID: installID, scope: exclusive, owner: UUID())
        }
        #expect(live.finishRun(projectID: otherID, owner: owner))
        try live.claimSetup(projectID: otherID, scope: run, owner: owner)
        #expect(throws: WorkspaceLeaseError.conflict) {
            try live.claimDependencyInstall(projectID: installID, scope: exclusive, owner: UUID())
        }
        live.releaseSetup(projectID: otherID, owner: owner)
        try live.claimDependencyInstall(projectID: otherID, scope: ordinary, owner: owner)
        #expect(throws: WorkspaceLeaseError.conflict) {
            try live.claimDependencyInstall(projectID: installID, scope: exclusive, owner: UUID())
        }
        #expect(live.finishDependencyInstall(projectID: otherID, owner: owner, cleanupConfirmed: true))

        try live.claimDependencyInstall(projectID: installID, scope: exclusive, owner: owner)
        try await live.check(projectID: installID, scope: exclusive, owner: owner)
        #expect(throws: WorkspaceLeaseError.conflict) { try live.claimRun(projectID: otherID, scope: run, owner: UUID()) }
        #expect(throws: WorkspaceLeaseError.conflict) { try live.claimSetup(projectID: otherID, scope: run, owner: UUID()) }
        #expect(throws: WorkspaceLeaseError.conflict) {
            try live.claimDependencyInstall(projectID: otherID, scope: ordinary, owner: UUID())
        }
        #expect(!live.finishDependencyInstall(projectID: installID, owner: owner, cleanupConfirmed: false))
        #expect(journal.recover()?.first?.scope == exclusive)

        let sameBoot = WorkspaceOperations(journal: journal)
        await sameBoot.recover()
        #expect(sameBoot.hasDependencyOwnership(projectID: installID))
        #expect(throws: WorkspaceLeaseError.conflict) { try sameBoot.claimRun(projectID: otherID, scope: run, owner: UUID()) }
        let rebooted = WorkspaceOperations(journal: RunJournal(url: url, bootSession: { nextBoot }))
        await rebooted.recover()
        try rebooted.claimRun(projectID: otherID, scope: run, owner: owner)
    }

    @Test func ordinaryInstallRefreshKeepsPhysicalReservationAndFollowsRegistrationAlias() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let checkout = base.appendingPathComponent("checkout")
        let selected = checkout.appendingPathComponent("selected")
        let other = base.appendingPathComponent("other")
        for folder in [selected, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
        let install = try WorkspaceScope(folder: alias, reservationRoot: checkout.path, exclusive: false)
        let physicalTarget = try WorkspaceScope.Directory(selected)
        let physicalRoot = try WorkspaceScope.Directory(checkout)
        #expect(install.target == physicalTarget)
        #expect(install.workspace == physicalRoot)
        #expect(!install.exclusive)
        // Legacy scope fields had no exclusivity bit.
        let legacy = try WorkspaceScope(folder: alias, metadata: ProjectMetadataReader.inspect(alias))
        let encoded = try JSONEncoder().encode(legacy)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(fields["reservation"] == nil)
        #expect(try JSONDecoder().decode(WorkspaceScope.self, from: encoded) == legacy)
        #expect(throws: WorkspaceLeaseError.changed) {
            try WorkspaceScope(folder: alias, reservationRoot: "checkout", exclusive: false)
        }

        let leases = WorkspaceLeaseRegistry()
        leases.retainRecovered(install, owner: UUID())
        // Broader generic metadata must not replace the saved install root.
        try Data("{}".utf8).write(to: base.appendingPathComponent("package.json"))
        let independent = try WorkspaceScope(folder: other, reservationRoot: other.path, exclusive: false)
        let checkoutScope = try WorkspaceScope(folder: checkout, reservationRoot: checkout.path, exclusive: false)
        try await leases.check(independent, owner: UUID())
        await #expect(throws: WorkspaceLeaseError.conflict) { try await leases.check(checkoutScope, owner: UUID()) }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
        await #expect(throws: WorkspaceLeaseError.conflict) { try await leases.check(independent, owner: UUID()) }
        await #expect(throws: WorkspaceLeaseError.conflict) { try await leases.check(checkoutScope, owner: UUID()) }
    }
}
