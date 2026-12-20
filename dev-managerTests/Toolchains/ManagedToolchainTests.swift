import Foundation
import Testing
@testable import dev_manager

@Suite(.timeLimit(.minutes(1)))
struct ManagedToolchainTests {
    typealias Pin = ManagedToolchain.Pin
    private typealias Attention = ManagedToolchain.Attention
    private let node = Pin(tool: .node, version: "24.2.0")!
    private let npm = Pin(tool: .npm, version: "11.9.0")!
    private let pnpm11 = Pin(tool: .pnpm, version: "11.5.0")!
    private let pnpm12 = Pin(tool: .pnpm, version: "12.2.0")!

    @Test func plainExactPinDoesNotRequireCandidatesOrProvider() async throws {
        for value in ["24", "v24.0.0", "24.0.0-rc.1", "24.0.0+meta", "024.0.0", "24.0.0\n", "24.0.0@latest",
                      "--force", "^24.0.0", "https://example.org/node", "node/24.0.0", "２４.0.0"] {
            #expect(Pin(tool: .node, version: value) == nil)
        }
        let directory = try makeTestTemporaryDirectory(resolvingRealPath: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("store")
        let store = ManagedToolchain(root: root, run: { _, _ in
            Issue.record("No CLI or probe without a verified provider")
            return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false)
        })
        #expect(await store.snapshot().installedVersions(for: .node).isEmpty)
        #expect(Pin(tool: .node, version: "999.2.0")?.name == "node@999.2.0")
        do {
            try await store.installAfterApproval(.init(pin: node, node: node))
            Issue.record("An install needs verified mise")
        } catch Attention.supplyBlocked { }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func pendingSelectorsRequireAnExactResultInTheRequestedSeries() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        let requested = try GuidedVersions(nodeChoice: .release(major: 24), managerChoice: .latestPnpm)
        for invalid in ["", "25.0.0", "24", "24.0.0-beta"] {
            await fixture.setLatest(invalid)
            await #expect(throws: Attention.self) { try await store.resolveForSetup(requested) }
        }
        await fixture.setLatest(node.version)
        let result = try await store.resolveForSetup(requested)
        #expect(result.node == node && result.managerChoice.value == "12.1.0")
        let calls = await fixture.cliCalls
        #expect(calls.allSatisfy { $0.first == "latest" })
        #expect(try await store.resolveForSetup(result) == result)
        #expect(await fixture.cliCalls == calls)
    }

    @Test func installedMenuRefreshChecksVersionsWithoutCreditingPairings() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        try await store.installAfterApproval(.init(pin: node, node: node))
        try await store.installAfterApproval(.init(pin: pnpm11, node: node))
        #expect(await store.snapshot().installedVersions(for: .pnpm) == [pnpm11])
        let newer = Pin(tool: .node, version: "24.10.0")!
        try await fixture.addInstalled(newer)
        try await fixture.addInstalled(pnpm12)
        try await fixture.addInstalled(npm)
        try await fixture.addInstalled(Pin(tool: .pnpm, version: "13.0.0")!)
        let broken = Pin(tool: .node, version: "26.0.0")!
        try await fixture.addInstalled(broken)
        try await fixture.overrideInstalledVersion(broken, entry: "node", to: "v26.0.1")
        let escaped = Pin(tool: .node, version: "25.0.0")!
        await fixture.overridePrefix(for: escaped, to: fixture.base)

        let reopened = fixture.store()

        let before = await fixture.calls.count
        let facts = try await reopened.refreshInstalledVersions()
        let probes = await fixture.calls.dropFirst(before).filter { $0.arguments.last == "--version" }
        #expect(probes.count == 7) // Three Node probes, two bundled npm probes, two supported native pnpm probes.
        #expect(facts.bundledNpmVersions.keys.count == 2)
        #expect(facts.installedVersions(for: .node) == [newer, node])
        #expect(facts.installedVersions(for: .pnpm) == [pnpm12, pnpm11])
        #expect(facts.installedVersions(for: .npm) == [npm])
        #expect(facts.nodes.isEmpty && facts.selections.isEmpty)
        await fixture.overridePath(for: pnpm11, to: "relative/pnpm")
        await #expect(throws: Attention.self) { try await reopened.preflight(node: node, manager: .exact(pnpm11)) }

