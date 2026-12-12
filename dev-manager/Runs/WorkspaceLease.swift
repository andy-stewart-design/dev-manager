import Darwin
import Foundation

/// A registered target and any workspace that could share its effects. Keep
/// both spelling and physical ancestry; compare identities across aliases.
nonisolated struct WorkspaceScope: Codable, Equatable, Sendable {
    struct Directory: Codable, Equatable, Sendable {
        struct Identity: Codable, Equatable, Sendable {
            let device: Int32
            let inode: UInt64
        }
        let path: [String]
        let ancestry: [Identity]

        init(_ url: URL) throws {
            guard let resolved = realpath(url.path, nil) else { throw WorkspaceLeaseError.changed }
            defer { free(resolved) }
            guard let physical = String(validatingCString: resolved) else { throw WorkspaceLeaseError.changed }
            path = URL(fileURLWithPath: physical).pathComponents
            var current = ""
            ancestry = try path.map { component in
                if component != "/" { current += "/" + component }
                var info = stat()
                guard lstat(current.isEmpty ? "/" : current, &info) == 0,
                      info.st_mode & S_IFMT == S_IFDIR else { throw WorkspaceLeaseError.changed }
                return Identity(device: info.st_dev, inode: info.st_ino)
            }
        }

        func overlaps(_ other: Self) -> Bool {
            guard let id = ancestry.last, let otherID = other.ancestry.last else { return true }
            return path.starts(with: other.path) || other.path.starts(with: path)
                || ancestry.contains(otherID) || other.ancestry.contains(id)
        }
    }

    let registeredPath: String
    let target: Directory
    let workspace: Directory?

    init(folder: URL, metadata: ProjectMetadata) throws {
        registeredPath = folder.path
        target = try Directory(folder)
        workspace = try (metadata.uncertainWorkspace ?? metadata.reservationRoot ?? metadata.workspace?.folder).map {
            try Directory(URL(fileURLWithPath: $0, isDirectory: true))
        }
    }

    var hasPhysicalIdentity: Bool {
        func valid(_ directory: Directory) -> Bool {
            guard directory.path.first == "/", directory.path.count == directory.ancestry.count else { return false }
            return directory.path.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }
        }
        return registeredPath.hasPrefix("/") && valid(target) && (workspace.map(valid) ?? true)
    }

    func overlaps(_ other: Self) -> Bool {
        let lhs = URL(fileURLWithPath: registeredPath).pathComponents
        let rhs = URL(fileURLWithPath: other.registeredPath).pathComponents
        return lhs.starts(with: rhs) || rhs.starts(with: lhs) || [target, workspace].compactMap { $0 }.contains { dir in
            [other.target, other.workspace].compactMap { $0 }.contains { dir.overlaps($0) }
        }
    }
}

nonisolated enum WorkspaceLeaseError: LocalizedError {
    case conflict, changed, dependencyOwnershipNotRecorded
    var errorDescription: String? {
        switch self {
        case .conflict: return "Another owned operation may overlap this project or workspace. Stop it and wait for cleanup before retrying."
        case .changed: return "The project folder or workspace changed before launch. Review it and try again."
        case .dependencyOwnershipNotRecorded: return "Dependency installation did not start because its workspace ownership could not be saved."
        }
    }
}

/// Shared run and workspace mutation claims.
@MainActor
final class WorkspaceLeaseRegistry {
    private var claims: [UUID: WorkspaceScope] = [:]

    func acquire(_ scope: WorkspaceScope, owner: UUID) throws {
        guard claims[owner] == nil else { throw WorkspaceLeaseError.conflict }
        try check(scope, owner: owner)
        claims[owner] = scope
    }

    func check(_ scope: WorkspaceScope, owner: UUID) throws {
        for (id, held) in claims where id != owner {
            let folder = URL(fileURLWithPath: held.registeredPath, isDirectory: true)
            guard !held.overlaps(scope) else { throw WorkspaceLeaseError.conflict }
            if registrationIsMissing(folder) { continue }
            guard let current = try? WorkspaceScope(folder: folder, metadata: ProjectMetadataReader.inspect(folder)),
                  !current.overlaps(scope) else { throw WorkspaceLeaseError.conflict }
        }
    }

    private func registrationIsMissing(_ folder: URL) -> Bool {
        var candidate = folder
        var info = stat()
        var sawMissing = false
        while candidate.path != "/" {
            if lstat(candidate.path, &info) == 0 {
                // Check the nearest existing ancestor. A dangling link, a
                // non-directory replacement or an inaccessible path is not absence.
                return sawMissing && stat(candidate.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            }
            guard errno == ENOENT else { return false }
            sawMissing = true
            candidate.deleteLastPathComponent()
        }
        return sawMissing
    }

    func retainRecovered(_ scope: WorkspaceScope, owner: UUID) { claims[owner] = scope }

    func release(owner: UUID) { claims[owner] = nil }
}
