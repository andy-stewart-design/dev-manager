import Darwin
import Foundation
import Testing
@testable import dev_manager

@Suite(.timeLimit(.minutes(1)))
struct ManagedToolchainTests {
    private typealias Tool = ManagedToolchain.Tool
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
        let directory = try Self.temporaryFolder()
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
        let fixture = try Fixture()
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
        let fixture = try Fixture()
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
        let fixture = try Fixture()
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
        let directory = try Self.temporaryFolder()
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
        let fixture = try Fixture()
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
        let fixture = try Fixture()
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
            let preflight = await fixture.calls.dropFirst(before).dropLast()
            #expect(preflight.allSatisfy { $0.folder.path == fixture.base.appendingPathComponent("private store/context").path })
            #expect(preflight.allSatisfy { $0.environment["MISE_OFFLINE"] == "1" })
            #expect(Array(call.arguments.suffix(3)) == [pin == npm ? "run-script" : "run", "--", "dev:fixture"])
            #expect(call.environment["PATH"]?.hasSuffix("/bin:/usr/bin:/bin") == true)
            #expect(call.environment["npm_config_script_shell"]?.hasSuffix("/script-shell") == true)
            if pin == npm {
                #expect(call.executable == selection.nodeExecutable)
                #expect(call.arguments.first == selection.managerEntry.path)
                let user = try #require(call.environment["npm_config_userconfig"])
                let global = try #require(call.environment["npm_config_globalconfig"])
                #expect(user != global)
                let probe = try #require(await fixture.calls.last {
                    $0.folder.path != project.path && $0.arguments.first == selection.managerEntry.path && $0.arguments.last == "--version"
                })
                #expect(probe.environment["npm_config_userconfig"] == user)
                #expect(probe.environment["npm_config_globalconfig"] == global)
                for path in [user, global] {
                    #expect(URL(fileURLWithPath: path).deletingLastPathComponent().path == probe.folder.path)
                    #expect(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
                }
            } else {
                #expect(call.executable == selection.managerEntry)
                if pin == pnpm11 {
                    #expect(call.arguments == ["--pm-on-fail=ignore", "--config.config-dependencies=false", "run", "--", "dev:fixture"])
                    #expect(call.environment["pnpm_config_offline"] == "true")
                } else {
                    let shell = try #require(call.environment["pnpm_config_script_shell"])
                    let launch = URL(fileURLWithPath: shell).deletingLastPathComponent()
                    #expect(call.environment["pnpm_config_cache_dir"] == launch.appendingPathComponent("cache").path)
                    #expect(call.arguments == ["--pm-on-fail=ignore", "--runtime-on-fail=ignore", "--ignore-pnpmfile", "--offline",
                                               "--config.verify-deps-before-run=false", "--config.shell-emulator=false",
                                               "--store-dir=" + launch.appendingPathComponent("store").path, "run", "--", "dev:fixture"])
                }
                #expect(call.environment["pnpm_config_pm_on_fail"] == "ignore")
                #expect(call.environment["pnpm_config_runtime_on_fail"] == "ignore")
                #expect(call.environment["pnpm_config_ignore_pnpmfile"] == "true")
                #expect(call.environment["pnpm_config_runtime"] == "false")
                #expect(call.environment["pnpm_config_verify_deps_before_run"] == "false")
                #expect(call.environment["pnpm_config_shell_emulator"] == "false")
                #expect(call.environment["pnpm_config_script_shell"] == call.environment["npm_config_script_shell"])
            }
        }
        let calls = await fixture.calls.count
        let unknown = Pin(tool: .pnpm, version: "13.0.0")!
        await #expect(throws: Attention.self) { try await reopened.preflight(node: node, manager: .exact(unknown)) }
        await #expect(throws: Attention.self) { try await reopened.installAfterApproval(.init(pin: unknown, node: node)) }
        #expect(await fixture.calls.count == calls)

        let last = try #require(await fixture.calls.last)
        let user = try #require(last.environment["npm_config_userconfig"])
        let global = try #require(last.environment["npm_config_globalconfig"])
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
        let fixture = try Fixture()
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
            for locked in [true, false] {
                let command = try ManagedToolchain.dependencyInstallCommand(for: selection, locked: locked)
                let count = await fixture.calls.count
                let install = try await store.prepareDependencyInstall(command, registeredFolder: folder, target: target)
                defer { try? install.prepared.removeLaunchDirectory() }
                let invocation = install.prepared.invocation
                let env = invocation.environment
                #expect(invocation.arguments == command.arguments)
                #expect(invocation.executable == command.executable)
                #expect(invocation.folder == folder)
                #expect(env["npm_config_offline"] == "false")
                let bin = try #require(install.prepared.launchDirectory).appendingPathComponent("bin/node")
                #expect(try FileManager.default.destinationOfSymbolicLink(atPath: bin.path) == selection.nodeExecutable.path)
                if selection.manager.tool == .npm {
                    #expect(command.arguments == [selection.managerEntry.path, locked ? "ci" : "install"])
                    #expect(command.executable == selection.nodeExecutable)
                } else {
                    let expected = ["install", "--pm-on-fail=ignore", "--no-runtime", "--ignore-pnpmfile",
                                    locked ? "--frozen-lockfile" : "--no-frozen-lockfile"]
                    #expect(command.arguments == expected + (selection.manager.version.hasPrefix("11.") ? ["--config.config-dependencies=false"] : []))
                    #expect(command.executable == selection.managerEntry)
                    #expect(env["pnpm_config_offline"] == "false")
                    #expect(env["pnpm_config_runtime_on_fail"] == "ignore")
                    #expect(env["pnpm_config_pm_on_fail"] == "ignore")
                    #expect(env["pnpm_config_script_shell"] == env["npm_config_script_shell"])
                }
                let probes = await fixture.calls.dropFirst(count)
                #expect(probes.allSatisfy { $0.folder != folder })
                let wrappedProbe = try #require(probes.first { $0.environment["npm_config_script_shell"] != nil })
                #expect(wrappedProbe.arguments.last == "--version")
                #expect(wrappedProbe.environment["npm_config_offline"] == "true")
                #expect(probes.allSatisfy { $0.environment["MISE_OFFLINE"] == "1" })
            }
        }
        let selected = try await store.preflight(node: node)
        let unknown = ManagedToolchain.Selection(node: selected.node, nodeExecutable: selected.nodeExecutable,
            manager: try #require(Pin(tool: .pnpm, version: "13.0.0")), managerEntry: selected.managerEntry, bundledNpm: false)
        #expect(throws: Attention.self) { try ManagedToolchain.dependencyInstallCommand(for: unknown, locked: false) }
        let command = try ManagedToolchain.dependencyInstallCommand(for: selected, locked: true)
        await fixture.overrideVersion(for: selected.managerEntry.path, to: "11.0.3")
        await #expect(throws: ManagedStoreError.stale) {
            try await store.prepareDependencyInstall(command, registeredFolder: folder, target: target)
        }
        #expect(await fixture.cliCalls.dropFirst(setupCalls).allSatisfy { $0.first != "install" })
    }

    @Test func inventoryPathsAndEffectiveVersionsFailClosed() async throws {
        let fixture = try Fixture()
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
        let fixture = try Fixture()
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

    private nonisolated static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let physical = try #require(realpath(folder.path, nil))
        defer { free(physical) }
        return URL(fileURLWithPath: String(cString: physical), isDirectory: true)
    }

    actor Fixture {
        nonisolated let base: URL
        private let mise: URL
        private var data: URL?
        private var installed: [String: URL] = [:]
        private var overrides: [String: String] = [:]
        private var versions: [String: String] = [:]
        private var latest = "24.2.0"
        private var remoteWorks = true

        private var interrupt = false
        private var interruptLookup = false
        private var beforeInventory: (@Sendable () async -> Void)?
        private var failedInventory: ManagedToolchain.Tool?
        private(set) var calls: [StructuredInvocation] = []
        var cliCalls: [[String]] { calls.filter { $0.executable == mise }.map { Array($0.arguments.dropFirst(2)) } }

        init() throws {
            base = try ManagedToolchainTests.temporaryFolder()
            mise = base.appendingPathComponent("fake-mise")
        }

        nonisolated func remove() { try? FileManager.default.removeItem(at: base) }
        nonisolated func store(boot: @escaping @Sendable () throws -> UUID = { try PrivateMiseProvisioning.bootSession() },
                               beforeInstall: @escaping @Sendable (String) async -> ProvisioningProcessResult? = { _ in nil }) -> ManagedToolchain {
            ManagedToolchain(root: base.appendingPathComponent("private store"), verifiedProvider: { self.mise },
                             run: { invocation, _ in
                                 if invocation.arguments.dropFirst(2).first == "install",
                                    let result = await beforeInstall(invocation.arguments[3]) {
                                     await self.record(invocation)
                                     return result
                                 }
                                 return await self.respond(invocation)
                             }, boot: boot)
        }
        private func record(_ call: StructuredInvocation) { calls.append(call) }

        func setLatest(_ output: String) { latest = output }
        func overridePrefix(for pin: Pin, to prefix: URL) { installed[backend(pin.tool) + "@" + pin.version] = prefix }
        func remoteUnavailable() { remoteWorks = false }
        func interruptNextInstall() { interrupt = true }
        func interruptNextLookup() { interruptLookup = true }
        func addInstalled(_ pin: Pin) throws { try create(backend(pin.tool) + "@" + pin.version) }
        func removeInstalled(_ pin: Pin) throws {
            if let prefix = installed.removeValue(forKey: backend(pin.tool) + "@" + pin.version) {
                try FileManager.default.removeItem(at: prefix)
            }
        }
        func overridePath(for pin: Pin, to path: String?) { overrides[backend(pin.tool) + "@" + pin.version] = path }
        func pauseNextInventory(_ pause: @escaping @Sendable () async -> Void) { beforeInventory = pause }
        func failInventory(for tool: ManagedToolchain.Tool) { failedInventory = tool }
        func overrideInstalledVersion(_ pin: Pin, entry: String, to version: String) throws {
            let prefix = try #require(installed[backend(pin.tool) + "@" + pin.version])
            versions[prefix.appendingPathComponent(entry).path] = version
        }
        func overrideVersion(for path: String, to version: String) { versions[path] = version }

        private func backend(_ tool: Tool) -> String {
            switch tool {
            case .node: "core:node"
            case .npm: "aqua:npm/cli"
            case .pnpm: "aqua:pnpm/pnpm"
            }
        }

        private func create(_ request: String) throws {
            let parent = try #require(data)
            let prefix = parent.appendingPathComponent("arbitrary-layout", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
            installed[request] = prefix
            let version = String(request.split(separator: "@")[1])
            let entries = if request.hasPrefix("core:node@") { ["node": "v" + version, "npm": "11.0.2"] }
                else if request.hasPrefix("aqua:npm/cli@") { ["npm": version] } else { ["pnpm": version] }
            for (name, output) in entries {
                let path = prefix.appendingPathComponent(name == "npm" ? "npm-cli.js" : name)
                try Data("inert".utf8).write(to: path)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
                versions[path.path] = output
                if name == "npm" {
                    try FileManager.default.createSymbolicLink(atPath: prefix.appendingPathComponent(name).path,
                                                               withDestinationPath: "npm-cli.js")
                }
            }
        }

        private func respond(_ call: StructuredInvocation) async -> ProvisioningProcessResult {
            calls.append(call)
            if call.executable != mise {
                if call.arguments.last == "--version" {
                    let path = call.arguments.first?.hasSuffix("/npm-cli.js") == true ? call.arguments[0] : call.executable.path
                    return result(versions[path])
                }
                return result("workload")
            }
            #expect(Array(call.arguments.prefix(2)) == ["--no-config", "--no-hooks"])
            let args = Array(call.arguments.dropFirst(2))
            #expect(call.folder.path == base.appendingPathComponent("private store/context").path)
            #expect(call.environment["PATH"] == "/usr/bin:/bin")
            #expect(call.environment["MISE_OFFLINE"] == (["install", "ls-remote", "latest"].contains(args[0]) ? "0" : "1"))
            #expect(call.environment["MISE_AUTO_INSTALL"] == "0")
            #expect(call.environment["MISE_NODE_VERIFY"] == "1")
            for key in ["HOME", "MISE_DATA_DIR", "MISE_CONFIG_DIR", "MISE_CACHE_DIR", "MISE_STATE_DIR"] {
                #expect(call.environment[key] == call.folder.appendingPathComponent(key).path)
            }
            for key in ["MISE_REGISTRY", "MISE_NODE_MIRROR_URL", "ZDOTDIR", "NODE_OPTIONS", "MISE_TRUSTED_CONFIG_PATHS"] {
                #expect(call.environment[key] == nil)
            }
            data = call.environment["MISE_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            switch args[0] {
            case "latest":
                if args == ["latest", "aqua:pnpm/pnpm@12"] {
                    return result(remoteWorks ? "12.1.0" : nil)
                }
                #expect(args == ["latest", "core:node@lts"] || args == ["latest", "core:node@24"])
                return result(remoteWorks ? latest : nil)

            case "ls":
                if let failedInventory, args[3] == backend(failedInventory) { return result(nil) }
                if let pause = beforeInventory {
                    beforeInventory = nil
                    await pause()
                }
                let rows: [[String: Any]] = installed.filter { $0.key.hasPrefix(args[3] + "@") }.map {
                    ["version": String($0.key.split(separator: "@")[1]), "installed": true, "install_path": $0.value.path]
                }
                return result((try? JSONSerialization.data(withJSONObject: rows)).flatMap { String(data: $0, encoding: .utf8) })
            case "install":
                do { try create(args[1]) } catch { Issue.record(error); return result(nil) }
                if interrupt {
                    interrupt = false
                    return .init(succeeded: false, stdout: "", stderr: "interrupted", terminationStatus: -1,
                                 timedOut: false, cancelled: true, cleanupUnconfirmed: true)
                }
                return result("")
            case "which":
                if interruptLookup {
                    interruptLookup = false
                    return .init(succeeded: false, stdout: "", stderr: "interrupted", terminationStatus: -1,
                                 timedOut: false, cancelled: true, cleanupUnconfirmed: true)
                }
                return result(overrides[args[2]] ?? installed[args[2]]?.appendingPathComponent(args[3]).path)
            default:
                Issue.record("Unexpected provider operation: \(args)")
                return result(nil)
            }
        }

        private func result(_ stdout: String?) -> ProvisioningProcessResult {
            .init(succeeded: stdout != nil, stdout: stdout.map { $0 + "\n" } ?? "", stderr: "",
                  terminationStatus: stdout == nil ? 1 : 0, timedOut: false)
        }
    }
}
