import AppKit

@MainActor
struct GitHubDesktop {
    enum OpenError: LocalizedError {
        case notInstalled

        var errorDescription: String? {
            "GitHub Desktop is not installed."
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

    /// The caller supplies the checkout root. Desktop handles selection or prompts to add it.
    func open(repositoryURL: URL) async throws {
        try Project.validate(folderURL: repositoryURL)
        guard let applicationURL else { throw OpenError.notInstalled }
        try await openFolder(repositoryURL, applicationURL)
    }
}
