#if DEBUG
import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite("Provisioning GitHub Desktop")
struct ProvisioningGitHubDesktopTests {
    @Test("GitHub Desktop uses the official Homebrew cask")
    func installCommand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fakeBrew = directory.appendingPathComponent("brew")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\"\n".write(to: fakeBrew, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeBrew.path)

        let result = await ProvisioningGitHubDesktopInstaller.install(using: fakeBrew)

        #expect(result.succeeded)
        #expect(result.stdout == "install\n--cask\ngithub\n")
    }

    @Test("Setup detects a manually copied GitHub Desktop without requiring Homebrew")
    func detectsManualCopy() async {
        let app = URL(fileURLWithPath: "/Applications/GitHub Desktop.app")
        let inspection = await ProvisioningInspector.inspect(target: .githubDesktop, findApplication: { identifier in
            #expect(identifier == "com.github.GitHubClient")
            return app
        })
        let detected = inspection.checks.first { $0.id == .githubDesktop }?.state ?? .checking
        let probe = DesktopInstallProbe(preflight: detected)
        let model = await makeModel(probe, desktop: detected, homebrew: .missing("brew missing"))

        #expect(model.checks.first { $0.id == .githubDesktop }?.state.isReady == true)
        #expect(!model.canInstallGitHubDesktop)
        await model.installGitHubDesktop()
        #expect(await probe.installCount == 0)
        #expect(await probe.inspectedIDs.isEmpty)
    }

    @Test("No macOS registration is reported as missing")
    func detectsMissingApp() async {
        let inspection = await ProvisioningInspector.inspect(target: .githubDesktop, findApplication: { _ in nil })
        #expect(inspection.checks.first { $0.id == .githubDesktop }?.state.isMissing == true)
    }

    @Test("Missing prerequisites prevent a GitHub Desktop install", arguments: [true, false])
    func ineligibleWithoutPrerequisites(missingDeveloperTools: Bool) async {
        let probe = DesktopInstallProbe(preflight: .missing("app missing"))
        let model = await makeModel(
            probe,
            developerTools: missingDeveloperTools ? .missing("developer tools missing") : .ready("Apple"),
            homebrew: missingDeveloperTools ? .ready("Homebrew") : .missing("brew missing")
        )

        #expect(!model.canInstallGitHubDesktop)
        await model.installGitHubDesktop()
        #expect(await probe.installCount == 0)
    }

    @Test("Preflight skips brew if the app appears or Homebrew stops being ready", arguments: [true, false])
    func skipsInstallAfterPreflight(appAppeared: Bool) async {
        let probe = DesktopInstallProbe(
            preflight: appAppeared ? .ready("app found") : .missing("app missing"),
            preflightHomebrew: appAppeared ? .ready("Homebrew") : .missing("brew disappeared")
        )
        let model = await makeModel(probe)
        #expect(model.canInstallGitHubDesktop)

        await model.installGitHubDesktop()

        let expectedChecks: [ProvisioningCheck.ID] = appAppeared ? [.githubDesktop] : [.githubDesktop, .developerTools, .homebrew]
        #expect(await probe.inspectedIDs == expectedChecks)
        #expect(await probe.installCount == 0)
        #expect(!model.canInstallGitHubDesktop)
        #expect(!model.isBusy)
    }

    @Test("A successful cask install must be verified by detecting the app", arguments: [true, false])
    func verifiesInstall(appFound: Bool) async {
        let probe = DesktopInstallProbe(
            preflight: .missing("app missing"),
            postflight: appFound ? .ready("app found") : .missing("app still missing")
        )
        let model = await makeModel(probe)
        #expect(model.canInstallGitHubDesktop)
        #expect(model.rowAction(for: .githubDesktop).isEnabled)
        model.isShowingToolConsent = true
        #expect(!model.rowAction(for: .githubDesktop).isEnabled)

        await model.installTool(.githubDesktop)

        #expect(!model.isShowingToolConsent)
        #expect(await probe.inspectedIDs == [.githubDesktop, .developerTools, .homebrew, .githubDesktop])
        #expect(await probe.installCount == 1)
        #expect(model.checks.first { $0.id == .githubDesktop }?.state.isReady == appFound)
        #expect((model.messagePresentation?.isError == true) == !appFound)
        #expect(!model.isBusy)
    }

    @Test("Brew failure reports an error and releases the operation")
    func reportsInstallFailure() async {
        let probe = DesktopInstallProbe(preflight: .missing("app missing"), brewSucceeded: false)
        let model = await makeModel(probe)

        await model.installGitHubDesktop()

        #expect(await probe.installCount == 1)
        #expect(model.messagePresentation?.isError == true)
        #expect(model.installationFailureLogURL == URL(fileURLWithPath: "/tmp/github-desktop-test.log"))
        #expect(!model.isBusy)
    }

    private func makeModel(
        _ probe: DesktopInstallProbe,
        desktop: ProvisioningCheck.State = .missing("app missing"),
        developerTools: ProvisioningCheck.State = .ready("Apple"),
        homebrew: ProvisioningCheck.State = .ready("Homebrew")
    ) async -> ProvisioningModel {
        let model = ProvisioningModel(dependencies: ProvisioningModelDependencies(
            adminEligibility: { .administrator },
            inspect: {
                ProvisioningInspection(
                    developerTools: .init(id: .developerTools, state: developerTools),
                    developerToolsExecutableURL: nil,
                    homebrew: .init(id: .homebrew, state: homebrew),
                    githubDesktop: .init(id: .githubDesktop, state: desktop)
                )
            },
            inspectTarget: { await probe.inspect($0) },
            installGitHubDesktop: { await probe.install() },
            recordInstallation: { label, _ in
                #expect(label == "brew install --cask github")
                return .wrote(URL(fileURLWithPath: "/tmp/github-desktop-test.log"))
            }
        ))
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        return model
    }
}

private actor DesktopInstallProbe {
    let preflight: ProvisioningCheck.State
    let preflightHomebrew: ProvisioningCheck.State
    let postflight: ProvisioningCheck.State
    let brewSucceeded: Bool
    private(set) var inspectedIDs: [ProvisioningCheck.ID] = []
    private(set) var installCount = 0

    init(
        preflight: ProvisioningCheck.State,
        preflightHomebrew: ProvisioningCheck.State = .ready("Homebrew"),
        postflight: ProvisioningCheck.State = .missing("app still missing"),
        brewSucceeded: Bool = true
    ) {
        self.preflight = preflight
        self.preflightHomebrew = preflightHomebrew
        self.postflight = postflight
        self.brewSucceeded = brewSucceeded
    }

    func inspect(_ id: ProvisioningCheck.ID) -> ProvisioningTargetedInspection {
        let state: ProvisioningCheck.State
        switch id {
        case .githubDesktop: state = inspectedIDs.contains(.githubDesktop) ? postflight : preflight
        case .developerTools: state = .ready("Apple")
        case .homebrew: state = preflightHomebrew
        case .githubCLI:
            Issue.record("Installing Desktop should not inspect GitHub CLI")
            state = .checking
        }
        inspectedIDs.append(id)
        return .init(checks: [.init(id: id, state: state)])
    }

    func install() -> ProvisioningProcessResult {
        #expect(inspectedIDs == [.githubDesktop, .developerTools, .homebrew])
        installCount += 1
        return .init(succeeded: brewSucceeded, stdout: "", stderr: brewSucceeded ? "" : "cask failed",
                     terminationStatus: brewSucceeded ? 0 : 1, timedOut: false)
    }
}
#endif
