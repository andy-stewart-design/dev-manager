import Darwin
import Foundation

/// A registered target and any workspace that could share its effects. Keep
/// both spelling and physical ancestry; compare identities across aliases.
nonisolated struct WorkspaceScope: Codable, Equatable, Sendable {
    struct Directory: Codable, Equatable, Sendable {
        struct Identity: Codable, Hashable, Sendable {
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

    // Older journals and ordinary run/setup scopes have no install reservation.
    private enum Reservation: String, Codable { case local, exclusive }
    private let reservation: Reservation?
    var exclusive: Bool { reservation == .exclusive }

    init(folder: URL, reservationRoot: String, exclusive: Bool) throws {
        guard reservationRoot.hasPrefix("/"), !reservationRoot.contains("\0") else {
            throw WorkspaceLeaseError.changed
        }
        registeredPath = folder.path
        target = try Directory(folder)
        workspace = try Directory(URL(fileURLWithPath: reservationRoot, isDirectory: true))
        reservation = exclusive ? .exclusive : .local
    }

    init(folder: URL, metadata: ProjectMetadata) throws {
        registeredPath = folder.path
        target = try Directory(folder)
        workspace = try (metadata.uncertainWorkspace ?? metadata.reservationRoot).map {
            try Directory(URL(fileURLWithPath: $0, isDirectory: true))
        }
        reservation = nil
    }

    private init(refreshingTarget folder: URL, scope: Self) throws {
        registeredPath = scope.registeredPath
        target = try Directory(folder)
        workspace = scope.workspace
        reservation = scope.reservation
    }

    fileprivate func refreshed(at folder: URL) throws -> Self {
        if reservation != nil { return try Self(refreshingTarget: folder, scope: self) }
        return try Self(folder: folder, metadata: ProjectMetadataReader.inspect(folder))
    }

    var hasPhysicalIdentity: Bool {
        func valid(_ directory: Directory) -> Bool {
            guard directory.path.first == "/", directory.path.count == directory.ancestry.count else { return false }
            return directory.path.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }
        }
        return registeredPath.hasPrefix("/") && valid(target) && (workspace.map(valid) ?? (reservation == nil))
    }

    func overlaps(_ other: Self) -> Bool {
        if exclusive || other.exclusive { return true }
        let lhs = URL(fileURLWithPath: registeredPath).pathComponents
        let rhs = URL(fileURLWithPath: other.registeredPath).pathComponents
        let roots = [target, workspace].compactMap { $0 }
        let otherRoots = [other.target, other.workspace].compactMap { $0 }
        if lhs.starts(with: rhs) || rhs.starts(with: lhs) ||
            roots.contains(where: { dir in otherRoots.contains(where: dir.overlaps) }) { return true }
        guard reservation != nil || other.reservation != nil else { return false }
        // Linked install outputs can be shared even by unrelated checkouts.
        // Compare live targets, not contents: managers may rewrite their locks.
        let outputs = Self.outputIdentities(roots)
        return !outputs.isEmpty && !outputs.isDisjoint(with: Self.outputIdentities(otherRoots))
    }

    private static func outputIdentities(_ roots: [Directory]) -> Set<Directory.Identity> {
        var ids = Set<Directory.Identity>()
        for path in Set(roots.map(\.path)) {
            let root = NSString.path(withComponents: path)
            for name in ["node_modules", "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml"] {
                var info = stat()
                if stat(root + "/" + name, &info) == 0 {
                    ids.insert(.init(device: info.st_dev, inode: info.st_ino))
                }
            }
        }
        return ids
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

    var hasExclusiveClaim: Bool { claims.values.contains(where: \.exclusive) }

    // Advisory UI check against the scopes already reserved.
    func conflicts(with scope: WorkspaceScope) -> Bool {
        claims.values.contains { $0.overlaps(scope) }
    }

    func acquire(_ scope: WorkspaceScope, owner: UUID) throws {
        // Reserve immediately. Before doing work, check the live aliases as
        // well, without holding up the main actor while reading manifests.
        guard claims[owner] == nil, !conflicts(with: scope) else { throw WorkspaceLeaseError.conflict }
        claims[owner] = scope
    }

    func check(_ scope: WorkspaceScope, owner: UUID) async throws {
        while true {
            try Task.checkCancellation()
            let snapshot = claims
            if snapshot.count == 1, snapshot[owner] != nil { return }
            let conflict = try await Self.hasConflict(in: snapshot, scope: scope, owner: owner)
            try Task.checkCancellation()
            // A peer may have joined or left during the scan. Neither a clear
            // result nor a conflict is authoritative for a different set.
            guard snapshot == claims else { continue }
            if conflict { throw WorkspaceLeaseError.conflict }
            return
        }
    }

    @concurrent
    private static func hasConflict(in claims: [UUID: WorkspaceScope], scope: WorkspaceScope, owner: UUID) async throws -> Bool {
        for (id, held) in claims where id != owner {
            try Task.checkCancellation()
            let folder = URL(fileURLWithPath: held.registeredPath, isDirectory: true)
            if held.overlaps(scope) { return true }
            if registrationIsMissing(folder) { continue }
            guard let current = try? held.refreshed(at: folder),
                  !current.overlaps(scope) else { return true }
        }
        return false
    }

    private nonisolated static func registrationIsMissing(_ folder: URL) -> Bool {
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
