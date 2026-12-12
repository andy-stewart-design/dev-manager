import Darwin
import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DependencyInstallTests {
    @Test(arguments: [ManagedToolchain.Tool.npm, .pnpm], [false, true])
    func approvedCommandIsExactlyWhatLaunches(tool: ManagedToolchain.Tool, locked: Bool) async throws {
        let fixture = try Fixture(tool: tool, workspace: locked)
        defer { fixture.remove() }
        if locked { try fixture.writeLock() }
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect(fixture.launches.isEmpty)
        #expect(review.command.selection == fixture.selection)
        #expect(review.folder == fixture.project.folderURL)
        let effectRoot = try fixture.physicalPath(fixture.effectRoot)
        let lockfile = locked ? try fixture.physicalPath(fixture.lock) : nil
        #expect(review.effectRoot == effectRoot)
        #expect(review.affectsWorkspace == locked)
        #expect(review.lockfile == lockfile)
        #expect(review.lifecycleWarning.contains("lifecycle scripts"))
        let expected: [String] = tool == .npm
            ? [fixture.selection.managerEntry.path, locked ? "ci" : "install"]
            : ["install", "--pm-on-fail=ignore", "--no-runtime", "--ignore-pnpmfile",
               locked ? "--frozen-lockfile" : "--no-frozen-lockfile", "--config.config-dependencies=false"]
        #expect(review.command.arguments == expected)
        let outcome = try await install.execute(approved: review) { id, scope in
            #expect(id == fixture.project.id && scope == review.scope)
        }
        #expect(outcome.process.succeeded)
        let cwd = try fixture.physicalPath(fixture.folder)
        #expect(outcome.process.stdout == ([review.command.executable.path, cwd] + expected).joined(separator: "\n") + "\n")
        #expect(fixture.launches.count == 1)
        #expect(outcome.succeeded && !outcome.inputsChanged)
        #expect(fixture.wrappers.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: review) { _, _ in } }
        #expect(fixture.launches.count == 1)
    }

    @Test(arguments: [false, true], ["", "packages: []\n"])
    func pnpmBuildPolicyKeepsLockedReviewRootOnly(usePnpm12: Bool, packages: String) async throws {
        let fixture = try Fixture(tool: .pnpm, pnpmVersion: usePnpm12 ? "12.6.0" : "11.29.1")
        defer { fixture.remove() }
        let yaml = """
            allowBuilds: { esbuild: true, sharp: false }
            minimumReleaseAgeExclude:
            - 'app-mcp@0.0.2'
            catalog:
              'a-package': ^1.0.0
            packageExtensions:
              '@scope/tool@*':
                dependencies: { 'configDependencies': '1.0.0', 'packages': '2.0.0' }
            \(packages)
            """
        try Data(yaml.utf8).write(to: fixture.folder.appendingPathComponent("pnpm-workspace.yaml"))
        let manifest = #"{"scripts":{"dev":"echo dev"},"packageManager":"pnpm@\#(fixture.selection.manager.version)","pnpm":{"onlyBuiltDependencies":["esbuild","sharp"]}}"#
        try Data(manifest.utf8).write(to: fixture.folder.appendingPathComponent("package.json"))
        try fixture.writeLock()
        let unrelated = fixture.folder.appendingPathComponent("app-mcp@0.0.2")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: unrelated.appendingPathComponent("package.json"))
        let metadata = ProjectMetadataReader.inspect(fixture.folder)
        #expect(try ProjectMetadataReader.dependencyInputs(metadata, tool: .pnpm).members.isEmpty)
        #expect(ProjectMetadataReader.inspect(unrelated).workspace == nil)
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect(review.effectRoot == (try fixture.physicalPath(fixture.folder)))
        #expect(!review.affectsWorkspace)
        #expect(review.lockfile == (try fixture.physicalPath(fixture.lock)))
        #expect(review.command.arguments.contains("--frozen-lockfile"))
        #expect(review.command.arguments.contains("--config.config-dependencies=false") == !usePnpm12)
        #expect(fixture.launches.isEmpty)
        let outcome = try await install.execute(approved: review) { _, _ in }
        #expect(outcome.succeeded)
        #expect(fixture.launches.map(\.arguments) == [review.command.arguments])
        #expect(fixture.launches.map(\.folder) == [fixture.folder])
    }

    @Test func workspaceRootReviewWarnsWhenItIncludesMemberPackages() async throws {
        let fixture = try Fixture(tool: .npm, workspace: true)
        defer { fixture.remove() }
        let manifest = #"{"scripts":{"dev":"echo dev"},"workspaces":["selected"]}"#
        try Data(manifest.utf8).write(to: fixture.effectRoot.appendingPathComponent("package.json"))
        let rootProject = try fixture.projects.addProject(folderURL: fixture.effectRoot, guidedScript: "dev",
                                                          selection: fixture.project.guidedVersions!)
        let review = try await fixture.backend().review(fixture.verified(rootProject))
        #expect(review.workingFolderIsEffectRoot)
        #expect(review.affectsWorkspace)
    }

    @Test(arguments: ["<<: *defaults", "packages: *alias", "packages:\n  - !tag package",
                      "packages:\n  - &anchor package", "packages:\n  - [package]",
                      "packages:\n  - -", "packages:\n  - .5", "packages: []\n'packages': [selected]",
                      #""pack\u0061ges": [selected]"#, "{packages: [selected]}"])
    func unprovablePnpmMembershipPreventsReview(unsupported: String) async throws {
        let fixture = try Fixture(tool: .pnpm)
        defer { fixture.remove() }
        try Data(unsupported.utf8).write(to: fixture.folder.appendingPathComponent("pnpm-workspace.yaml"))
        await #expect(throws: ProjectMetadata.Diagnostic.self) { try await fixture.backend().review(fixture.verified()) }
        #expect(fixture.launches.isEmpty)
    }

    @Test(arguments: ["lockfileDir: elsewhere", "'config-dependencies': {}", "sharedWorkspaceLockfile: false",
                      "lockfile: false", "gitBranchLockfile: true", "workspacePackagePatterns: ['**']",
                      "modulesDir: ../external"])
    func pnpmOverridesDoNotAffectRecognitionButPreventInstallReview(setting: String) async throws {
        let fixture = try Fixture(tool: .pnpm, workspace: true)
        defer { fixture.remove() }
        let yaml = "packages: [selected]\nallowBuilds: { esbuild: true }\n" + setting + "\n"
        try Data(yaml.utf8).write(to: fixture.root.appendingPathComponent("pnpm-workspace.yaml"))
        let metadata = ProjectMetadataReader.inspect(fixture.folder)
        let root = try fixture.physicalPath(fixture.root)
        #expect(metadata.repository?.folder == root)
        #expect(metadata.workspace == nil)
        #expect(metadata.diagnostics.isEmpty)
        do {
            _ = try await fixture.backend().review(fixture.verified())
            Issue.record("An install override was accepted")
        } catch {
            #expect(error.localizedDescription.contains("Cannot review dependency installation"))
            #expect(error.localizedDescription.contains("pnpm-workspace.yaml"))
        }
        #expect(fixture.launches.isEmpty)
    }

    @Test(arguments: ["\"configDependencies\": {}", "\"pnpm\": {\"configDependencies\": {}}"])
    func pnpmManifestConfigDependenciesPreventReview(setting: String) async throws {
        let fixture = try Fixture(tool: .pnpm, pnpmVersion: "12.6.0")
        defer { fixture.remove() }
        let manifest = #"{"scripts":{"dev":"echo dev"},"packageManager":"pnpm@12.6.0",\#(setting)}"#
        try Data(manifest.utf8).write(to: fixture.folder.appendingPathComponent("package.json"))
        await #expect(throws: ProjectMetadata.Diagnostic.self) { try await fixture.backend().review(fixture.verified()) }
        #expect(fixture.launches.isEmpty)
    }

    @Test func lockedFailureNeverRetriesAndMissingApprovalDoesNotLaunch() async throws {
        let fixture = try Fixture(tool: .npm, body: #"if read -r line; then exit 22; fi; echo 'input required' >&2; exit 7"#)
        defer { fixture.remove() }
        try fixture.writeLock()
        let install = fixture.backend()
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: nil) { _, _ in } }
        #expect(fixture.launches.isEmpty)
        let review = try await install.review(fixture.verified())
        let outcome = try await install.execute(approved: review) { _, _ in }
        #expect(outcome.process.terminationStatus == 7)
        #expect(outcome.message.contains("input required"))
        #expect(!outcome.process.cleanupUnconfirmed)
        #expect(fixture.launches.map(\.arguments) == [review.command.arguments])
    }

    @Test(arguments: [false, true])
    func hintEditsDuringPreparationKeepTheReviewedInstall(workspace: Bool) async throws {
        let fixture = try Fixture(tool: .npm, workspace: workspace)
        defer { fixture.remove() }
        let install = fixture.backend(onPrepare: {
            try Data("26".utf8).write(to: fixture.folder.appendingPathComponent(".node-version"))
            try Data(#"{"scripts":{"dev":"echo dev"},"engines":{"node":"<20"},"packageManager":"pnpm@12.5.0"}"#.utf8)
                .write(to: fixture.folder.appendingPathComponent("package.json"), options: .atomic)
        })
        let review = try await install.review(fixture.verified())
        let outcome = try await install.execute(approved: review) { _, _ in }
        #expect(outcome.succeeded)
        #expect(fixture.launches.map(\.arguments) == [review.command.arguments])
    }

    @Test func changedEvidenceDuringPreparationAndLostClaimDoNotLaunch() async throws {
        let fixture = try Fixture(tool: .pnpm)
        defer { fixture.remove() }
        try fixture.writeLock()
        let install = fixture.backend(onPrepare: { try fixture.writeLock("different content, same policy") })
        let review = try await install.review(fixture.verified())
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: review) { _, _ in } }
        #expect(fixture.launches.isEmpty)
        let next = fixture.backend()
        let fresh = try await next.review(fixture.verified())
        var checks = 0
        await #expect(throws: WorkspaceLeaseError.conflict) {
            try await next.execute(approved: fresh) { _, _ in
                checks += 1
                if checks == 2 { throw WorkspaceLeaseError.conflict }
            }
        }
        #expect(fixture.launches.isEmpty)
        #expect(fixture.wrappers.count == 2)
        #expect(fixture.wrappers.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func changedSettingsManifestOrLockDecisionBeforeExecutionCannotLaunch() async throws {
        let fixture = try Fixture(tool: .npm)
        defer { fixture.remove() }
        let install = fixture.backend()
        let unlocked = try await install.review(fixture.verified())
        try fixture.writeLock()
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: unlocked) { _, _ in } }

        let locked = try await install.review(fixture.verified())
        let manifest = fixture.folder.appendingPathComponent("package.json")
        try Data(#"{"scripts":{"dev":"echo dev","start":"echo start"},"dependencies":{"fixture":"1.0.0"}}"#.utf8).write(to: manifest, options: .atomic)
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: locked) { _, _ in } }

        let current = try await install.review(fixture.verified())
        let other = fixture.backend()
        await #expect(throws: ManagedStoreError.stale) { try await other.execute(approved: current) { _, _ in } }
        try fixture.projects.saveSelection(fixture.project.guidedVersions!, script: "start", for: fixture.project.id)
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: current) { _, _ in } }
        #expect(fixture.launches.isEmpty)
    }

    @Test(arguments: ["edit", "add", "remove"])
    func workspaceMemberChangesDuringPreparationDoNotDispatch(change: String) async throws {
        let fixture = try Fixture(tool: .pnpm, workspace: true)
        defer { fixture.remove() }
        let sibling = fixture.root.appendingPathComponent("packages/sibling")
        let manifest = sibling.appendingPathComponent("package.json")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data().write(to: sibling.deletingLastPathComponent().appendingPathComponent("notes with spaces.txt"))
        if change != "add" { try Data(#"{"name":"sibling"}"#.utf8).write(to: manifest) }
        let install = fixture.backend(onPrepare: {
            if change == "remove" { try FileManager.default.removeItem(at: sibling) }
            else { try Data(#"{"name":"sibling","scripts":{"postinstall":"echo changed"}}"#.utf8).write(to: manifest, options: .atomic) }
        })
        let review = try await install.review(fixture.verified())
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: review) { _, _ in } }
        #expect(fixture.launches.isEmpty)
        #expect(fixture.wrappers.count == 1)
        #expect(fixture.wrappers.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func expectedWorkspaceLockCreationDoesNotHideInFlightMemberEdit() async throws {
        let fixture = try Fixture(tool: .npm, workspace: true, body: #"""
            if [ "$2" = install ]; then
                echo '{"name":"root","lockfileVersion":3,"packages":{}}' > ../package-lock.json
            fi
            echo ready
            while [ ! -f finish ]; do /bin/sleep 0.02; done
            """#)
        defer { fixture.remove() }
        let sibling = fixture.root.appendingPathComponent("packages/sibling")
        let manifest = sibling.appendingPathComponent("package.json")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data(#"{"name":"sibling"}"#.utf8).write(to: manifest)
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect(review.lockfile == nil)
        let (output, preview) = AsyncStream<Data>.makeStream()
        let task = Task {
            defer { preview.finish() }
            return try await install.execute(approved: review, checkClaim: { _, _ in }, onOutput: { _, data in
                preview.yield(data)
            })
        }
        defer { task.cancel() }
        var iterator = output.makeAsyncIterator()
        _ = try #require(await iterator.next())
        try Data(#"{"name":"sibling","dependencies":{"example":"1.0.0"}}"#.utf8).write(to: manifest, options: .atomic)
        try Data().write(to: fixture.folder.appendingPathComponent("finish"))
        let outcome = try await task.value
        #expect(outcome.process.succeeded && outcome.process.terminationStatus == 0)
        #expect(outcome.inputsChanged && !outcome.succeeded)
        #expect(outcome.message.contains("Reviewed inputs changed"))
    }

    @Test func onlyExpectedLockCreationPreservesSuccess() async throws {
        let fixture = try Fixture(tool: .npm, body: #"""
            if [ "$2" = install ]; then
                echo '{"lockfileVersion":3,"packages":{}}' > package-lock.json
            fi
            """#)
        defer { fixture.remove() }
        let install = fixture.backend()
        let unlocked = try await install.review(fixture.verified())
        let outcome = try await install.execute(approved: unlocked) { _, _ in }
        #expect(outcome.succeeded && !outcome.inputsChanged)
        let locked = try await install.review(fixture.verified())
        #expect(locked.lockfile != nil)
        let next = try await install.execute(approved: locked) { _, _ in }
        #expect(next.succeeded && !next.inputsChanged)
    }

    @Test(arguments: [ManagedToolchain.Tool.npm, .pnpm], [false, true])
    func onlyEffectiveProjectConfigIsRejected(tool: ManagedToolchain.Tool, workspace: Bool) async throws {
        let fixture = try Fixture(tool: tool, workspace: workspace)
        defer { fixture.remove() }
        let unrelated = workspace ? fixture.folder : fixture.root
        let config = Data("lockfile-dir=elsewhere".utf8)
        try config.write(to: unrelated.appendingPathComponent(".npmrc"))
        if workspace { try fixture.writeLock() }
        else { try Data().write(to: unrelated.appendingPathComponent(fixture.lock.lastPathComponent)) }
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect((review.lockfile != nil) == workspace)
        try config.write(to: fixture.effectRoot.appendingPathComponent(".npmrc"))
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: review) { _, _ in } }
        await #expect(throws: ProjectMetadata.Diagnostic.self) { try await install.review(fixture.verified()) }
        #expect(fixture.launches.isEmpty)
    }

    @Test func streamingDeadlineAndCancellationRetainOwnedResult() async throws {
        let fixture = try Fixture(tool: .pnpm, body: #"echo $$; exec /bin/sleep 30"#)
        defer { fixture.remove() }
        for cancel in [false, true] {
            let install = fixture.backend(timeout: cancel ? 20 : 2)
            let review = try await install.review(fixture.verified())
            let (output, preview) = AsyncStream<Data>.makeStream()
            let task = Task {
                defer { preview.finish() }
                return try await install.execute(approved: review, checkClaim: { _, _ in }, onOutput: { _, data in
                    preview.yield(data)
                })
            }
            var iterator = output.makeAsyncIterator()
            let data = try #require(await iterator.next())
            let pid = try #require(Int32(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            #expect(kill(pid, 0) == 0) // Preview arrived while the helper still ran.
            if cancel { task.cancel() }
            let outcome = try await task.value
            #expect(outcome.scope == review.scope)
            #expect(!outcome.process.succeeded)
            #expect(outcome.cancelled == cancel)
            #expect(outcome.process.timedOut == !cancel)
            #expect(outcome.requiresRetainedClaim == outcome.process.cleanupUnconfirmed)
            if !outcome.process.cleanupUnconfirmed {
                let status = kill(pid, 0)
                let signalError = errno
               #expect(status == -1 && signalError == ESRCH)
            } else {
               #expect(outcome.message.contains("keep the workspace reserved"))
            }
        }
    }

    @Test func cancellationWinsOverZeroExitAtCompletion() async throws {
        let fixture = try Fixture(tool: .npm, body: "exit 0")
        defer { fixture.remove() }
        let (finished, signal) = AsyncStream<Void>.makeStream()
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let install = fixture.backend(afterRun: { result in
            #expect(result.succeeded)
            signal.yield(())
            var waiting = hold.makeAsyncIterator()
            _ = await waiting.next()
        })
        let review = try await install.review(fixture.verified())
        let task = Task {
            defer { signal.finish() }
            return try await install.execute(approved: review) { _, _ in }
        }
        var completion = finished.makeAsyncIterator()
        _ = await completion.next()
        task.cancel()
        let outcome = try await task.value
        #expect(outcome.process.terminationStatus == 0)
        #expect(outcome.cancelled && !outcome.succeeded)
        #expect(outcome.message.contains("cancelled"))
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let folder: URL
        let effectRoot: URL
        let lock: URL
        let projects: ProjectStore
        let project: Project
        let selection: ManagedToolchain.Selection
        var launches: [StructuredInvocation] = []
        var wrappers: [URL] = []

        init(tool: ManagedToolchain.Tool, workspace: Bool = false, pnpmVersion: String = "11.29.1", body: String = #"printf '%s\n' "$0" "$PWD" "$@""#) throws {
            let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            let folder = base.appendingPathComponent("selected", isDirectory: true)
            let effectRoot = workspace ? base : folder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                try FileManager.default.createDirectory(at: base.appendingPathComponent(".git"), withIntermediateDirectories: false)
                if workspace {
                    let name = tool == .npm ? "package.json" : "pnpm-workspace.yaml"
                    let source = tool == .npm ? #"{"workspaces":["selected","packages/*"]}"# : "packages:\n  - selected\n  - packages/*\n  - packages/sib*\n"
                    try Data(source.utf8).write(to: base.appendingPathComponent(name))
                }
                let node = try #require(ManagedToolchain.Pin(tool: .node, version: "24.22.2"))
                let version = tool == .npm ? "11.0.2" : pnpmVersion
                let manager = try #require(ManagedToolchain.Pin(tool: tool, version: version))
                let manifest = tool == .npm ? #"{"scripts":{"dev":"echo dev"}}"#
                    : #"{"scripts":{"dev":"echo dev"},"packageManager":"pnpm@\#(version)"}"#
                try Data(manifest.utf8).write(to: folder.appendingPathComponent("package.json"))
                let nodePath = base.appendingPathComponent("node-helper")
                let managerPath = base.appendingPathComponent("manager-helper")
                for path in [nodePath, managerPath] {
                    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: path)
                    try #require(chmod(path.path, 0o700) == 0)
                }
                let projects = ProjectStore(settingsURL: base.appendingPathComponent("settings.json"))
                self.projects = projects
                project = try projects.addProject(folderURL: folder, guidedScript: "dev", selection: .init(nodeChoice: .exact(node), managerChoice: tool == .npm ? .bundledNpm : .exact(manager)))
                selection = .init(node: node, nodeExecutable: nodePath, manager: manager, managerEntry: managerPath, bundledNpm: tool == .npm)
                self.root = base
                self.folder = folder
                self.effectRoot = effectRoot
                lock = effectRoot.appendingPathComponent(tool == .npm ? "package-lock.json" : "pnpm-lock.yaml")
            } catch {
                try? FileManager.default.removeItem(at: base)
                throw error
            }
        }

        func verified(_ target: Project? = nil) throws -> VerifiedProject {
            try VerifiedProject(snapshot: ProjectSnapshot(target ?? project), pairing: selection)
        }

        func physicalPath(_ url: URL) throws -> String {
            let resolved = try #require(realpath(url.path, nil))
            defer { free(resolved) }
            return String(cString: resolved)
        }

        func writeLock(_ contents: String = "fixture") throws { try Data(contents.utf8).write(to: lock, options: .atomic) }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func backend(timeout: TimeInterval = 8, afterRun: @escaping (ProvisioningProcessResult) async -> Void = { _ in },
                     onPrepare: @escaping () throws -> Void = {}) -> DependencyInstall {
            DependencyInstall(projects: projects, select: { node, manager in
               #expect(node == self.selection.node)
               #expect(manager == (self.selection.bundledNpm ? .bundledNpm : .exact(self.selection.manager)))
                return self.selection
            }, prepare: { review, target in
                await Task.yield()
                try onPrepare()
                let wrapper = self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: wrapper, withIntermediateDirectories: false)
                self.wrappers.append(wrapper)
                return .init(prepared: .init(invocation: .init(executable: review.command.executable, arguments: review.command.arguments,
                    folder: review.folder, environment: [:]), launchDirectory: wrapper), target: target)
            }, timeout: timeout, dispatch: { prepared, seconds, output in
                self.launches.append(prepared.prepared.invocation)
               #expect(seconds == timeout)
                let result = await prepared.run(timeout: seconds, onOutput: output)
                await afterRun(result)
                return result
            })
        }
    }
}
