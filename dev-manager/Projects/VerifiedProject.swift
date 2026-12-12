import Foundation

/// The folder and workspace observed together, before or after registration.
struct ProjectInspection {
    let metadata: ProjectMetadata
    let scope: WorkspaceScope

    init(_ folder: URL) throws {
        try Project.validate(folderURL: folder)
        let target = try WorkspaceScope.Directory(folder)
        metadata = ProjectMetadataReader.inspect(folder)
        scope = try WorkspaceScope(folder: folder, metadata: metadata)
        guard target == scope.target else { throw ManagedStoreError.stale }
    }

    func scriptBody(_ name: String) -> String? {
        guard metadata.scripts.contains(name) else { return nil }
        return metadata.scriptBodies[name]
    }

    func validateScript(_ name: String, against current: ProjectInspection) throws {
        guard scope == current.scope, let expected = scriptBody(name), let actual = current.scriptBody(name),
              expected.utf8.elementsEqual(actual.utf8) else { throw ManagedStoreError.stale }
    }
}

struct ProjectSnapshot {
    let project: Project
    let inspection: ProjectInspection

    init(_ project: Project) throws {
        self.project = project
        inspection = try ProjectInspection(project.folderURL)
    }

    // Setup and Install depend on the registration and physical ownership,
    // not on a version suggestion or the availability of the Start script.
    @discardableResult
    func validate(current: Project?) throws -> ProjectSnapshot {
        guard current == project, let fresh = try? ProjectSnapshot(project),
              fresh.inspection.scope == inspection.scope else { throw ManagedStoreError.stale }
        return fresh
    }

    func validateStart(current: Project?) throws {
        let fresh = try validate(current: current)
        guard let name = project.guidedScript else { throw ManagedStoreError.stale }
        try inspection.validateScript(name, against: fresh.inspection)
    }
}

/// A verified pair remains useful for Install even if the selected script disappears.
@MainActor
final class VerifiedProject {
    let snapshot: ProjectSnapshot
    let pairing: ManagedToolchain.Selection
    let script: String
    var scriptAvailable: Bool { snapshot.inspection.scriptBody(script) != nil }

    init(snapshot: ProjectSnapshot, pairing: ManagedToolchain.Selection) throws {
        let project = snapshot.project
        guard let script = project.guidedScript,
              let versions = project.guidedVersions, versions.node == pairing.node,
              versions.manager == pairing.managerChoice else { throw ManagedStoreError.stale }
        self.snapshot = snapshot
        self.pairing = pairing
        self.script = script
    }
}
