import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ManagedStoreOperationTests {
    private typealias Owner = ManagedStoreOperations
    private typealias Fixture = ManagedToolchainFixture
    private let node = ManagedToolchain.Pin(tool: .node, version: "24.2.0")!
    private let other = ManagedToolchain.Pin(tool: .node, version: "24.3.0")!
    private let installed = ManagedToolchain.Pin(tool: .node, version: "24.4.0")!
    private let npm = ManagedToolchain.Pin(tool: .npm, version: "11.9.0")!

    @Test func waitingCancellationAndIndependentVerifiedRead() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = Gate()
        let tools = fixture.store(beforeInstall: { request in
            if request == "core:node@24.2.0" { await gate.pause() }
            return nil
        })
        // Seed a usable version without a CLI install; the first review creates no store.
        let owner = makeOwner(fixture, tools)
        let first = inputs(node)
        let firstApproval = try await owner.reviewTools(first) { first }
        let firstID = try #require(owner.approve(firstApproval))
        await gate.arrived()
        defer { gate.open() }
        try await fixture.addInstalled(installed)
        let second = inputs(other)
        let secondApproval = try await owner.reviewTools(second) { second }
        let secondID = try #require(owner.approve(secondApproval))
        #expect(owner.states[secondID] == .waiting)
        #expect(secondApproval.observations == [other: .missing])
        let selection = try await owner.preflight(node: installed)
        #expect(selection.node == installed)
        owner.cancel(secondID)
        #expect(owner.states[secondID] == .cancelled([:]))
        gate.open()
        #expect(try await settled(owner, firstID) == .ready)
        #expect(await installRequests(fixture) == ["core:node@24.2.0"])
    }

    @Test(arguments: [false, true]) func staleWhileWaitingAndStaleAfterInstallCannotEarnReady(changeActive: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = Gate()
        let tools = fixture.store(beforeInstall: { _ in await gate.pause(); return nil })
        let owner = makeOwner(fixture, tools)
        let first = inputs(node)
        let second = inputs(other)
        let currentFirst = Current(first), currentSecond = Current(second)
        let firstApproval = try await owner.reviewTools(first) { currentFirst.value }
        let secondApproval = try await owner.reviewTools(second) { currentSecond.value }
        let firstID = try #require(owner.approve(firstApproval))
        await gate.arrived()
        defer { gate.open() }
        let secondID = try #require(owner.approve(secondApproval))
        if changeActive { currentFirst.value = inputs(node, revision: "changed while installing") }
        currentSecond.value = inputs(other, revision: "changed while waiting")
        gate.open()
        let firstState = try await settled(owner, firstID)
        let secondState = try await settled(owner, secondID)
        if changeActive {
            guard case .failed(let message, let residual) = firstState else {
                Issue.record("Changed in-flight input must not earn Ready"); return
            }
            #expect(message == ManagedStoreError.stale.localizedDescription)
            #expect(residual[node] == .verified)
        } else {
            #expect(firstState == .ready)
        }
        #expect(secondState == .failed(ManagedStoreError.stale.localizedDescription, [:]))
        #expect(await installRequests(fixture) == ["core:node@24.2.0"])
    }

    @Test func queuedApprovalCannotDownloadNodeThatDisappearedWithoutRevisionChange() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = Gate()
        let tools = fixture.store(beforeInstall: { request in
            if request == "core:node@24.3.0" { await gate.pause() }
            return nil
        })
        let owner = makeOwner(fixture, tools)
        let blocker = inputs(other)
        let first = try await owner.reviewTools(blocker) { blocker }
        let firstID = try #require(owner.approve(first))
        await gate.arrived()
        defer { gate.open() }
        try await fixture.addInstalled(node)
        let input = Owner.Inputs(target: "project", revision: "one",
                                 requests: [.init(pin: node, node: node), .init(pin: npm, node: node)])
        let approval = try await owner.reviewTools(input) { input }
        #expect(approval.observations == [node: .verified, npm: .missing])
        let id = try #require(owner.approve(approval))
        #expect(owner.states[id] == .waiting)
        try await fixture.removeInstalled(node)
        gate.open()
        #expect(try await settled(owner, firstID) == .ready)
        #expect(try await settled(owner, id) == .failed(ManagedStoreError.stale.localizedDescription, [:]))
        #expect(await installRequests(fixture) == ["core:node@24.3.0"])
        let fresh = try await owner.reviewTools(input) { input }
        #expect(fresh.observations == [node: .missing, npm: .missing])
        let retry = try #require(owner.approve(fresh))
        #expect(try await settled(owner, retry) == .ready)
        #expect(await installRequests(fixture) == ["core:node@24.3.0", "core:node@24.2.0", "aqua:npm/cli@11.9.0"])
    }

    @Test func laterDispatchRechecksInventoryAfterEarlierInstall() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tools = fixture.store(beforeInstall: { request in
            if request == "core:node@24.3.0" {
                do { try await fixture.removeInstalled(node) } catch { Issue.record(error) }
            }
            return nil
        })
        // Create the isolated context and seed the previously verified Node offline.
        try await tools.installAfterApproval(.init(pin: installed, node: installed))
        try await fixture.addInstalled(node)
        let owner = makeOwner(fixture, tools)
        let input = Owner.Inputs(target: "project", revision: "one", requests: [
            .init(pin: node, node: node), .init(pin: other, node: other), .init(pin: npm, node: other)
        ])
        let approval = try await owner.reviewTools(input) { input }
        #expect(approval.observations == [node: .verified, other: .missing, npm: .missing])
        let id = try #require(owner.approve(approval))
        let residual: [ManagedToolchain.Pin: ManagedToolchain.Observation] = [node: .missing, other: .verified, npm: .missing]
        #expect(try await settled(owner, id) == .failed(ManagedStoreError.stale.localizedDescription, residual))
        #expect(await installRequests(fixture) == ["core:node@24.4.0", "core:node@24.3.0"])
    }

    @Test(arguments: [false, true]) func cancellationReconcilesOnlyAfterDispatch(dispatched: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = Gate()
        let tools = fixture.store(beforeInstall: { _ in
            if dispatched { await gate.pause() }
            return nil
        })
        let owner = makeOwner(fixture, tools)
        let input = inputs(node)
        let checks = CheckCount()
        let approval = try await owner.reviewTools(input) {
            checks.value += 1
            // Review, dequeued validation, per-request validation, pre-dispatch validation.
            if !dispatched, checks.value == 4 { await gate.pause() }
            return input
        }
        let id = try #require(owner.approve(approval))
        await gate.arrived()
        defer { gate.open() }
        #expect(await tools.hasOutstandingMutation())
        let before = await fixture.calls.count
        owner.cancel(id)
        gate.open()
        let observed: [ManagedToolchain.Pin: ManagedToolchain.Observation] = dispatched ? [node: .verified] : [:]
        #expect(try await settled(owner, id) == .cancelled(observed))
        #expect(!(await tools.hasOutstandingMutation()))
        if dispatched {
            #expect(await fixture.calls.count > before + 1) // Install plus offline reconciliation.
        } else {
            #expect(await fixture.calls.count == before)
            #expect(await installRequests(fixture).isEmpty)
        }
    }

    @Test func offlineRefreshCreditsUnrelatedInventoryDespiteJournalOwnership() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let boot = UUID()
        let tools = fixture.store(boot: { boot })
        let owner = makeOwner(fixture, tools)
        await fixture.interruptNextInstall()
        let input = inputs(node)
        let approval = try await owner.reviewTools(input) { input }
        let id = try #require(owner.approve(approval))
        guard case .unresolved = try await settled(owner, id) else {
            Issue.record("Expected the installed Node to remain journal-owned"); return
        }
        try await fixture.addInstalled(other)
        let reopened = fixture.store(boot: { boot })
        #expect(try await reopened.refreshInstalledVersions().installedVersions(for: .node) == [other])
        #expect(await reopened.hasOutstandingMutation())
    }

    @Test(arguments: [false, true])
    func providerRecheckSupersedesHistoricalUnresolvedJob(lockAfterInitialInspection: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = Gate()
        let journalCheck = Gate()
        defer { gate.open(); journalCheck.open() }
        let root = fixture.base.appendingPathComponent("provider")
        let another = PrivateMiseProvisioning(root: root, download: { _, stage in
            await gate.pause()
            try Data("inert".utf8).write(to: stage)
        }, integrity: { _, _ in true }, probe: { _, _, _ in
            .init(succeeded: true, stdout: "2026.11.10", stderr: "", terminationStatus: 0, timedOut: false)
        })
        let owner = Owner(mise: .init(root: root, download: { _, _ in
            Issue.record("A locked provider must not start another acquisition")
        }, integrity: { _, _ in true }), tools: fixture.store(), beforeProviderJournalCheck: {
            if lockAfterInitialInspection { await journalCheck.pause() }
        })
        await owner.refreshProvider()
        let approval = try #require(owner.reviewProvider())
        let earlyID: UUID?
        if lockAfterInitialInspection {
            let approvedID = try #require(owner.approve(approval))
            earlyID = approvedID
            await journalCheck.arrived()
        } else {
            earlyID = nil
        }
        let otherOwner = Task { await another.installAfterApproval() }
        await gate.arrived()
        journalCheck.open()
        let id = try #require(earlyID ?? owner.approve(approval))
        guard case .unresolved = try await settled(owner, id) else {
            Issue.record("Expected the other owner's lock to block acquisition"); return
        }
        await owner.refreshProvider()
        guard case .unresolved = owner.provider else {
            Issue.record("Recheck must still show actual uncertainty"); return
        }
        #expect(owner.reviewProvider() == nil)
        #expect(!owner.hasUnconfirmedCleanup)
        gate.open()
        guard case .ready(let executable) = await otherOwner.value.state else {
            Issue.record("The other owner should commit the fake provider"); return
        }
        await owner.refreshProvider()
        #expect(owner.provider == .ready(executable))
        #expect(owner.providerJob == nil)
        guard case .unresolved = owner.states[id] else {
            Issue.record("Historical job should remain queryable"); return
        }
        #expect(await prepareForApplicationTermination(loginCoordinator: nil, managedStore: owner) { true })
    }

    @Test func ownedProviderCleanupRemainsStickyAndSameBootJournalBlocksAcquisition() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = fixture.base.appendingPathComponent("provider")
        let mise = PrivateMiseProvisioning(root: root, download: { _, stage in
            try Data("inert".utf8).write(to: stage)
        }, integrity: { _, _ in true }, probe: { _, _, _ in
            .init(succeeded: false, stdout: "", stderr: "", terminationStatus: -1, timedOut: true,
                  cleanupUnconfirmed: true)
        })
        let owner = Owner(mise: mise, tools: fixture.store())
        await owner.refreshProvider()
        let approval = try #require(owner.reviewProvider())
        let id = try #require(owner.approve(approval))
        guard case .unresolved = try await settled(owner, id) else {
            Issue.record("Expected unresolved cleanup of the probe this operation dispatched"); return
        }
        await owner.refreshProvider()
        #expect(owner.providerJob == nil)
        #expect(owner.hasUnconfirmedCleanup)
        #expect(!(await prepareForApplicationTermination(loginCoordinator: nil, managedStore: owner) { true }))

        let reopened = PrivateMiseProvisioning(root: root, download: { _, _ in
            Issue.record("A same-boot probe journal must not be replayed")
        })
        guard case .state(.unresolved) = await reopened.installAfterApproval() else {
            Issue.record("A historical journal must block acquisition without claiming current probe ownership"); return
        }
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("transaction").path))
    }

    @Test func partialSuccessRequiresReinspectionAndNewConsent() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let failure = FailOnce()
        let tools = fixture.store(beforeInstall: { request in
            guard request == "aqua:npm/cli@11.9.0", await failure.take() else { return nil }
            return .init(succeeded: false, stdout: "", stderr: "fixture failure", terminationStatus: 1, timedOut: false)
        })
        let owner = makeOwner(fixture, tools)
        let initial = Owner.Inputs(target: "project", revision: "one", requests: [.init(pin: node, node: node), .init(pin: npm, node: node)])
        let approval = try await owner.reviewTools(initial) { initial }
        let oldApproval = try await owner.reviewTools(initial) { initial }
        let id = try #require(owner.approve(approval))
        guard case .failed(_, let residual) = try await settled(owner, id) else {
            Issue.record("Expected reinspection after the second install failed"); return
        }
        #expect(residual == [node: .verified, npm: .missing])
        #expect(owner.approve(approval) == nil)
        let oldID = try #require(owner.approve(oldApproval))
        #expect(try await settled(owner, oldID) == .failed(ManagedStoreError.stale.localizedDescription, [:]))
        let retry = Owner.Inputs(target: "project", revision: "one", requests: [.init(pin: npm, node: node)])
        let fresh = try await owner.reviewTools(retry) { retry }
        #expect(fresh.observations == [npm: .missing])
        let retryID = try #require(owner.approve(fresh))
        #expect(try await settled(owner, retryID) == .ready)
        #expect(await installRequests(fixture) == ["core:node@24.2.0", "aqua:npm/cli@11.9.0", "aqua:npm/cli@11.9.0"])
    }

    @Test func uncertainCleanupSurvivesRelaunchAndRequiresActualInventoryAfterReboot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let boot = UUID()
        let original = makeOwner(fixture, fixture.store(boot: { boot }))
        await fixture.interruptNextInstall()
        let input = inputs(node)
        let approval = try await original.reviewTools(input) { input }
        let otherInput = inputs(other)
        let waitingApproval = try await original.reviewTools(otherInput) { otherInput }
        let id = try #require(original.approve(approval))
        let waitingID = try #require(original.approve(waitingApproval))
        #expect(original.states[waitingID] == .waiting)
        guard case .unresolved = try await settled(original, id) else {
            Issue.record("Unconfirmed cleanup must retain ownership"); return
        }
        #expect(!(await original.cancelAndWait()))
        let reopened = makeOwner(fixture, fixture.store(boot: { boot }))
        await #expect(throws: ManagedStoreError.unresolved) { try await reopened.reviewTools(input) { input } }
        await #expect(throws: ManagedStoreError.unresolved) { try await reopened.preflight(node: node) }
        #expect(reopened.states.isEmpty)
        #expect(await installRequests(fixture) == ["core:node@24.2.0"])

        let reboot = UUID()
        let afterReboot = makeOwner(fixture, fixture.store(boot: { reboot }))
        let fresh = try await afterReboot.reviewTools(input) { input }
        #expect(fresh.observations == [node: .verified])
        let retry = try #require(afterReboot.approve(fresh))
        #expect(try await settled(afterReboot, retry) == .ready)
        #expect(await installRequests(fixture) == ["core:node@24.2.0"])
    }

    @Test func projectToolsInstallOnlyPreparesPrivateMise() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let release = PrivateMiseProvisioning.Release.arm64
        let mise = PrivateMiseProvisioning(root: fixture.base.appendingPathComponent("provider"), download: { source, stage in
            #expect(source == release.url)
            try Data("inert".utf8).write(to: stage)
        }, integrity: { _, _ in true }, probe: { _, _, _ in
            .init(succeeded: true, stdout: release.version, stderr: "", terminationStatus: 0, timedOut: false)
        })
        let owner = Owner(mise: mise, tools: fixture.store())
        let dependencies = ProvisioningModelDependencies(
            inspection: .init(
                adminEligibility: { .notAdministrator },
                all: {
                    .init(developerTools: .init(id: .developerTools, state: .missing("missing")), developerToolsExecutableURL: nil,
                          homebrew: .init(id: .homebrew, state: .missing("missing")))
                }
            )
        )
        let model = ProvisioningModel(dependencies: dependencies, managedStore: owner)
        let section = ProjectToolsSection(store: try #require(model.managedStore))
        await model.refreshAdminEligibilityOnOpen()
        await model.checkAgain()
        #expect(!model.isSupportedEnvironment && !model.developerToolsReady)
        #expect(!owner.canReviewProvider)
        await owner.refreshProvider()
        #expect(section.detail.contains("Private mise is not installed"))
        #expect(section.detail.contains("does not change shell files or install project tools or dependencies"))
        #expect(owner.canReviewProvider)
        #expect(owner.providerJob == nil)
        #expect(owner.provider == .missing)
        #expect(await fixture.cliCalls.isEmpty)

        section.prepareMise(.install)
        let id = try #require(owner.providerJob)
        #expect(try await settled(owner, id) == .ready)
        await owner.refreshProvider()
        #expect(section.detail.contains("Ready — private mise verified"))
        #expect(!owner.canReviewProvider)
        #expect(await fixture.cliCalls.isEmpty)

        let unavailable = ProvisioningModel(dependencies: dependencies, managedStoreIssue: "Store could not be opened.")
        #expect(unavailable.managedStore == nil)
        #expect(ProvisioningStatusView(model: unavailable).unavailableProjectToolsDetail == "Private mise is unavailable. Store could not be opened.")
    }

    @Test func aStaleInstallCannotAuthorizeRepair() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = fixture.base.appendingPathComponent("provider")
        let installed = root.appendingPathComponent("mise")
        let mise = PrivateMiseProvisioning(root: root, download: { _, stage in
            try Data("replacement".utf8).write(to: stage)
        }, integrity: { file, _ in
            try file.readToEnd() == Data("replacement".utf8)
        }, probe: { _, _, _ in
            .init(succeeded: true, stdout: "2026.11.10", stderr: "", terminationStatus: 0, timedOut: false)
        })
        let owner = Owner(mise: mise, tools: fixture.store())
        await owner.refreshProvider()
        let stale = try #require(owner.reviewProvider())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try #require(FileManager.default.createFile(atPath: installed.path, contents: Data("old".utf8),
                                                    attributes: [.posixPermissions: 0o500]))
        let id = try #require(owner.approve(stale))
        #expect(try await settled(owner, id) == .failed(ManagedStoreError.stale.localizedDescription, [:]))
        #expect(owner.provider == .needsRepair)
        #expect(try Data(contentsOf: installed) == Data("old".utf8))
        await owner.refreshProvider()
        let section = ProjectToolsSection(store: owner)
        #expect(section.detail.contains("Repair"))
        section.prepareMise(.install)
        #expect(owner.providerJob == nil)
        section.prepareMise(.repair)
        let repair = try #require(owner.providerJob)
        #expect(try await settled(owner, repair) == .ready)
        #expect(await fixture.cliCalls.isEmpty)
    }

    @Test func quitOwnsProviderCancellationWithoutSetupView() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = Gate()
        let mise = PrivateMiseProvisioning(root: fixture.base.appendingPathComponent("provider"), download: { _, _ in
            await gate.pause()
            try Task.checkCancellation()
            Issue.record("Quit should have cancelled provider acquisition")
        })
        let owner = Owner(mise: mise, tools: fixture.store())
        await owner.refreshProvider()
        #expect(owner.provider == .missing)
        let approval = try #require(owner.reviewProvider())
        let id = try #require(owner.approve(approval))
        await gate.arrived()
        let stopped = await prepareForApplicationTermination(loginCoordinator: nil, managedStore: owner) {
            // The termination helper must cancel acquisition before awaiting
            // other subsystems. Let the provider finish its owned cleanup now.
            gate.open()
            return true
        }
        #expect(stopped)
        #expect(owner.states[id] == .cancelled([:]))
        #expect(owner.provider == .cancelled)
        #expect(await installRequests(fixture).isEmpty)
    }

    private func makeOwner(_ fixture: Fixture, _ tools: ManagedToolchain) -> Owner {
        let mise = PrivateMiseProvisioning(root: fixture.base.appendingPathComponent("provider"), download: { _, _ in
            Issue.record("Tool approval must never fetch mise")
        })
        return Owner(mise: mise, tools: tools)
    }

    private func inputs(_ pin: ManagedToolchain.Pin, revision: String = "one") -> Owner.Inputs {
        .init(target: pin.name, revision: revision, requests: [.init(pin: pin, node: pin)])
    }

    private func installRequests(_ fixture: Fixture) async -> [String] {
        await fixture.cliCalls.filter { $0[0] == "install" }.map { $0[1] }
    }

    private func settled(_ owner: Owner, _ id: UUID) async throws -> Owner.State {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let state = owner.states[id], state != .waiting, state != .working { return state }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Operation did not settle")
        throw CancellationError()
    }

    private final class CheckCount { var value = 0 }

    private final class Current {
        var value: Owner.Inputs
        init(_ value: Owner.Inputs) { self.value = value }
    }

    private actor FailOnce {
        var first = true
        func take() -> Bool { defer { first = false }; return first }
    }

    @MainActor
    private final class Gate {
        private var reached = false
        private var released = false
        private var arrival: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?

        func pause() async {
            reached = true
            arrival?.resume()
            arrival = nil
            if !released { await withCheckedContinuation { release = $0 } }
        }
        func arrived() async { if !reached { await withCheckedContinuation { arrival = $0 } } }
        func open() { released = true; release?.resume(); release = nil }
    }
}
