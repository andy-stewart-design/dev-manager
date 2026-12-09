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
        #expect(throws: WorkspaceLeaseError.conflict) { try leases.acquire(scope(second), owner: UUID()) }
        leases.release(owner: owner)
        try leases.acquire(scope(second), owner: UUID())
    }

    @Test func missingRegistrationKeepsPhysicalScopeWithoutBlockingUnrelatedVisits() throws {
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
        try leases.check(scope(unrelated), owner: UUID())
        #expect(throws: WorkspaceLeaseError.conflict) { try leases.check(scope(physical), owner: UUID()) }

        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: base.appendingPathComponent("absent"))
        #expect(throws: WorkspaceLeaseError.conflict) { try leases.check(scope(unrelated), owner: UUID()) }
    }
}
