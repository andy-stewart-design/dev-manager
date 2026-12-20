import Darwin
import Foundation

/// One outstanding tool mutation, not an inventory or install receipt. Mise owns
/// the inventory. The exclusive file reserves the mutation even across app instances.
nonisolated struct ManagedStoreJournal {
    typealias Request = ManagedToolchain.ExactApproval
    struct Record: Codable {
        let boot: UUID
        let requests: [Request]
    }

    let root: URL
    let boot: () throws -> UUID
    private var path: String { root.appendingPathComponent("operation").path }

    func read() throws -> Record? {
        guard let file = try openRecord() else { return nil }
        return try decode(file)
    }

    func reserve(_ requests: [Request]) throws -> FileHandle {
        try publish(Record(boot: boot(), requests: requests), replacing: nil)
    }

    private func publish(_ record: Record, replacing replaced: FileHandle?) throws -> FileHandle {
        let data = try JSONEncoder().encode(record)
        let temp = root.appendingPathComponent(".operation-\(UUID().uuidString)").path
        let fd = open(temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ManagedStoreError.unresolved }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlink(temp) }
        try file.write(contentsOf: data)
        try file.synchronize()
        if let replaced { try requireCurrent(replaced) }
        guard renamex_np(temp, path, replaced == nil ? UInt32(RENAME_EXCL) : 0) == 0 else {
            throw ManagedStoreError.unresolved
        }
        try syncDirectory()
        return file
    }

    /// Never infer cleanup from an absent PID. A different boot is sufficient to
    /// rule out a surviving child; still reinspect the recorded exact requests.
    func recover(reinspect: (Record) async throws -> Void) async throws {
        guard let file = try openRecord() else { return }
        let record = try decode(file)
        guard record.boot != (try boot()), flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw ManagedStoreError.unresolved
        }
        let recovery = try publish(Record(boot: boot(), requests: record.requests), replacing: file)
        do { try await reinspect(record) }
        catch ManagedToolchain.Attention.cleanupUnconfirmed { throw ManagedStoreError.cleanupUnconfirmed }
        catch {
            // Confirmed exit, but no successful reconciliation: allow a later
            // inspection to try again, not an install to skip the check.
            _ = try publish(record, replacing: recovery)
            throw error
        }
        try finish(recovery)
    }

    func finish(_ file: FileHandle) throws {
        try requireCurrent(file)
        guard unlink(path) == 0 else { throw ManagedStoreError.unresolved }
        // If unlink is not durable, recovery will conservatively see the old marker.
        try? syncDirectory()
    }

    private func openRecord() throws -> FileHandle? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw ManagedStoreError.unresolved }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o7777 == 0o600, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw ManagedStoreError.unresolved
        }
        return file
    }

    private func decode(_ file: FileHandle) throws -> Record {
        guard let data = try file.read(upToCount: 16_384), data.count < 16_384,
              let record = try? JSONDecoder().decode(Record.self, from: data),
              !record.requests.isEmpty else { throw ManagedStoreError.unresolved }
        return record
    }

    private func requireCurrent(_ file: FileHandle) throws {
        var current = stat(), owned = stat()
        guard lstat(path, &current) == 0, fstat(file.fileDescriptor, &owned) == 0,
              current.st_dev == owned.st_dev, current.st_ino == owned.st_ino else { throw ManagedStoreError.unresolved }
    }

    private func syncDirectory() throws {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ManagedStoreError.unresolved }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw ManagedStoreError.unresolved }
    }
}

nonisolated enum ManagedStoreError: LocalizedError, Equatable {
    case unresolved, cleanupUnconfirmed, stale, invalid, stopping

    var errorDescription: String? {
        switch self {
        case .unresolved, .cleanupUnconfirmed: "Private tool operation cleanup is unconfirmed. Recheck after restarting macOS."
        case .stale: "The setup target or inputs changed. Review and approve again."
        case .invalid: "This exact tool set cannot be approved."
        case .stopping: "Private tool setup is stopping."
        }
    }
}
