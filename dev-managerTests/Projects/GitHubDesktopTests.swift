import Foundation
import Testing
@testable import dev_manager

@MainActor
struct GitHubDesktopTests {
    private let application = URL(filePath: "/Users/test/Applications/GitHub Desktop.app")

    @Test func opensSuppliedFolderInDiscoveredApplication() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "Test Repository \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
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

    @Test func rechecksInstallationBeforeOpening() async {
        var installedURL: URL? = application
        let desktop = GitHubDesktop(
            findApplication: { _ in installedURL },
            openFolder: { _, _ in Issue.record("Should not launch a missing app") }
        )

        #expect(desktop.isInstalled)
        installedURL = nil
        await #expect(throws: GitHubDesktop.OpenError.notInstalled) {
            try await desktop.open(repositoryURL: FileManager.default.temporaryDirectory)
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
