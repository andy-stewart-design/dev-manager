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
    let resolution: ProjectResolution
    let script: String

    init(snapshot: ProjectSnapshot, pairing: ManagedToolchain.Selection) throws {
        let project = snapshot.project
        let facts = ManagedToolchain.Snapshot(nodes: [pairing.node], selections: [pairing])
        let resolution = ProjectResolution.resolve(snapshot.inspection.metadata, using: facts, preferences: project.guidedVersions)
        guard let script = project.guidedScript, resolution.status == .ready, resolution.command(for: script) != nil else {
            throw resolution.diagnostics.last(where: { $0.level == .attention }) ??
                ProjectMetadata.Diagnostic(level: .attention, message: "The selected script or verified tools no longer match this project.")
        }
        self.snapshot = snapshot
        self.pairing = pairing
        self.resolution = resolution
        self.script = script
    }
}
