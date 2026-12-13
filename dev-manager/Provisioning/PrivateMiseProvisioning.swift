import CryptoKit
import Darwin
import Foundation

/// Verifies the pinned app-private mise and owns its installation and repair.
actor PrivateMiseProvisioning {
    nonisolated struct Release: Sendable {
        let version: String
        let url: URL
        let sha256: String

        static let arm64 = Self(
            version: "2026.11.10",
            url: URL(string: "https://github.com/jdx/mise/releases/download/v2026.11.10/mise-v2026.11.10-macos-arm64")!,
            sha256: "3f4ba9d21c6f2170048d0870fd98ab287e04730b76a6fc8e83964d59c80eb704"
        )
    }

    nonisolated enum Action: Sendable { case install, repair }

    nonisolated enum State: Equatable, Sendable {
        case missing, needsRepair, downloading, verifying, cancelled
        case ready(URL)
        case failed(String)
        case unresolved(String)

        var action: Action? {
            switch self {
            case .missing, .failed, .cancelled: .install
            case .needsRepair: .repair
            default: nil
            }
        }
    }

    nonisolated enum AcquisitionOutcome: Sendable {
        case state(State)
        // Only a probe dispatched by this acquisition can report owned cleanup uncertainty.
        case ownedCleanupUnconfirmed(String)

        var state: State {
            switch self {
            case .state(let state): state
            case .ownedCleanupUnconfirmed(let detail): .unresolved(detail)
            }
        }
    }

    typealias Download = @Sendable (URL, URL) async throws -> Void
    typealias Integrity = @Sendable (FileHandle, String) throws -> Bool
    typealias Probe = @Sendable (URL, URL, [String: String]) async -> ProvisioningProcessResult

    private let root: URL
    private let release: Release
    private let download: Download
    private let integrity: Integrity
    private let probe: Probe
    private var operation: Task<AcquisitionOutcome, Never>?
    private var progress: State = .downloading
    private var stopping = false

    /// The root's parent is an OS-provided Application Support directory (or an isolated test parent).
    static func production() throws -> PrivateMiseProvisioning {
        #if arch(arm64)
        guard #available(macOS 15, *) else { throw Problem.unsupported }
        let parent = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
        return PrivateMiseProvisioning(root: parent.appendingPathComponent("Dev Manager Mise"))
        #else
        throw Problem.unsupported
        #endif
    }

    init(root: URL, release: Release = .arm64,
         download: @escaping Download = { try await PrivateMiseDownload.fetch($0, into: $1) },
         integrity: @escaping Integrity = { try PrivateMiseProvisioning.matchesDigest($0, $1) },
         probe: @escaping Probe = { executable, cwd, environment in
             await ProvisioningCommandRunner.runCancellable(executable, arguments: ["--version"],
                 environment: environment, isolatedWorkingDirectory: cwd)
         }) {
        self.root = root.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(root.lastPathComponent)
        self.release = release
        self.download = download
        self.integrity = integrity
        self.probe = probe
    }

    /// Reopening/relaunch rechecks the committed bytes, never runs staged code or starts a fetch.
    func inspect() -> State {
        if operation != nil { return progress }
        do {
            guard try metadata(root) != nil else { return .missing }
            let lock = try lockStore(create: false)
            defer { unlockStore(lock) }
            try recoverTransaction()
            return try installedState()
        } catch is CancellationError { return .cancelled }
        catch { return .unresolved(error.localizedDescription) }
    }

    /// Call once for a fresh explicit approval of the pinned mise release. No approval is retained
    /// or queued, and other entry points cannot start acquisition.
    func installAfterApproval(_ action: Action = .install) async -> AcquisitionOutcome {
        guard !stopping, operation == nil else { return .state(.unresolved("Mise preparation is already owned or stopping.")) }
        guard !Task.isCancelled else { return .state(.cancelled) }
        progress = .downloading
        let work = Task { await self.acquire(action) }
        operation = work
        let outcome = await withTaskCancellationHandler {
            await work.value
        } onCancel: { work.cancel() }
        operation = nil
        return outcome
    }

    func cancel() { operation?.cancel() }

    /// Backend quit hook. The caller must not treat an unresolved result as confirmed cleanup.
    func prepareToQuit() async -> State {
        stopping = true
        if let operation {
            operation.cancel()
            return await operation.value.state
        }
        return inspect()
    }

    private var staged: URL { root.appendingPathComponent("mise.staged") }
    private var installed: URL { root.appendingPathComponent("mise") }
    private var journal: URL { root.appendingPathComponent("transaction") }

    private func acquire(_ action: Action) async -> AcquisitionOutcome {
        do {
            try Task.checkCancellation()
            let lock = try lockStore(create: true)
            defer { unlockStore(lock) }
            try recoverTransaction()
            let before = try installedState()
            guard before.action == action else { return .state(before) }
            // A repair keeps the existing file in place until the replacement is verified.
            let original = action == .repair ? try openPrivateFile(installed) : nil
            defer { try? original?.close() }
            try Task.checkCancellation()
            do {
                let fd = open(staged.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Problem.unsafeState }
                close(fd) // Do not hold a writable executable descriptor across the probe.
                let file = try openPrivateFile(staged)
                defer { try? file.close() }
                let identity = try fileIdentity(file)
                try record("staging \(identity)")
                try await download(release.url, staged)
                try Task.checkCancellation()
                progress = .verifying
                try requireSameFile(file, at: staged)
                guard try integrity(file, release.sha256) else { throw Problem.integrity }
                try Task.checkCancellation()
                let (cwd, environment) = try privateContext()
                guard fchmod(file.fileDescriptor, 0o500) == 0 else { throw Problem.unsafeState }
                try requireSameFile(file, at: staged)
                let boot = try Self.bootSession()
                // A crash after recording this may leave a child. Never signal a stale PID or
                // infer cleanup from an unlocked store. A different boot confirms it is gone.
                try record("probing \(boot) \(identity)")
                let result = await probe(staged, cwd, environment)
                guard !result.cleanupUnconfirmed else { return .ownedCleanupUnconfirmed("Mise version probe cleanup is unconfirmed.") }
                try record("staging \(identity)")
                try Task.checkCancellation()
                guard result.succeeded, !result.stdoutTruncated,
                      result.stdout.split(whereSeparator: \.isWhitespace).first == Substring(release.version)
                else { throw Problem.version }
                // Recheck both sides after the asynchronous probe. Never promote changed
                // bytes or overwrite a copy that has since been fixed.
                try file.synchronize()
                guard try verifiedExecutable(file) else { throw Problem.integrity }
                if let original {
                    guard try !verifiedExecutable(original) else { throw Problem.changed }
                    try requireSameFile(original, at: installed)
                }
                try requireSameFile(file, at: staged)
                try Task.checkCancellation()
                // Both paths are siblings. Only explicit Repair may replace a file.
                let flags = action == .repair ? 0 : UInt32(RENAME_EXCL)
                guard renamex_np(staged.path, installed.path, flags) == 0 else { throw Problem.unsafeState }
                try requireSameFile(file, at: installed)
                try recoverTransaction()
                return .state(.ready(installed))
            } catch {
                do { try recoverTransaction() }
                catch { return .state(.unresolved(error.localizedDescription)) }
                if Task.isCancelled || error is CancellationError { return .state(.cancelled) }
                return .state(.failed(error.localizedDescription))
            }
        } catch is CancellationError { return .state(.cancelled) }
        catch { return .state(.unresolved(error.localizedDescription)) }
    }

    /// Device numbers can change across boots. Compare the open file and pathname
    /// during this check, never against an identity saved at installation time.
    private func installedState() throws -> State {
        guard try metadata(installed) != nil else { return .missing }
        let file = try openPrivateFile(installed)
        defer { try? file.close() }
        let verified = try verifiedExecutable(file)
        try requireSameFile(file, at: installed)
        return verified ? .ready(installed) : .needsRepair
    }

    private func verifiedExecutable(_ file: FileHandle) throws -> Bool {
        guard try privateFileStatus(file.fileDescriptor).st_mode & 0o777 == 0o500 else { return false }
        try file.seek(toOffset: 0)
        return try integrity(file, release.sha256)
    }

    /// The journal identifies unfinished staging and probe ownership only.
    /// An old "committing" marker with no stage is a completed legacy install.
    private func recoverTransaction() throws {
        let hasStage = try metadata(staged) != nil
        guard try metadata(journal) != nil else {
            guard !hasStage else { throw Problem.unsafeState }
            return
        }
        let marker = try openPrivateFile(journal)
        defer { try? marker.close() }
        guard let bytes = try marker.read(upToCount: 128), bytes.count < 128 else { throw Problem.unsafeState }
        let phase = String(decoding: bytes, as: UTF8.self).split(separator: " ", omittingEmptySubsequences: false)
        switch phase.first {
        case "reserved" where phase.count == 1 && !hasStage,
             "staging" where phase.count == 2, "committing" where phase.count == 2:
            break
        case "probing" where phase.count == 3:
            guard let boot = UUID(uuidString: String(phase[1])) else { throw Problem.unsafeState }
            guard try boot != Self.bootSession() else { throw Problem.probing }
        default:
            throw Problem.unsafeState
        }
        if hasStage {
            // Only discard a staged file that belongs to this transaction.
            let file = try openPrivateFile(staged)
            defer { try? file.close() }
            guard try fileIdentity(file) == phase.last.map(String.init) else { throw Problem.unsafeState }
            try requireSameFile(file, at: staged)
            guard unlink(staged.path) == 0 else { throw Problem.unsafeState }
        }
        try requireSameFile(marker, at: journal)
        guard unlink(journal.path) == 0 else { throw Problem.unsafeState }
    }

    private func record(_ phase: String) throws {
        if try metadata(journal) != nil {
            let previous = try openPrivateFile(journal)
            try previous.close()
        }
        // Write with private mode from creation, then atomically replace the marker.
        let temp = root.appendingPathComponent(".transaction-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem.unsafeState }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); _ = unlink(temp.path) }
        try file.write(contentsOf: Data(phase.utf8))
        try file.synchronize()
        guard rename(temp.path, journal.path) == 0 else { throw Problem.unsafeState }
        // In particular, commit the probe-ownership marker before a child can start.
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Problem.unsafeState }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw Problem.unsafeState }
    }

    private func lockStore(create: Bool) throws -> Int32 {
        if create, try metadata(root) == nil {
            try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            try privateDirectory(root)
        }
        try requirePrivateDirectory(root)
        let url = root.appendingPathComponent("lock")
        let fd = open(url.path, O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem.unsafeState }
        do {
            _ = try privateFileStatus(fd)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem.busy }
            return fd
        } catch { close(fd); throw error }
    }

    private func unlockStore(_ fd: Int32) {
        // An unrelated child can briefly inherit this descriptor before exec.
        // Closing our copy alone may leave the lock held during the next check.
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private func privateContext() throws -> (URL, [String: String]) {
        let cwd = root.appendingPathComponent("context")
        try privateDirectory(cwd)
        var environment = ["LANG": "C", "LC_ALL": "C", "MISE_NO_CONFIG": "1",
                           "MISE_AUTO_INSTALL": "0", "MISE_NOT_FOUND_AUTO_INSTALL": "0",
                           "MISE_OFFLINE": "1", "MISE_VERSION_CHECK": "0"]
        for (name, directory) in [("HOME", "home"), ("PATH", "path"), ("TMPDIR", "tmp"),
            ("MISE_DATA_DIR", "data"), ("MISE_CONFIG_DIR", "config"), ("MISE_CACHE_DIR", "cache"),
            ("MISE_STATE_DIR", "state"), ("XDG_DATA_HOME", "xdg-data"), ("XDG_CONFIG_HOME", "xdg-config"),
            ("XDG_CACHE_HOME", "xdg-cache"), ("XDG_STATE_HOME", "xdg-state")] {
            let url = cwd.appendingPathComponent(directory)
            try privateDirectory(url)
            environment[name] = url.path
        }
        guard try FileManager.default.contentsOfDirectory(atPath: cwd.appendingPathComponent("path").path).isEmpty
        else { throw Problem.unsafeState }
        return (cwd, environment)
    }

    private func metadata(_ url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw Problem.unsafeState
    }

    private func privateDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw Problem.unsafeState }
        try requirePrivateDirectory(url)
    }

    private func requirePrivateDirectory(_ url: URL) throws {
        guard let info = try metadata(url), info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw Problem.unsafeState }
    }

    private func privateFileStatus(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7077 == 0 else { throw Problem.unsafeState }
        return info
    }

    private func openPrivateFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Problem.unsafeState }
        do { _ = try privateFileStatus(fd) }
        catch { close(fd); throw error }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func fileIdentity(_ file: FileHandle) throws -> String {
        let info = try privateFileStatus(file.fileDescriptor)
        return "\(info.st_dev):\(info.st_ino)"
    }

    private func requireSameFile(_ file: FileHandle, at url: URL) throws {
        let opened = try privateFileStatus(file.fileDescriptor)
        guard let current = try metadata(url), current.st_dev == opened.st_dev,
              current.st_ino == opened.st_ino else { throw Problem.unsafeState }
    }

    nonisolated static func bootSession() throws -> UUID {
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
              let boot = UUID(uuidString: String(cString: bytes)) else { throw Problem.unsafeState }
        return boot
    }

    private nonisolated static func matchesDigest(_ file: FileHandle, _ expected: String) throws -> Bool {
        var digest = SHA256()
        var remaining = 256 * 1024 * 1024
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            remaining -= chunk.count
            guard remaining >= 0 else { return false }
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined() == expected
    }

    nonisolated private enum Problem: LocalizedError {
        case unsupported, unsafeState, busy, probing, changed, integrity, version

        var errorDescription: String? {
            switch self {
            case .unsupported: "Private mise requires Apple Silicon and macOS 15 or later."
            case .unsafeState: "The private mise store could not be safely reconciled. No repair or download was attempted automatically."
            case .busy: "Another operation owns the private mise store."
            case .probing: "A previous mise probe may still be running. Restart macOS before retrying."
            case .changed: "The private mise executable changed during repair. Check it again."
            case .integrity: "The private mise executable did not match the pinned artifact."
            case .version: "The private mise version probe did not report the pinned version."
            }
        }
    }
}

nonisolated private final class PrivateMiseDownload: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    static func fetch(_ source: URL, into stage: URL) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 900
        let session = URLSession(configuration: configuration, delegate: PrivateMiseDownload(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard source.scheme == "https" else { throw URLError(.unsupportedURL) }
        let (temporary, response) = try await session.download(from: source)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url?.scheme == "https" else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: temporary)
        defer { try? input.close() }
        let fd = open(stage.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw URLError(.cannotCreateFile) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o600, info.st_size == 0
        else { throw URLError(.cannotCreateFile) }
        var remaining = 256 * 1024 * 1024
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            remaining -= chunk.count
            guard remaining >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
            try output.write(contentsOf: chunk)
        }
    }
}
