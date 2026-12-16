import SwiftUI

struct GitHubDesktopButton: View {
    let project: Project
    let openSetup: () -> Void
    let reviewInitialization: (GitRepositoryReview) -> Void

    @Environment(\.scenePhase) private var scenePhase
    // Both opening and initializing are valid actions. Disable only on a confirmed lookup error.
    @State private var disabledReason: String?
    @State private var isOpening = false
    @State private var openError: Error?
    @State private var showingError = false

    // Activating Desktop changes the scene phase. Don't cancel a launch in progress.
    private enum Request: Equatable {
        case check(ScenePhase)
        case open
    }

    var body: some View {
        let request: Request = isOpening ? .open : .check(scenePhase)
        Button("Open in GitHub Desktop", image: .gitHubMark) {
            isOpening = true
        }
        .disabled(isOpening || disabledReason != nil)
        .help(disabledReason ?? "Open in GitHub Desktop")
        .accessibilityHint(disabledReason ?? "")
        .task(id: request) {
            switch request {
            case .check(.active):
                await checkAvailability()
            case .check:
                break
            case .open:
                await openProject()
            }
        }
        .alert("Couldn’t open in GitHub Desktop", isPresented: $showingError, presenting: openError) { error in
            if error as? GitHubDesktop.OpenError == .notInstalled {
                Button("Open Setup", action: openSetup)
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { error in
            if error as? GitHubDesktop.OpenError == .notInstalled {
                Text("GitHub Desktop isn’t installed. You can install it from Setup.")
            } else {
                Text(error.localizedDescription)
            }
        }
    }

    private func checkAvailability() async {
        do {
            _ = try await GitHubDesktop.repositoryURL(for: project.folderURL)
        } catch GitHubDesktop.OpenError.notRepository {
            // An accessible folder without a checkout is eligible for initialization.
        } catch {
            if !Task.isCancelled { disabledReason = error.localizedDescription }
            return
        }
        if !Task.isCancelled { disabledReason = nil }
    }

    private func openProject() async {
        defer { isOpening = false }
        do {
            if let review = try await GitHubDesktop().openOrReview(project), !Task.isCancelled {
                reviewInitialization(review)
            }
        } catch {
            guard !Task.isCancelled else { return }
            openError = error
            showingError = true
        }
    }
}
