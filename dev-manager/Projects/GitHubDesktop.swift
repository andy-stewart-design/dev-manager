import AppKit

/// The sheet keeps the exact project and physical folder that the user reviewed.
struct GitRepositoryReview: Identifiable {
    let id = UUID()
    let project: Project
    let scope: WorkspaceScope

    init(project: Project) throws {
        self.project = project
        let folder = project.folderURL
        scope = try WorkspaceScope(folder: folder, reservationRoot: folder.path, exclusive: false)
    }
}

@MainActor
struct GitHubDesktop {
    nonisolated enum OpenError: LocalizedError {
        case notInstalled
        case notRepository

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "GitHub Desktop is not installed."
            case .notRepository: return "This project isn’t in a Git repository."
            }
        }
    }

    var findApplication: @MainActor (String) -> URL? = {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
    }
    var openFolder: @MainActor (URL, URL) async throws -> Void = { folder, application in
        _ = try await NSWorkspace.shared.open(
            [folder],
            withApplicationAt: application,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    private var applicationURL: URL? {
        findApplication("com.github.GitHubClient")
    }

    var isInstalled: Bool {
        applicationURL != nil
    }

    @concurrent
    static func repositoryURL(for projectFolder: URL) async throws -> URL {
        guard let root = try ProjectMetadataReader.checkoutRoot(for: projectFolder) else {
            throw OpenError.notRepository
        }
        return root
    }

    /// Never initialize on click. Only a confirmed absence of a checkout can lead to a review.
    func openOrReview(_ project: Project) async throws -> GitRepositoryReview? {
        do {
            try await openProject(at: project.folderURL)
            return nil
        } catch OpenError.notRepository {
            try Task.checkCancellation()
            guard isInstalled else { throw OpenError.notInstalled }
            return try GitRepositoryReview(project: project)
        }
    }

    func openProject(at folder: URL) async throws {
        let root = try await Self.repositoryURL(for: folder)
        try Task.checkCancellation()
        try await open(repositoryURL: root)
    }

    /// The caller supplies the checkout root. Desktop handles selection or prompts to add it.
    func open(repositoryURL: URL) async throws {
        try Project.validate(folderURL: repositoryURL)
        guard let applicationURL else { throw OpenError.notInstalled }
        try await openFolder(repositoryURL, applicationURL)
    }
}
