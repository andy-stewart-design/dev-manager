import Foundation
import Testing
@testable import dev_manager

struct GitRepositoryInitializationTests {
    private typealias Failure = GitRepositoryInitialization.Failure

    @Test func createsOnlyLocalMetadataInReviewedFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = fixture.folder.appending(path: "keep.txt")
        try "keep me".write(to: file, atomically: true, encoding: .utf8)

        try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope)

        let metadata = fixture.folder.appending(path: ".git")
        #expect(try ProjectMetadataReader.checkoutRoot(for: fixture.folder)?.path == fixture.physicalPath)
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep me")
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)) == [".git", "keep.txt"])
        #expect(try String(contentsOf: metadata.appending(path: "HEAD"), encoding: .utf8).hasPrefix("ref: refs/heads/"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: metadata.appending(path: "refs/heads").path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: metadata.appending(path: "hooks").path))
        #expect(!FileManager.default.fileExists(atPath: metadata.appending(path: "index").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: ".git").path))
    }

    enum Checkout: CaseIterable {
        case repository, worktree, ancestor
    }

    @Test(arguments: Checkout.allCases) func refusesExistingCheckout(_ checkout: Checkout) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let marker = (checkout == .ancestor ? fixture.root : fixture.folder).appending(path: ".git")
        await #expect(throws: Failure.existingCheckout) {
            try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope) { invocation, _, _ in
                guard invocation.executable.path == "/usr/bin/xcode-select" else {
                    Issue.record("Git must not run in an existing checkout")
                    return Self.result()
                }
                // Appear during tool discovery, after the folder was reviewed.
                do {
                    if checkout == .worktree {
                        try "gitdir: ../metadata/worktrees/project\n".write(to: marker, atomically: true, encoding: .utf8)
                    } else {
                        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                    }
                } catch { Issue.record(error) }
                return Self.result(stdout: fixture.developer.path + "\n")
            }
        }
        if checkout == .ancestor {
            #expect(!FileManager.default.fileExists(atPath: fixture.folder.appending(path: ".git").path))
        }
    }

    @Test func refusesReplacedReviewedFolderAfterToolDiscovery() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        await #expect(throws: WorkspaceLeaseError.changed) {
            try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope) { invocation, _, _ in
                guard invocation.executable.path == "/usr/bin/xcode-select" else {
                    Issue.record("Git must not run in a replacement folder")
                    return Self.result()
                }
                do {
                    try FileManager.default.moveItem(at: fixture.folder, to: fixture.root.appending(path: "original"))
                    try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: false)
                } catch { Issue.record(error) }
                return Self.result(stdout: fixture.developer.path + "\n")
            }
        }
    }

    @Test func reportsUnavailableGitWithoutLaunchingStub() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let candidate = fixture.developer.appending(path: "usr/bin/git")
        try FileManager.default.removeItem(at: candidate)
        try FileManager.default.createSymbolicLink(atPath: candidate.path, withDestinationPath: "/usr/bin/git")

        await #expect(throws: Failure.gitUnavailable) {
            try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope) { invocation, _, _ in
                #expect(invocation.executable.path == "/usr/bin/xcode-select")
                #expect(invocation.arguments == ["-p"])
                return Self.result(stdout: fixture.developer.path + "\n")
            }
        }
    }

    @Test func reportsFailedInitWithoutRemovingPartialMetadata() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let metadata = fixture.folder.appending(path: ".git")
        await #expect(throws: Failure.initializationFailed("Git initialization failed: disk full")) {
            try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope) { invocation, timeout, target in
                if invocation.executable.path == "/usr/bin/xcode-select" {
                    return Self.result(stdout: fixture.developer.path + "\n")
                }
                #expect(target == fixture.scope.target.ancestry.last)
                #expect(invocation.folder.path == fixture.physicalPath)
                #expect(timeout > 0 && timeout.isFinite)
                #expect(invocation.environment["GIT_DIR"] == ".git")
                #expect(invocation.environment["GIT_WORK_TREE"] == nil)
                #expect(invocation.environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
                #expect(invocation.arguments.contains("--template="))
                do { try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false) }
                catch { Issue.record(error) }
                return .init(succeeded: false, stdout: "", stderr: "disk full", terminationStatus: 1,
                             timedOut: false, didStart: true)
            }
        }
        #expect(FileManager.default.fileExists(atPath: metadata.path))
    }

    @Test func reportsUnconfirmedCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        await #expect(throws: Failure.cleanupUnconfirmed) {
            try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope) { invocation, _, _ in
                if invocation.executable.path == "/usr/bin/xcode-select" {
                    return Self.result(stdout: fixture.developer.path + "\n")
                }
                return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: -1,
                             timedOut: true, cleanupUnconfirmed: true, didStart: true)
            }
        }
    }

    @Test func rejectsSuccessWithoutRepositoryAtTarget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        await #expect(throws: Failure.verificationFailed) {
            try await GitRepositoryInitialization.initialize(in: fixture.folder, scope: fixture.scope) { invocation, _, _ in
                if invocation.executable.path == "/usr/bin/xcode-select" {
                    return Self.result(stdout: fixture.developer.path + "\n")
                }
                return Self.result()
            }
        }
    }

    private static func result(stdout: String = "") -> ProvisioningProcessResult {
        .init(succeeded: true, stdout: stdout, stderr: "", terminationStatus: 0, timedOut: false, didStart: true)
    }

    private struct Fixture: Sendable {
        let root: URL
        let folder: URL
        let developer: URL
        let scope: WorkspaceScope
        var physicalPath: String { "/" + scope.target.path.dropFirst().joined(separator: "/") }

        init() throws {
            let files = FileManager.default
            root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            try files.createDirectory(at: root, withIntermediateDirectories: false)
            do {
                folder = root.appending(path: "Example App")
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                scope = try WorkspaceScope(folder: folder, metadata: ProjectMetadataReader.inspect(folder))
                developer = root.appending(path: "Developer Tools")
                let bin = developer.appending(path: "usr/bin")
                try files.createDirectory(at: bin, withIntermediateDirectories: true)
                try files.createSymbolicLink(atPath: bin.appending(path: "git").path, withDestinationPath: "/usr/bin/true")
            } catch {
                try? files.removeItem(at: root)
                throw error
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
