import SwiftUI

struct GitHubDesktopButton: View {
    let folder: URL
    let openSetup: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var disabledReason: String? = "Checking for a Git repository…"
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
        Button("Open in GitHub Desktop", systemImage: "arrow.triangle.branch") {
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
            _ = try await GitHubDesktop.repositoryURL(for: folder)
            if !Task.isCancelled { disabledReason = nil }
        } catch {
            if !Task.isCancelled { disabledReason = error.localizedDescription }
        }
    }

    private func openProject() async {
        defer { isOpening = false }
        do {
            try await GitHubDesktop().openProject(at: folder)
        } catch {
            guard !Task.isCancelled else { return }
            openError = error
            showingError = true
        }
    }
}