        let boot = UUID()
        let journal = ManagedStoreJournal(root: fixture.base.appendingPathComponent("private store"), boot: { boot })
        let lease = try journal.reserve([.init(pin: pnpm12, node: node)])
        defer { try? journal.finish(lease) }
        let leased = fixture.store(boot: { boot })
        let leasedFacts = try await leased.refreshInstalledVersions()
        #expect(leasedFacts.installedVersions(for: .pnpm).isEmpty)
        let calls = await fixture.calls.count
        await #expect(throws: ManagedStoreError.unresolved) { try await leased.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)).node }
        #expect(await fixture.calls.count == calls)
    }

    @Test func latestNodeLTSQueriesOnlyTheOfficialAliasAndRequiresAnExactVersion() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        #expect(try await store.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)).node == node)
        #expect(await fixture.cliCalls == [["latest", "core:node@lts"]])
        #expect(await store.snapshot().installedVersions(for: .node).isEmpty)
        for output in ["v24.2.0", "24.2.0-rc.1", " 24.2.0", "24.2.0\n24.2.1"] {
            await fixture.setLatest(output)
            await #expect(throws: Attention.self) { try await store.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm)).node }
        }
    }

    @Test func setupCapturesFullJSONAndRejectsOverflow() async throws {
        let directory = try makeTestTemporaryDirectory(resolvingRealPath: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mise = directory.appendingPathComponent("fake-mise")
        let payload = directory.appendingPathComponent("versions.json")
        let helper = "#!/bin/sh\n/bin/cat '\(payload.path)' >&2\nexec /bin/cat '\(payload.path)'\n"
        try Data(helper.utf8).write(to: mise)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mise.path)
        let store = ManagedToolchain(root: directory.appendingPathComponent("store"), verifiedProvider: { mise },
                                     run: { invocation, timeout in
            if invocation.arguments.contains("latest") { return .init(succeeded: true, stdout: "24.2.0", stderr: "", terminationStatus: 0, timedOut: false) }
            let result = await invocation.run(timeout: timeout)
            #expect(result.stderrTruncated)
            #expect(result.stderr.utf8.count == 12_000)
            return result
        })
        _ = try await store.resolveForSetup(.init(nodeChoice: .lts, managerChoice: .bundledNpm))
        let json = try JSONSerialization.data(withJSONObject: (0..<2_000).map {
            ["version": "25.0.\($0)", "installed": false] as [String: Any]
        })
        #expect(json.count > 12_000)
        try json.write(to: payload)
        _ = try await store.refreshInstalledVersions()

        var oversized = Data(repeating: 0x20, count: ProvisioningStdoutCapture.managedJSONLimit)
        oversized.append(Data("[]".utf8))
        try oversized.write(to: payload)
        await #expect(throws: Attention.self) { try await store.refreshInstalledVersions() }
    }

    @Test func failedNodeValidationInvalidatesEveryPairingButManagerFailureDoesNot() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        try await store.installAfterApproval(.init(pin: node, node: node))
        try await store.installAfterApproval(.init(pin: npm, node: node))
        try await store.installAfterApproval(.init(pin: pnpm11, node: node))
        let npmSelection = try await store.preflight(node: node, manager: .exact(npm))
        await fixture.overridePath(for: npm, to: "relative/npm")
        await #expect(throws: Attention.self) { try await store.preflight(node: node, manager: .exact(npm)) }
        let afterManagerFailure = await store.snapshot()
        #expect(afterManagerFailure.nodes == [node])
        #expect(afterManagerFailure.installedVersions(for: .npm).isEmpty)
        #expect(afterManagerFailure.installedVersions(for: .pnpm) == [pnpm11])

        await fixture.overridePath(for: npm, to: nil)
        _ = try await store.preflight(node: node, manager: .exact(npm))
        await fixture.overrideVersion(for: npmSelection.nodeExecutable.path, to: "v24.2.1")
        await #expect(throws: Attention.self) { try await store.preflight(node: node, manager: .exact(npm)) }
        let afterNodeFailure = await store.snapshot()
        #expect(afterNodeFailure.nodes.isEmpty)
        #expect(afterNodeFailure.selections.isEmpty)
        #expect(afterNodeFailure.installedVersions(for: .pnpm).isEmpty)

        // Re-verifying Node alone must not revive pairings that depended on the failed check.
        await fixture.overrideVersion(for: npmSelection.nodeExecutable.path, to: "v" + node.version)
        _ = try await store.preflight(node: node)
        #expect(await store.snapshot().installedVersions(for: .pnpm).isEmpty)
    }

    @Test func managerCoexistenceAndWorkloadControls() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        try await store.installAfterApproval(.init(pin: node, node: node))
        let bundled = try await store.preflight(node: node)
        #expect(bundled.bundledNpm)
        #expect(bundled.manager.version == "11.0.2")
        #expect(bundled.managerEntry.lastPathComponent == "npm-cli.js")
        let sameVersion = try #require(Pin(tool: .npm, version: bundled.manager.version))
        do {
            _ = try await store.preflight(node: node, manager: .exact(sameVersion))
            Issue.record("Exact standalone npm cannot fall back even to matching bundled npm")
        } catch Attention.missing { }
        for pin in [npm, pnpm11, pnpm12] {
            try await store.installAfterApproval(.init(pin: pin, node: node))
        }
        let reopened = fixture.store()
        #expect(try await reopened.refreshInstalledVersions().installedVersions(for: .pnpm) == [pnpm12, pnpm11])
        let project = fixture.base.appendingPathComponent("registered")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        for pin in [pnpm11, pnpm12, pnpm11, npm] {
            let selection = try await reopened.preflight(node: node, manager: .exact(pin))
            #expect(selection.manager == pin)
            #expect(selection.nodeExecutable == bundled.nodeExecutable)
            #expect(!selection.bundledNpm)
            let before = await fixture.calls.count
            await #expect(throws: Attention.self) {
                try await reopened.runVerificationFixture(selection, registeredFolder: project, script: "--recursive", timeout: 3)
            }
            #expect(await fixture.calls.count == before)
            _ = try await reopened.runVerificationFixture(selection, registeredFolder: project, script: "dev:fixture", timeout: 3)
            let call = try #require(await fixture.calls.last)
            #expect(call.folder.path == project.path)
            #expect(call.environment["PWD"] == project.path)
            let preflight = await fixture.calls.dropFirst(before).dropLast()
            #expect(preflight.allSatisfy { $0.folder.path == fixture.base.appendingPathComponent("private store/context").path })
            #expect(preflight.allSatisfy { $0.environment["MISE_OFFLINE"] == "1" })
            #expect(preflight.allSatisfy { $0.environment["FIXTURE_TOKEN"] == nil })
            #expect(call.environment["PATH"]?.hasSuffix("/bin:/fixture/tools:/usr/bin:/bin") == true)
            #expect(call.environment["npm_config_script_shell"] == nil)
            #expect(call.environment["HOME"] == "/fixture/home")
            #expect(call.environment["FIXTURE_TOKEN"] == "fake-token")
            #expect(call.environment["npm_config_userconfig"] == "/fixture/home/custom-npmrc")
            #expect(call.environment["npm_config_offline"] == nil)
            #expect(call.environment["MISE_OFFLINE"] == nil)
            if pin == npm {
                #expect(call.executable == selection.nodeExecutable)
                #expect(call.arguments == [selection.managerEntry.path, "run", "--", "dev:fixture"])
            } else {
                #expect(call.executable == selection.managerEntry)
                #expect(call.arguments == ["--pm-on-fail=ignore", "run", "--", "dev:fixture"])
                #expect(call.environment["pnpm_config_script_shell"] == nil)
            }
        }
        let calls = await fixture.calls.count
        let unknown = Pin(tool: .pnpm, version: "13.0.0")!
        await #expect(throws: Attention.self) { try await reopened.preflight(node: node, manager: .exact(unknown)) }
        await #expect(throws: Attention.self) { try await reopened.installAfterApproval(.init(pin: unknown, node: node)) }
        #expect(await fixture.calls.count == calls)

        let last = try #require(await fixture.calls.last { $0.environment["npm_config_offline"] == "true" })
        let user = try #require(last.environment["npm_config_userconfig"])
        let global = try #require(last.environment["npm_config_globalconfig"])
        #expect(user != global)
        for path in [user, global] {
            #expect(URL(fileURLWithPath: path).deletingLastPathComponent().path == last.folder.path)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
        }
        try FileManager.default.removeItem(atPath: user)
        try FileManager.default.createSymbolicLink(atPath: user, withDestinationPath: global)
        do {
            _ = try await reopened.preflight(node: node, manager: .exact(npm))
            Issue.record("A symlink must not supply npm configuration")
        } catch Attention.unverified(let path) {
            #expect(path == user)
        }
    }

    @Test func dependencyPreparationPreservesApprovedCommandAndKeepsProbesOffline() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        try await store.installAfterApproval(.init(pin: node, node: node))
        try await fixture.addInstalled(npm)
        let setupCalls = await fixture.cliCalls.count
        let folder = fixture.base.appendingPathComponent("registered")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let target = try #require(WorkspaceScope.Directory(folder).ancestry.last)
        let versions = ["11.28.3", "11.29.1", "12.18.0", "12.28.0", "12.29.1"]
        var managers: [ManagedToolchain.Manager] = [.bundledNpm, .exact(npm)]
        for version in versions {
            let pin = try #require(Pin(tool: .pnpm, version: version))
            try await fixture.addInstalled(pin)
            managers.append(.exact(pin))
        }
        for manager in managers {
            let selection = try await store.preflight(node: node, manager: manager)
            let command = try ManagedToolchain.dependencyInstallCommand(for: selection)
            let count = await fixture.calls.count
            let install = try await store.prepareDependencyInstall(command, registeredFolder: folder, target: target)
            defer { try? install.prepared.removeLaunchDirectory() }
            let invocation = install.prepared.invocation
            let env = invocation.environment
            #expect(invocation.arguments == command.arguments)
            #expect(invocation.executable == command.executable)
            #expect(invocation.folder == folder)
            #expect(env["npm_config_offline"] == nil)
            #expect(env["MISE_OFFLINE"] == nil)
            #expect(env["HOME"] == "/fixture/home")
            #expect(env["FIXTURE_TOKEN"] == "fake-token")
            #expect(env["npm_config_userconfig"] == "/fixture/home/custom-npmrc")
            let bin = try #require(install.prepared.launchDirectory).appendingPathComponent("bin/node")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: bin.path) == selection.nodeExecutable.path)
            if selection.manager.tool == .npm {
                #expect(command.arguments == [selection.managerEntry.path, "install"])
                #expect(command.executable == selection.nodeExecutable)
            } else {
                #expect(command.arguments == ["install", "--pm-on-fail=ignore", "--no-runtime"])
                #expect(command.executable == selection.managerEntry)
                #expect(env["pnpm_config_offline"] == nil)
                #expect(env["pnpm_config_script_shell"] == nil)
            }
            let probes = await fixture.calls.dropFirst(count)
            #expect(probes.allSatisfy { $0.folder != folder })
            let managerProbes = probes.filter { $0.environment["npm_config_offline"] == "true" }
            #expect(!managerProbes.isEmpty && managerProbes.allSatisfy { $0.arguments.last == "--version" })
            #expect(probes.allSatisfy { $0.environment["FIXTURE_TOKEN"] == nil })
            #expect(probes.allSatisfy { $0.environment["MISE_OFFLINE"] == "1" })
        }
        let selected = try await store.preflight(node: node)
        let unknown = ManagedToolchain.Selection(node: selected.node, nodeExecutable: selected.nodeExecutable,
            manager: try #require(Pin(tool: .pnpm, version: "13.0.0")), managerEntry: selected.managerEntry, bundledNpm: false)
        #expect(throws: Attention.self) { try ManagedToolchain.dependencyInstallCommand(for: unknown) }
        let command = try ManagedToolchain.dependencyInstallCommand(for: selected)
        await fixture.overrideVersion(for: selected.managerEntry.path, to: "11.0.3")
        await #expect(throws: ManagedStoreError.stale) {
            try await store.prepareDependencyInstall(command, registeredFolder: folder, target: target)
        }
        #expect(await fixture.cliCalls.dropFirst(setupCalls).allSatisfy { $0.first != "install" })
    }

    @Test func inventoryPathsAndEffectiveVersionsFailClosed() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        try await store.installAfterApproval(.init(pin: node, node: node))
        try await store.installAfterApproval(.init(pin: npm, node: node))
        let bundled = try await store.preflight(node: node)
        let standalone = try await store.preflight(node: node, manager: .exact(npm))
        // A different exact prefix in the same provider root is not a legitimate result.
        await fixture.overridePath(for: npm, to: bundled.managerEntry.path)
        await #expect(throws: Attention.self) { try await store.preflight(node: node, manager: .exact(npm)) }
        await fixture.overridePath(for: npm, to: "relative/npm")
        await #expect(throws: Attention.self) { try await store.preflight(node: node, manager: .exact(npm)) }
        await fixture.overridePath(for: npm, to: nil)
        await fixture.overrideVersion(for: standalone.managerEntry.path, to: "11.9.1")
        do {
            _ = try await store.preflight(node: node, manager: .exact(npm))
            Issue.record("Inventory and a contained path do not establish effective version")
        } catch Attention.probeFailed { }
        let outside = fixture.base.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: bundled.nodeExecutable, to: outside)
        try FileManager.default.createSymbolicLink(at: bundled.nodeExecutable, withDestinationURL: outside)
        _ = try await store.refreshInstalledVersions()
        #expect(await store.snapshot().nodes.isEmpty)
        await #expect(throws: Attention.self) { try await store.preflight(node: node) }
    }

    @Test func uncertainInstallRequiresActualReinspectionAndDoesNotReinstallExistingVersion() async throws {
        let fixture = try ManagedToolchainFixture()
        defer { fixture.remove() }
        let store = fixture.store()
        await fixture.interruptNextInstall()
        do {
            try await store.installAfterApproval(.init(pin: node, node: node))
            Issue.record("Unconfirmed cleanup must not mark this install ready")
        } catch Attention.cleanupUnconfirmed { }
        #expect(await store.snapshot().nodes.isEmpty)
        #expect(await fixture.cliCalls.last == ["install", "core:node@24.2.0"])
        // Simulate Step 2.3 having established that the previous operation has stopped.
        let reopened = fixture.store()
        #expect(await reopened.snapshot().nodes.isEmpty)
        _ = try await reopened.preflight(node: node)
        #expect(await reopened.snapshot().nodes == [node])
        try await reopened.installAfterApproval(.init(pin: node, node: node))
        #expect(await fixture.cliCalls.filter { $0[0] == "install" }.count == 1)
    }
}
