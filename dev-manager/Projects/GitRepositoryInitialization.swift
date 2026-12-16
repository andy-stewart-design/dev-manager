import Darwin
import Foundation

/// Initializes a local repository only. The caller owns approval, registration,
/// and the workspace claim, which must be retained if cleanup is unconfirmed.
nonisolated struct GitRepositoryInitialization: Sendable {
    enum Failure: LocalizedError, Equatable {
        case gitUnavailable
        case existingCheckout
        case cleanupUnconfirmed
        case launchFailed(String)
        case initializationFailed(String)
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .gitUnavailable:
                "Git is unavailable. Check Apple developer tools in Setup, then try again."
            case .existingCheckout:
                "This folder is already in a Git checkout. No new repository was created."
            case .cleanupUnconfirmed:
                "Git initialization cleanup could not be verified. The repository may be partial. Restart this Mac to clear the workspace restriction, then inspect the repository before retrying."
            case .launchFailed(let detail):
                "Could not start Git initialization: \(detail)."
            case .initializationFailed(let detail):
                "\(detail). Git may have left .git metadata; nothing was removed."
            case .verificationFailed:
                "Could not verify a new Git repository at the reviewed folder. Git may have left .git metadata; nothing was removed."
            }
        }
    }

    typealias Run = @Sendable (StructuredInvocation, TimeInterval, WorkspaceScope.Directory.Identity?) async -> ProvisioningProcessResult

    private static let environment = [
        "PATH": "/usr/bin:/bin",
        "HOME": "/var/empty",
        "XDG_CONFIG_HOME": "/var/empty",
        "LC_ALL": "C",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_TERMINAL_PROMPT": "0"
    ]

    static func initialize(in folder: URL, scope: WorkspaceScope) async throws {
        try await initialize(in: folder, scope: scope, run: { invocation, timeout, target in
            await invocation.run(timeout: timeout, target: target)
        })
    }

    static func initialize(in folder: URL, scope: WorkspaceScope, run: Run) async throws {
        try Task.checkCancellation()
        guard scope.hasPhysicalIdentity, folder.isFileURL, folder.path == scope.registeredPath,
              !folder.path.contains("\0"), let target = scope.target.ancestry.last else {
            throw WorkspaceLeaseError.changed
        }
        let physicalFolder = URL(fileURLWithPath: "/" + scope.target.path.dropFirst().joined(separator: "/"), isDirectory: true)
        func isReviewedTarget() -> Bool {
            (try? WorkspaceScope.Directory(folder)) == scope.target &&
            (try? WorkspaceScope.Directory(physicalFolder)) == scope.target
        }
        guard isReviewedTarget() else { throw WorkspaceLeaseError.changed }

        let git = try await appleGit(run: run)
        let invocation = StructuredInvocation(executable: git,
            arguments: ["-c", "core.hooksPath=/dev/null", "init", "--quiet", "--no-bare", "--template="],
            folder: physicalFolder, environment: environment.merging(["GIT_DIR": ".git"]) { _, new in new })
        let timeout: TimeInterval = 15

        // Discovery suspended. Recheck the reviewed directory and look for a
        // checkout (including ancestor and worktree markers) just before launch.
        try Task.checkCancellation()
        guard isReviewedTarget() else { throw WorkspaceLeaseError.changed }
        guard try ProjectMetadataReader.checkoutRoot(for: physicalFolder) == nil else {
            throw Failure.existingCheckout
        }
        let result = await run(invocation, timeout, target)
        if result.cleanupUnconfirmed { throw Failure.cleanupUnconfirmed }
        if result.cancelled || Task.isCancelled {
            if result.didStart { throw Failure.initializationFailed("Git initialization was cancelled") }
            throw CancellationError()
        }
        guard result.succeeded else {
            if !result.didStart {
                throw Failure.launchFailed(result.stderr.firstNonEmptyLine ?? "the process did not start")
            }
            throw Failure.initializationFailed(result.failureDescription(for: "Git initialization", timeout: timeout))
        }

        let metadata = physicalFolder.appending(path: ".git", directoryHint: .isDirectory)
        guard isReviewedTarget(),
              (try? ProjectMetadataReader.checkoutRoot(for: physicalFolder))?.path == physicalFolder.path,
              hasEntry(metadata, kind: S_IFDIR),
              hasEntry(metadata.appending(path: "HEAD"), kind: S_IFREG),
              hasEntry(metadata.appending(path: "config"), kind: S_IFREG),
              hasEntry(metadata.appending(path: "objects"), kind: S_IFDIR),
              hasEntry(metadata.appending(path: "refs"), kind: S_IFDIR) else {
            throw Failure.verificationFailed
        }
    }

    private static func hasEntry(_ url: URL, kind: mode_t) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == kind
    }

    private static func appleGit(run: Run) async throws -> URL {
        let result = await run(.init(executable: URL(filePath: "/usr/bin/xcode-select"), arguments: ["-p"],
                                     folder: URL(filePath: "/"), environment: environment), 5, nil)
        if result.cleanupUnconfirmed { throw Failure.cleanupUnconfirmed }
        if result.cancelled { throw CancellationError() }
        try Task.checkCancellation()
        let path = result.stdout.trimmingCharacters(in: .newlines)
        guard result.succeeded, !result.stdoutTruncated, path.hasPrefix("/"),
              !path.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw Failure.gitUnavailable
        }
        let candidate = URL(filePath: path, directoryHint: .isDirectory).appending(path: "usr/bin/git")
        guard let resolved = realpath(candidate.path, nil) else { throw Failure.gitUnavailable }
        defer { free(resolved) }
        guard let executable = String(validatingCString: resolved), executable != "/usr/bin/git",
              FileManager.default.isExecutableFile(atPath: executable) else {
            throw Failure.gitUnavailable
        }
        let git = URL(filePath: executable)
        guard hasEntry(git, kind: S_IFREG) else { throw Failure.gitUnavailable }
        return git
    }
}
