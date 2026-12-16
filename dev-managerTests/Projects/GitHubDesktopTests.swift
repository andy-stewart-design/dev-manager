import Foundation
import Testing
@testable import dev_manager

@MainActor
struct GitHubDesktopTests {
    private let application = URL(filePath: "/Users/test/Applications/GitHub Desktop.app")

    @Test func opensSuppliedFolderInDiscoveredApplication() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        var opened: [URL] = []
        let desktop = GitHubDesktop(
            findApplication: { identifier in
                #expect(identifier == "com.github.GitHubClient")
                return application
            },
            openFolder: { opened = [$0, $1] }
        )

        #expect(desktop.isInstalled)
        try await desktop.open(repositoryURL: folder)
        #expect(opened == [folder, application])
    }

    @Test func opensNearestCheckoutAndRechecksBeforeLaunch() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appending(path: "packages/Example App", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: ".git"), withIntermediateDirectories: false)

        var opened: [URL] = []
        let desktop = GitHubDesktop(findApplication: { _ in application }, openFolder: { folder, _ in
            opened.append(folder.resolvingSymlinksInPath())
        })
        try await desktop.openProject(at: root)
        let project = Project(id: UUID(), folderPath: package.path)
        let review = try await desktop.openOrReview(project)
        #expect(review == nil)
        #expect(opened == [root, root])

        // A new nested checkout now owns the package. Don't reuse the old root.
        let nested = package.deletingLastPathComponent()
        try "gitdir: ../.git/worktrees/packages\n".write(to: nested.appending(path: ".git"), atomically: true, encoding: .utf8)
        try await desktop.openProject(at: package)
        #expect(opened == [root, root, nested])
    }

    @Test func doesNotHandOffAnUnavailableCheckout() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let desktop = GitHubDesktop(
            findApplication: { _ in application },
            openFolder: { _, _ in Issue.record("Should not open an unavailable checkout") }
        )
        let marker = folder.appending(path: ".git")
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let detected = try await GitHubDesktop.repositoryURL(for: folder)
        #expect(detected.resolvingSymlinksInPath() == folder)
        try FileManager.default.removeItem(at: marker)
        await #expect(throws: GitHubDesktop.OpenError.notRepository) {
            try await desktop.openProject(at: folder)
        }
        await #expect(throws: ProjectMetadata.Diagnostic.self) {
            try await desktop.openProject(at: folder.appending(path: "missing"))
        }
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: folder)
        await #expect(throws: ProjectMetadata.Diagnostic.self) {
            try await desktop.openProject(at: folder)
        }
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "Test Repository \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder.resolvingSymlinksInPath()
    }

    @Test func reviewDoesNotCreateOrOpenAnythingWithoutConfirmation() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = Project(id: UUID(), folderPath: folder.path)
        var installed: URL? = nil
        let desktop = GitHubDesktop(
            findApplication: { _ in installed },
            openFolder: { _, _ in Issue.record("Should not open a non-repository") }
        )
        await #expect(throws: GitHubDesktop.OpenError.notInstalled) {
            _ = try await desktop.openOrReview(project)
        }
        installed = application
        let review = try #require(try await desktop.openOrReview(project))
        #expect(review.project == project)
        #expect(try ProjectMetadataReader.checkoutRoot(for: folder) == nil)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: ".git"), withDestinationURL: folder)
        await #expect(throws: ProjectMetadata.Diagnostic.self) {
            _ = try await desktop.openOrReview(project)
        }
    }

    @Test(arguments: [true, false]) func confirmedInitializationPrecedesDesktopLaunch(launchSucceeds: Bool) async throws {
        let h = try await ProjectWorkflowTests.Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("Vite project")
        var launches = 0
        let desktop = GitHubDesktop(findApplication: { _ in application }, openFolder: { folder, _ in
            #expect(folder == project.folderURL)
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: ".git/HEAD").path))
            launches += 1
            if !launchSucceeds { throw CocoaError(.fileReadUnknown) }
        })
        let review = try #require(try await desktop.openOrReview(project))
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            h.workflow.confirmGitInitialization(review, desktop: desktop) { continuation.resume(returning: $0) }
            #expect(h.workflow.ownedProjectIDs.contains(project.id))
        }
        if launchSucceeds {
            try result.get()
        } else if case .failure(let error) = result {
            #expect(error.localizedDescription.contains("repository was created"))
        } else {
            Issue.record("Expected Desktop launch failure")
        }
        #expect(launches == 1)
        #expect(!h.workflow.ownedProjectIDs.contains(project.id))
        #expect(try ProjectMetadataReader.checkoutRoot(for: project.folderURL) != nil)
        _ = await h.workflow.cancelAndWait()
    }

    @Test func staleReviewCannotCreateRepository() async throws {
        let h = try await ProjectWorkflowTests.Harness()
        defer { h.fixture.remove() }
        let project = try await h.add("Removed project")
        let desktop = GitHubDesktop(findApplication: { _ in application }, openFolder: { _, _ in
            Issue.record("Should not open a removed project")
        })
        let review = try #require(try await desktop.openOrReview(project))
        try h.workflow.removeProject(project)
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            h.workflow.confirmGitInitialization(review, desktop: desktop) { continuation.resume(returning: $0) }
        }
        #expect(throws: ManagedStoreError.stale) { try result.get() }
        #expect(try ProjectMetadataReader.checkoutRoot(for: project.folderURL) == nil)
    }

    @Test func rechecksInstallationBeforeOpening() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: ".git"), withIntermediateDirectories: false)
        var installedURL: URL? = application
        let desktop = GitHubDesktop(
            findApplication: { _ in installedURL },
            openFolder: { _, _ in Issue.record("Should not launch a missing app") }
        )

        #expect(desktop.isInstalled)
        installedURL = nil
        await #expect(throws: GitHubDesktop.OpenError.notInstalled) {
            try await desktop.openProject(at: folder)
        }
        #expect(!desktop.isInstalled)
    }

    @Test func rejectsMissingFolder() async {
        let missing = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let desktop = GitHubDesktop(
            findApplication: { _ in application },
            openFolder: { _, _ in Issue.record("Should not open a missing folder") }
        )

        await #expect(throws: ProjectValidationError.self) {
            try await desktop.open(repositoryURL: missing)
        }
    }

    @Test func propagatesWorkspaceFailure() async {
        struct LaunchFailure: Error {}
        let desktop = GitHubDesktop(
            findApplication: { _ in application },
            openFolder: { _, _ in throw LaunchFailure() }
        )

        await #expect(throws: LaunchFailure.self) {
            try await desktop.open(repositoryURL: FileManager.default.temporaryDirectory)
        }
    }
}
