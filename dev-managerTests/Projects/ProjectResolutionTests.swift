import Foundation
import Testing
@testable import dev_manager

struct ProjectResolutionTests {
    private typealias Pin = ManagedToolchain.Pin
    private typealias Snapshot = ManagedToolchain.Snapshot
    private let node = Pin(tool: .node, version: "24.2.0")!
    private let npm = Pin(tool: .npm, version: "11.5.0")!
    private let pnpm = Pin(tool: .pnpm, version: "12.8.0")!

    @Test func scriptsAndSelectorsAlwaysRemainDataAndFilesAreUnchanged() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let manifest = #"{"scripts":{"dev":"touch EXECUTED","build:app":"touch EXECUTED","--help":"touch EXECUTED","unsafe;name":"touch EXECUTED","empty":""}}"#
        try fixture.write(manifest, "package.json")
        let verified = Snapshot(nodes: [node], selections: [pair(node, npm, bundled: true)])
        let result = resolve(fixture, verified)
        #expect(result.status == .ready)
        #expect(result.suggestedScript == "dev")
        #expect(result.scripts == ["build:app", "dev"])
        #expect(result.command(for: "build:app") == ["npm", "run-script", "--", "build:app"])
        #expect(result.command(for: "--help") == nil)
        #expect(result.diagnostics.contains { $0.level == .warning && $0.message.contains("scripts") })
        try fixture.write("$(touch EXECUTED)", ".node-version")
        let attention = resolve(fixture, verified)
        #expect(attention.status == .attention)
        #expect(attention.diagnostics.contains { $0.message.contains("Unsupported version syntax") })
        #expect(attention.suggestedScript == nil)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: fixture.root.path)) == ["package.json", ".node-version"])
        #expect(try String(contentsOf: fixture.url("package.json"), encoding: .utf8) == manifest)
        #expect(try String(contentsOf: fixture.url(".node-version"), encoding: .utf8) == "$(touch EXECUTED)")
    }

    @Test func exactPinOutsideCandidatesIsProposedButNeverUsesBundledNpmAsStandalone() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"packageManager":"npm@11.5.0","scripts":{"start":"anything"}}"#, "package.json")
        try fixture.write("24.2.0\n", ".nvmrc")
        let otherNode = Pin(tool: .node, version: "24.4.0")!
        let unresolved = resolve(fixture, .init(nodes: [node, otherNode], selections: [pair(node, npm, bundled: true), pair(otherNode, npm)]))
        #expect(unresolved.node == node)
        #expect(unresolved.manager == .exact(npm))
        #expect(unresolved.status == .needsVerification)
        #expect(unresolved.deferred.isEmpty)
        #expect(unresolved.suggestedScript == nil)
        #expect(unresolved.command(for: "start") == ["npm", "run-script", "--", "start"])
        #expect(unresolved.command(for: "dev") == nil)
        #expect(unresolved.nodeRequirement?.sources.first?.source.hasSuffix(".nvmrc") == true)
        #expect(resolve(fixture, .init(nodes: [node], selections: [pair(node, npm)])).status == .ready)
        #expect(resolve(fixture, .init(selections: [pair(node, npm)])).status == .needsVerification)
        try fixture.write("999.87.6", ".nvmrc")
        let unknown = resolve(fixture, .init(candidates: [.node: [otherNode]]))
        #expect(unknown.node?.version == "999.87.6")
        #expect(unknown.status == .needsVerification)
    }

    @Test func highestCompatibleVerifiedThenCacheThenExplicitDiscovery() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"engines":{"node":"^24.2.0 || ~26.1.2", "pnpm":">=11.8 <13"}}"#, "package.json")
        try fixture.write("presence only", "pnpm-lock.yaml")
        let high = Pin(tool: .node, version: "24.11.0")!
        let cached = Pin(tool: .node, version: "26.1.9")!
        let wrong = Pin(tool: .node, version: "26.2.0")!
        let installed = resolve(fixture, .init(nodes: [node, high, wrong], selections: [pair(high, pnpm)],
                                               candidates: [.node: [cached, wrong]]))
        #expect(installed.node == high)
        #expect(installed.manager == .exact(pnpm))
        #expect(installed.status == .ready)
        let proposal = resolve(fixture, .init(candidates: [.node: [cached, wrong], .pnpm: [pnpm]]))
        #expect(proposal.node == cached)
        #expect(proposal.manager == .exact(pnpm))
        #expect(proposal.status == .needsVerification)
        let deferred = resolve(fixture, .init())
        #expect(deferred.status == .deferredDiscovery)
        #expect(deferred.deferred.map(\.tool) == [.node, .pnpm])
        #expect(deferred.deferred.first?.matches(cached) == true)
        #expect(deferred.deferred.first?.matches(wrong) == false)
        #expect(deferred.diagnostics.contains { $0.message.contains("Set up requirements") })
    }

    @Test func defaultsRetainUsablePairingAndDoNotGuessBundledVersion() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{}", "package.json")
        let newer = Pin(tool: .node, version: "30.0.0")!
        let pairings = [pair(node, npm, bundled: true), pair(newer, npm, bundled: true)]
        let result = ProjectResolution.resolve(ProjectMetadataReader.inspect(fixture.root),
                                               using: .init(nodes: [node, newer], selections: pairings), retainingDefaultNode: node)
        #expect(result.node == node)
        #expect(result.bundledNpmVersion == npm)
        #expect(result.nodeRequirement?.origin == .policy)
        #expect(result.managerRequirement?.origin == .policy)
        #expect(resolve(fixture, .init(nodes: [node], selections: [pairings[0]], candidates: [.node: [newer]])).node == node)
        let unknown = resolve(fixture, .init(nodes: [node], candidates: [.npm: [npm]]))
        #expect(unknown.manager == .bundledNpm)
        #expect(unknown.bundledNpmVersion == nil)
        #expect(unknown.status == .needsVerification)
        try fixture.write(#"{"engines":{"npm":">=12"}}"#, "package.json")
        try fixture.write(node.version, ".node-version")
        let incompatible = resolve(fixture, .init(nodes: [node], selections: [pairings[0]]))
        #expect(incompatible.status == .attention)
        #expect(incompatible.bundledNpmVersion == npm)
        #expect(incompatible.diagnostics.contains { $0.message.contains("does not satisfy") })
        try FileManager.default.removeItem(at: fixture.url(".node-version"))
        let deferred = resolve(fixture, .init(nodes: [node], selections: [pairings[0]]))
        #expect(deferred.status == .deferredDiscovery)
        #expect(deferred.deferred.first?.matches(node) == false)
        #expect(deferred.deferred.first?.matches(newer) == true)
    }

    @Test func pnpmWorkspaceWithoutLockfileIdentifiesManagerOnlyForRootAndMembers() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let manifest = #"{"scripts":{"dev":"anything"}}"#
        try fixture.write(manifest, "package.json")
        try fixture.write("packages: ['packages/*']", "pnpm-workspace.yaml")
        try fixture.write(manifest, "packages/app/package.json")
        try fixture.write(manifest, "other/package.json")

        for folder in [fixture.root, fixture.url("packages/app")] {
            let metadata = ProjectMetadataReader.inspect(folder)
            let result = ProjectResolution.resolve(metadata, using: .init(), policy: .installedOnly)
            #expect(result.command(for: "dev") == ["pnpm", "run", "--", "dev"])
            #expect(result.managerRequirement?.sources.first?.source.hasSuffix("/pnpm-workspace.yaml") == true)
            let inputs = try ProjectMetadataReader.dependencyInputs(metadata, tool: .pnpm)
            #expect(inputs.lockfile == nil)
        }
        let other = ProjectMetadataReader.inspect(fixture.url("other"))
        #expect(ProjectResolution.resolve(other, using: .init()).manager == .bundledNpm)

        try fixture.write("{}", "package-lock.json")
        #expect(resolve(fixture, .init()).status == .attention)
        try fixture.write(#"{"packageManager":"npm@11.5.0"}"#, "package.json")
        #expect(resolve(fixture, .init()).manager == .exact(npm))
    }

    @Test func nodeAndManagerConstraintsAccountForWorkspaceAndPackageWithProvenance() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"workspaces":["packages/*"],"engines":{"node":"^24.1.0","pnpm":"12.x"},"packageManager":"pnpm@12.8.0"}"#, "package.json")
        try fixture.write("24", ".node-version")
        try fixture.write(#"{"engines":{"node":">=24.2.0 <25"},"scripts":{"dev":"anything"}}"#, "packages/app/package.json")
        try fixture.write("24.2.0", "packages/app/.nvmrc")
        let member = fixture.url("packages/app")
        let good = ProjectResolution.resolve(ProjectMetadataReader.inspect(member), using: .init(nodes: [node], selections: [pair(node, pnpm)]))
        #expect(good.status == .ready)
        #expect(good.registeredFolder == member)
        #expect(good.nodeRequirement?.sources.count == 3)
        #expect(good.checkedInheritedSelectors.map(\.value) == ["24"])
        #expect(good.nodeRequirement?.sources.first?.source.hasSuffix("packages/app/.nvmrc") == true)
        #expect(good.managerRequirement?.sources.first?.source.hasSuffix("package.json (packageManager)") == true)
        #expect(good.workspace != nil)
        #expect(good.command(for: "dev") == ["pnpm", "run", "--", "dev"])

        try fixture.write("26.0.0", "packages/app/.node-version")
        let selectors = ProjectResolution.resolve(ProjectMetadataReader.inspect(member), using: .init())
        #expect(selectors.status == .attention)
        #expect(selectors.diagnostics.contains { $0.message.contains("Competing Node selectors") })
        try FileManager.default.removeItem(at: fixture.url("packages/app/.node-version"))
        try fixture.write(#"{"engines":{"node":">=25"}}"#, "packages/app/package.json")
        let engines = ProjectResolution.resolve(ProjectMetadataReader.inspect(member), using: .init())
        #expect(engines.status == .attention)
        #expect(engines.diagnostics.contains { $0.message.contains("No compatible supported node") })
        try fixture.write(#"{"packageManager":"pnpm@12.7.0"}"#, "packages/app/package.json")
        let managerConflict = ProjectResolution.resolve(ProjectMetadataReader.inspect(member), using: .init())
        #expect(managerConflict.status == .attention)
        #expect(managerConflict.diagnostics.contains { $0.message.contains("Conflicting packageManager") })
    }

    @Test func nearestNodeSelectorTakesPrecedenceWithoutIgnoringConflicts() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"workspaces":["app"]}"#, "package.json")
        try fixture.write("24.2.0", ".node-version")
        try fixture.write("{}", "app/package.json")
        try fixture.write("24.x", "app/.nvmrc")
        let folder = fixture.url("app")
        let higher = Pin(tool: .node, version: "24.10.0")!
        let first = ProjectResolution.resolve(ProjectMetadataReader.inspect(folder), using: .init(nodes: [node, higher]))
        #expect(first.node == higher)
        try fixture.write("26.0.0", "app/.nvmrc")
        let conflict = ProjectResolution.resolve(ProjectMetadataReader.inspect(folder), using: .init(nodes: [node, higher]))
        #expect(conflict.status == .attention)
        #expect(conflict.diagnostics.contains { $0.message.contains("24.2.0") && $0.message.contains("26.0.0") })
    }

    @Test func authoritativeManagerWarnsOnConflictingMarkersAndAmbiguityBlocksOtherwise() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{}", "package.json")
        try fixture.write("not parsed", "package-lock.json")
        try fixture.write("not parsed", "pnpm-lock.yaml")
        #expect(resolve(fixture, .init()).status == .attention)
        try fixture.write(#"{"packageManager":"pnpm@12.8.0"}"#, "package.json")
        try fixture.write("not parsed", "bun.lockb")
        let authoritative = resolve(fixture, .init(nodes: [node], selections: [pair(node, pnpm)]))
        #expect(authoritative.status == .ready)
        #expect(authoritative.manager == .exact(pnpm))
        #expect(authoritative.diagnostics.contains { $0.level == .warning && $0.message.contains("bun.lockb") && $0.message.contains("package-lock.json") })
    }

    @Test(arguments: ["yarn@4.1.0", "bun@1.3.0", "pnpm@10.0.0", "npm@https://example.invalid", "pnpm@latest"])
    func unsupportedManagerDeclarationsDoNotFallBack(selector: String) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{\"packageManager\":\"\(selector)\"}", "package.json")
        try fixture.write("", "package-lock.json")
        let result = resolve(fixture, .init())
        #expect(result.status == .attention)
        #expect(result.manager == nil)
        #expect(result.diagnostics.contains { $0.message.contains(selector) })
    }

    @Test(arguments: ["yarn.lock", "bun.lock", "bun.lockb", ".yarnrc.yml", "bunfig.toml"])
    func unsupportedManagerEvidenceDoesNotDefaultToNpm(marker: String) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{}", "package.json")
        try fixture.write("", marker)
        let result = resolve(fixture, .init())
        #expect(result.status == .attention)
        #expect(result.manager == nil)
        #expect(result.diagnostics.contains { $0.message.contains(marker) })
    }

    @Test func menusUseOnlySortedCompatibleInstalledInventoryWithoutClaimingReady() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"engines":{"node":"24.x","pnpm":"12.x"}}"#, "package.json")
        try fixture.write("", "pnpm-lock.yaml")
        let metadata = ProjectMetadataReader.inspect(fixture.root)
        let highNode = Pin(tool: .node, version: "24.11.0")!
        let remote = Pin(tool: .node, version: "24.99.0")!
        let remoteManager = Pin(tool: .pnpm, version: "12.99.0")!
        let wrongNode = Pin(tool: .node, version: "25.0.0")!
        let olderManager = Pin(tool: .pnpm, version: "12.2.0")!
        let unsupportedManager = Pin(tool: .pnpm, version: "13.0.0")!
        let candidates: [ManagedToolchain.Tool: [Pin]] = [.node: [remote], .pnpm: [remoteManager]]
        let none = ProjectResolution.resolve(metadata, using: .init(candidates: candidates), policy: .installedOnly)
        #expect(none.nodeVersionChoice == .flexible(installed: [], deferred: .latestCompatible))
        #expect(none.managerVersionChoice == .flexible(installed: [], deferred: .latestCompatible))
        #expect(none.status == .deferredDiscovery)
        #expect(none.node == nil && none.manager == nil)
        let one = ProjectResolution.resolve(metadata, using: .init(installed: [node, pnpm]), policy: .installedOnly)
        #expect(one.nodeVersionChoice == .flexible(installed: [node], deferred: .latestCompatible))
        #expect(one.node == node && one.manager == .exact(pnpm))
        #expect(one.status == .needsVerification)
        let several = ProjectResolution.resolve(metadata, using: .init(nodes: [node], selections: [pair(node, pnpm)],
            candidates: candidates, installed: [highNode, wrongNode, olderManager, unsupportedManager]), policy: .installedOnly)
        #expect(several.nodeVersionChoice == .flexible(installed: [highNode, node], deferred: .latestCompatible))
        #expect(several.managerVersionChoice == .flexible(installed: [pnpm, olderManager], deferred: .latestCompatible))
        #expect(several.node == highNode && several.manager == .exact(pnpm))
        #expect(several.status == .needsVerification)
    }

    @Test func exactChoicesSurviveNewerInstallsAndCanBeReviewedWithoutSubstitution() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{}", "package.json")
        try fixture.write("", "pnpm-lock.yaml")
        let newer = Pin(tool: .node, version: "25.0.0")!
        let newerManager = Pin(tool: .pnpm, version: "12.10.0")!
        let facts = Snapshot(nodes: [node, newer], selections: [pair(node, pnpm), pair(newer, newerManager)])
        let saved = try GuidedVersions(node: node, pnpm: pnpm)
        let metadata = ProjectMetadataReader.inspect(fixture.root)
        let retained = ProjectResolution.resolve(metadata, using: facts, preferences: saved)
        #expect(retained.node == node && retained.manager == .exact(pnpm) && retained.status == .ready)
        let deferred = ProjectResolution.resolve(metadata, using: facts, preferences: try GuidedVersions())
        #expect(deferred.status == .deferredDiscovery)
        #expect(deferred.deferred.map(\.tool) == [.node, .pnpm])
        let missing = ProjectResolution.resolve(metadata, using: .init(candidates: [.node: [newer], .pnpm: [newerManager]],
                                                                        installed: [newer, newerManager]), preferences: saved)
        #expect(missing.node == node && missing.manager == .exact(pnpm) && missing.status == .needsVerification)

        // Intersection of bounded stable ranges can itself be a repository pin.
        try fixture.write(#"{"engines":{"node":">=25.0.0 <=25.0.0","pnpm":">=12.10.0 <=12.10.0"}}"#, "package.json")
        let changed = ProjectMetadataReader.inspect(fixture.root)
        let stale = ProjectResolution.resolve(changed, using: facts, preferences: saved)
        #expect(stale.nodeVersionChoice == .fixed(newer) && stale.managerVersionChoice == .fixed(newerManager))
        #expect(stale.node == newer && stale.manager == .exact(newerManager) && stale.status == .attention)
        #expect(stale.diagnostics.contains { $0.message.contains(node.name) && $0.message.contains("Project Settings") })
        #expect(ProjectResolution.resolve(changed, using: facts, policy: .installedOnly).status == .ready)

        try fixture.write(#"{"packageManager":"npm@11.5.0"}"#, "package.json")
        let family = ProjectResolution.resolve(ProjectMetadataReader.inspect(fixture.root), using: facts, preferences: saved)
        #expect(family.manager == .exact(npm) && family.managerVersionChoice == .fixed(npm))
        #expect(family.status == .attention && family.diagnostics.contains { $0.message.contains(pnpm.name) })
    }

    @Test func bundledNpmHasNoChoiceAndKnownIncompatibleNodesAreExcluded() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"engines":{"npm":"^11.5.0"}}"#, "package.json")
        let unknown = Pin(tool: .node, version: "25.0.0")!
        let oldNpm = Pin(tool: .npm, version: "10.0.0")!
        let facts = Snapshot(nodes: [node], selections: [pair(node, oldNpm, bundled: true)], installed: [unknown])
        let metadata = ProjectMetadataReader.inspect(fixture.root)
        let result = ProjectResolution.resolve(metadata, using: facts, policy: .installedOnly)
        #expect(result.nodeVersionChoice == .flexible(installed: [], deferred: .latestLTS))
        #expect(result.managerVersionChoice == .bundledNpm && result.manager == .bundledNpm)
        #expect(result.status == .deferredDiscovery && result.bundledNpmVersion == nil)
        let stale = ProjectResolution.resolve(metadata, using: facts, preferences: try GuidedVersions(node: node))
        #expect(stale.status == .attention)
        #expect(stale.diagnostics.contains { $0.message.contains("bundled npm") })
    }

    @Test func semverEdgeCasesNotRelaxed() {
        for invalid in ["v24.0.0", "24.0.0-rc.0", "24.0.0+meta", "24.0.0 - 26.0.0", ">= 24", "24 ||", "x.2", "024", "lts/*", "^24.x"] {
            #expect(ProjectVersionRange(invalid) == nil)
        }
        let zero = Pin(tool: .node, version: "0.2.5")!
        #expect(ProjectVersionRange("^0.2.3")?.matches(zero) == true)
        #expect(ProjectVersionRange("^0.2.3")?.matches(Pin(tool: .node, version: "0.3.0")!) == false)
        #expect(ProjectVersionRange(">24")?.matches(node) == false)
        #expect(ProjectVersionRange("<=24")?.matches(node) == true)
        #expect(ProjectVersionRange(">24.2.0 <24.2.1")?.isEmpty == true)
    }

    private func resolve(_ fixture: MetadataFixture, _ facts: Snapshot) -> ProjectResolution {
        ProjectResolution.resolve(ProjectMetadataReader.inspect(fixture.root), using: facts)
    }

    private func pair(_ node: Pin, _ manager: Pin, bundled: Bool = false) -> ManagedToolchain.Selection {
        .init(node: node, nodeExecutable: URL(fileURLWithPath: "/fixture/node"), manager: manager,
              managerEntry: URL(fileURLWithPath: "/fixture/manager"), bundledNpm: bundled)
    }
}
