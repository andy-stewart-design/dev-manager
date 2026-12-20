import Foundation

extension ProvisioningModel {
    func installTool(_ id: ProvisioningCheck.ID) async {
        // The consent dialog owns this transition; release its UI lock before
        // the existing eligibility guards run.
        isShowingToolConsent = false
        switch id {
        case .developerTools:
            await requestCommandLineTools()
        case .homebrew:
            await downloadAndOpenHomebrewPackage()
        case .githubCLI:
            await installGitHubCLI()
        case .githubDesktop:
            await installGitHubDesktop()
        }
    }

    func requestCommandLineTools() async {
        guard canRequestCommandLineTools else { return }
        let operationID = UUID()
        guard await inspectTarget(.developerTools, operationID: operationID, phase: .preflight) else {
            finishToolOperation(.developerTools, operationID: operationID)
            return
        }
        guard ownsTool(.developerTools, operationID: operationID), state(for: .developerTools)?.isMissing == true else {
            finishToolOperation(.developerTools, operationID: operationID)
            showError("Apple developer tools changed while setup was waiting; no installer was opened. Check installation again.")
            return
        }
        beginHandoff(.developerTools, operationID: operationID)
        setToolState(.developerTools, .waiting("Apple's installer dialog was requested. Finish or cancel it, then press Check installation; opening the dialog is not completion."))
        showProgress("Requesting Apple's Command Line Tools installer dialog…")

        do {
            try installers.requestCommandLineTools { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self, self.ownsTool(.developerTools, operationID: operationID) else { return }
                    self.finishToolOperation(.developerTools, operationID: operationID)
                    if status == 0 {
                        self.clearMessage()
                    } else {
                        self.showError("Could not request Apple's Command Line Tools installer (status \(status)). Press Check installation before retrying.")
                    }
                }
            }
        } catch {
            guard ownsTool(.developerTools, operationID: operationID) else { return }
            finishToolOperation(.developerTools, operationID: operationID)
            showError("Could not request Apple's Command Line Tools installer: \(error.localizedDescription)")
        }
    }

    func downloadAndOpenHomebrewPackage() async {
        guard canRequestHomebrew else { return }
        let operationID = UUID()
        defer { finishToolOperation(.homebrew, operationID: operationID) }
        guard await inspectTarget(.homebrew, operationID: operationID, phase: .preflight) else { return }
        guard ownsTool(.homebrew, operationID: operationID), state(for: .homebrew)?.isMissing == true else {
            showError("Homebrew changed while setup was waiting; no package was opened. Check installation again.")
            return
        }
        beginHandoff(.homebrew, operationID: operationID)
        setToolState(.homebrew, .waiting("Preparing the official Homebrew.pkg; installation is not complete."))
        showProgress("Looking up the latest official Homebrew.pkg…")

        do {
            // Cancellation propagates to the download. Only the defer above can
            // release this operation, after the downloader has actually returned.
            let packageURL = try await installers.downloadHomebrew { [weak self] in
                guard let self, self.ownsTool(.homebrew, operationID: operationID) else { return }
                self.showProgress("Downloading Homebrew.pkg from Homebrew's official release…")
            }
            try Task.checkCancellation()
            guard ownsTool(.homebrew, operationID: operationID) else { return }
            guard installers.openHomebrewPackage(packageURL) else {
                throw HomebrewProvisioningError.couldNotOpenInstaller
            }
            guard ownsTool(.homebrew, operationID: operationID) else { return }
            setToolState(.homebrew, .waiting("Homebrew.pkg was opened in macOS Installer. Finish or cancel it, then press Check installation; opening it is not success."))
            clearMessage()
        } catch {
            guard ownsTool(.homebrew, operationID: operationID) else { return }
            if Task.isCancelled {
                setToolState(.homebrew, .waiting("Homebrew download was cancelled. Check installation before retrying."))
                clearMessage()
                return
            }
            setToolState(.homebrew, .attention("Homebrew handoff failed: \(error.localizedDescription)"))
            showError("Homebrew handoff failed: \(error.localizedDescription) Press Check installation before retrying.")
        }
    }

    func installGitHubCLI() async {
        await installGitHubTool(.githubCLI, command: ProvisioningGitHubCLIInstaller.installLabel,
                                install: installers.installGitHubCLI)
    }

    func installGitHubDesktop() async {
        await installGitHubTool(.githubDesktop, command: ProvisioningGitHubDesktopInstaller.installLabel,
                                install: installers.installGitHubDesktop)
    }

    private func installGitHubTool(_ id: ProvisioningCheck.ID, command: String,
                                   install: @Sendable () async -> ProvisioningProcessResult) async {
        guard canInstall(id) else { return }
        guard homebrewInstalls.begin() else {
            showError("Another Homebrew install is in progress. Wait for it to finish, then try again.")
            return
        }
        defer { homebrewInstalls.finish() }
        let operationID = UUID()
        defer { finishToolOperation(id, operationID: operationID) }

        guard await inspectTarget(id, operationID: operationID, phase: .preflight),
              ownsTool(id, operationID: operationID), let targetState = state(for: id) else { return }
        if targetState.isReady {
            showProgress("\(id.title) is already installed; no change was made.")
            return
        }
        if id == .githubDesktop, targetState.isMissing {
            // Recheck prerequisites without refreshing CLI discovery or auth.
            for prerequisite in [ProvisioningCheck.ID.developerTools, .homebrew] {
                if homebrewInstalls.terminating { break }
                guard await inspectTarget(id, operationID: operationID, phase: .prerequisite(prerequisite)) else { return }
            }
        }
        guard !homebrewInstalls.terminating, !Task.isCancelled else { clearMessage(); return }
        guard state(for: id)?.isMissing == true, prerequisiteReason(for: id) == nil else {
            showError("\(id.title) needs attention or Apple developer tools and Homebrew are not ready. No change was made.")
            return
        }

        showProgress("Installing \(id.title) through /opt/homebrew/bin/brew…")
        let result = await install()
        guard !Task.isCancelled, ownsTool(id, operationID: operationID) else { return }
        recordInstallationResult(result, label: command)
        guard await inspectTarget(id, operationID: operationID, phase: .reinspecting),
              ownsTool(id, operationID: operationID) else { return }
        if result.succeeded, state(for: id)?.isReady == true {
            clearMessage()
        } else if result.succeeded {
            showError("\(id.title) did not become usable after installation. No further action was taken.")
        } else {
            showError("\(id.title) installation failed: \(result.failureDescription(for: command, timeout: ProvisioningConfiguration.installTimeout)). Review the installation log and Check again.")
        }
    }
}
