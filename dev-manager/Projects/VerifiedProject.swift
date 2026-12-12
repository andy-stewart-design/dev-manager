import Foundation

/// The folder and workspace observed together, before or after registration.
struct ProjectInspection: Equatable {
    let metadata: ProjectMetadata
    let scope: WorkspaceScope

    init(_ folder: URL) throws {
        try Project.validate(folderURL: folder)
        let target = try WorkspaceScope.Directory(folder)
        metadata = ProjectMetadataReader.inspect(folder)
        scope = try WorkspaceScope(folder: folder, metadata: metadata)
        guard target == scope.target else { throw ManagedStoreError.stale }
    }
}

struct ProjectSnapshot: Equatable {
    let project: Project
    let inspection: ProjectInspection

    init(_ project: Project) throws {
        self.project = project
        inspection = try ProjectInspection(project.folderURL)
    }

    /// Check the saved selection as well as the physical target, script bodies and requirements.
    func validate(current: Project?) throws {
        guard current == project, (try? ProjectInspection(project.folderURL)) == inspection else {
            throw ManagedStoreError.stale
        }
    }
}

/// Only a successful offline preflight supplies the pairing. Reconstruct the
/// displayed resolution from that pair alone, never from newer inventory.
@MainActor
final class VerifiedProject {
    let snapshot: ProjectSnapshot
    let pairing: ManagedToolchain.Selection
    let script: String

    init(snapshot: ProjectSnapshot, pairing: ManagedToolchain.Selection) throws {
        let project = snapshot.project
        guard let script = project.guidedScript, snapshot.inspection.metadata.scripts.contains(script),
              let versions = project.guidedVersions, versions.node == pairing.node,
              versions.manager == pairing.managerChoice else { throw ManagedStoreError.stale }
        self.snapshot = snapshot
        self.pairing = pairing
        self.script = script
    }
}
