import Darwin
import Foundation
import Testing
@testable import dev_manager

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DependencyInstallTests {
    @Test(arguments: [ManagedToolchain.Tool.npm, .pnpm], [false, true])
    func approvedCommandIsExactlyWhatLaunches(tool: ManagedToolchain.Tool, workspace: Bool) async throws {
        let fixture = try Fixture(tool: tool, workspace: workspace)
        defer { fixture.remove() }
        if workspace { try fixture.writeLock() }
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect(fixture.launches.isEmpty)
        #expect(review.command.selection == fixture.selection)
        #expect(review.folder == fixture.project.folderURL)
        #expect(review.scope.workspace == (try WorkspaceScope.Directory(fixture.root)))
        #expect(!review.scope.exclusive)
        let expected: [String] = tool == .npm
            ? [fixture.selection.managerEntry.path, "install"]
            : ["install", "--pm-on-fail=ignore", "--no-runtime"]
        #expect(review.command.arguments == expected)
        let outcome = try await install.execute(approved: review) { id, scope in
            #expect(id == fixture.project.id && scope == review.scope)
        }
        #expect(outcome.process.succeeded)
        let cwd = try fixture.physicalPath(fixture.folder)
        #expect(outcome.process.stdout.split(whereSeparator: \.isNewline).map(String.init) == [review.command.executable.path, cwd] + expected)
        #expect(fixture.launches.count == 1)
        #expect(outcome.succeeded && !outcome.inputsChanged)
        #expect(fixture.wrappers.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: review) { _, _ in } }
        #expect(fixture.launches.count == 1)
    }

    @Test(arguments: [false, true])
    func npmOwnsDevEnginesPolicyButEditsInvalidateApproval(workspace: Bool) async throws {
        let fixture = try Fixture(tool: .npm, workspace: workspace, body: "echo EBADDEVENGINES >&2; exit 1")
        defer { fixture.remove() }
        let folder = workspace ? fixture.root : fixture.folder
        let manifest = folder.appendingPathComponent("package.json")
        try Data().write(to: folder.appendingPathComponent(".npmrc"))
        func writePolicy(_ mode: String) throws {
            let policy = #"{"runtime":{"name":"node","version":"<20","onFail":"\#(mode)"}}"#
            let fields = workspace ? #""workspaces":["selected"]"# : #""scripts":{"dev":"echo dev"}"#
            let source = #"{\#(fields),"devEngines":\#(policy)}"#
            try Data(source.utf8).write(to: manifest)
        }

        try writePolicy("warn")
        let install = fixture.backend()
        let original = try await install.review(fixture.verified())
        try writePolicy("error")
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: original) { _, _ in } }
        #expect(fixture.launches.isEmpty)

        let fresh = try await install.review(fixture.verified())
        #expect(!fresh.scope.exclusive)
        let outcome = try await install.execute(approved: fresh) { _, _ in }
        #expect(!outcome.succeeded && outcome.message.contains("EBADDEVENGINES"))
        #expect(fixture.launches.map(\.folder) == [fixture.folder])
        #expect(fixture.launches.map(\.arguments) == [[fixture.selection.managerEntry.path, "install"]])
    }

    @Test(arguments: ["11.29.1", "12.6.0"])
    func workspacePatternsAndBuildPolicyBelongToPnpm(version: String) async throws {
        let fixture = try Fixture(tool: .pnpm, workspace: true, pnpmVersion: version)
        defer { fixture.remove() }
        let yaml = """
            packages: ['**', '!internal/**', '../external']
            allowBuilds: { esbuild: true, sharp: false }
            sharedWorkspaceLockfile: false
            gitBranchLockfile: true
            catalog:
              'a-package': ^1.0.0
            """
        try Data(yaml.utf8).write(to: fixture.root.appendingPathComponent("pnpm-workspace.yaml"))
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect(!review.scope.exclusive)
        #expect(review.command.arguments == ["install", "--pm-on-fail=ignore", "--no-runtime"])
        let sibling = fixture.root.appendingPathComponent("sibling")
        try FileManager.default.createSymbolicLink(at: sibling, withDestinationURL: fixture.folder)
        try fixture.writeLock()
        let outcome = try await install.execute(approved: review) { _, _ in }
        #expect(outcome.succeeded)
        #expect(fixture.launches.map(\.arguments) == [review.command.arguments])
        #expect(fixture.launches.map(\.folder) == [fixture.folder])
    }

    @Test(arguments: ["lockfileDir: elsewhere", "'config-dependencies': {}", "virtualStoreDir: ../outside",
                      "modulesDir: ../external", #""modules\u0044ir": ../outside"#])
    func pnpmOwnsWorkspaceSettings(setting: String) async throws {
        let fixture = try Fixture(tool: .pnpm, workspace: true)
        defer { fixture.remove() }
        let yaml = "packages: [selected]\nallowBuilds: { esbuild: true }\n" + setting + "\n"
        try Data(yaml.utf8).write(to: fixture.root.appendingPathComponent("pnpm-workspace.yaml"))
        #expect(ProjectMetadataReader.inspect(fixture.folder).recognized)
        _ = try await fixture.backend().review(fixture.verified())
        #expect(fixture.launches.isEmpty)
    }

    @Test(arguments: ["node_modules", "pnpm-lock.yaml", "pnpm-workspace.yaml", ".npmrc"])
    func installAllowsLinkedPaths(name: String) async throws {
        let fixture = try Fixture(tool: .pnpm)
        defer { fixture.remove() }
        let target = fixture.root.appendingPathComponent("linked")
        if name == "node_modules" {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        } else {
            try Data().write(to: target)
        }
        try FileManager.default.createSymbolicLink(at: fixture.folder.appendingPathComponent(name), withDestinationURL: target)
        _ = try await fixture.backend().review(fixture.verified())
    }

    @Test(arguments: ["\"configDependencies\": {}", "\"pnpm\": {\"configDependencies\": {}}"])
    func pnpmOwnsManifestConfigDependencies(setting: String) async throws {
        let fixture = try Fixture(tool: .pnpm, pnpmVersion: "12.6.0")
        defer { fixture.remove() }
        let manifest = #"{"scripts":{"dev":"echo dev"},"packageManager":"pnpm@12.6.0",\#(setting)}"#
        try Data(manifest.utf8).write(to: fixture.folder.appendingPathComponent("package.json"))
        _ = try await fixture.backend().review(fixture.verified())
        #expect(fixture.launches.isEmpty)
    }

    @Test func noninteractiveFailureNeverRetriesAndMissingApprovalDoesNotLaunch() async throws {
        let fixture = try Fixture(tool: .npm, body: #"if read -r line; then exit 22; fi; echo 'input required' >&2; exit 7"#)
        defer { fixture.remove() }
        try fixture.writeLock()
        let install = fixture.backend()
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: nil) { _, _ in } }
        #expect(fixture.launches.isEmpty)
        let review = try await install.review(fixture.verified())
        let outcome = try await install.execute(approved: review, interactive: false) { _, _ in }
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
        let install = fixture.backend(onPrepare: {
            try Data("packages: ['**']".utf8).write(to: fixture.root.appendingPathComponent("pnpm-workspace.yaml"))
        })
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

    @Test func changedSettingsOrManifestBeforeExecutionCannotLaunch() async throws {
        let fixture = try Fixture(tool: .npm)
        defer { fixture.remove() }
        let install = fixture.backend()
        let original = try await install.review(fixture.verified())
        let manifest = fixture.folder.appendingPathComponent("package.json")
        try Data(#"{"scripts":{"dev":"echo dev","start":"echo start"},"dependencies":{"fixture":"1.0.0"}}"#.utf8).write(to: manifest, options: .atomic)
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: original) { _, _ in } }

        let current = try await install.review(fixture.verified())
        let other = fixture.backend()
        await #expect(throws: ManagedStoreError.stale) { try await other.execute(approved: current) { _, _ in } }
        try fixture.projects.saveSelection(fixture.project.guidedVersions!, script: "start", for: fixture.project.id)
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: current) { _, _ in } }
        #expect(fixture.launches.isEmpty)
    }

    @Test(arguments: [ManagedToolchain.Tool.npm, .pnpm])
    func managerCanCreateAndUpdateLocksWithoutInvalidatingApproval(tool: ManagedToolchain.Tool) async throws {
        let fixture = try Fixture(tool: tool, body: "echo changed > " + (tool == .npm ? "package-lock.json" : "pnpm-lock.yaml"))
        defer { fixture.remove() }
        let install = fixture.backend()
        let first = try await install.review(fixture.verified())
        let outcome = try await install.execute(approved: first) { _, _ in }
        #expect(outcome.succeeded)
        let second = try await install.review(fixture.verified())
        #expect(first.command == second.command)
        try fixture.writeLock("stale")
        let next = try await install.execute(approved: second) { _, _ in }
        #expect(next.succeeded)
        #expect(try String(contentsOf: fixture.lock, encoding: .utf8) == "changed\n")
    }

    @Test(arguments: [ManagedToolchain.Tool.npm, .pnpm], [false, true])
    func projectNpmrcAllowsWorkspaceInstall(tool: ManagedToolchain.Tool, member: Bool) async throws {
        let fixture = try Fixture(tool: tool, workspace: true)
        defer { fixture.remove() }
        let folder = member ? fixture.folder : fixture.root
        let settings = member ? "registry=https://registry.npmjs.org/\n" : "# Workspace settings\r\n@team:registry=https://packages.example.org/\r\n"
        try Data(settings.utf8).write(to: folder.appendingPathComponent(".npmrc"))
        let install = fixture.backend()
        let review = try await install.review(fixture.verified())
        #expect(!review.scope.exclusive)
        let outcome = try await install.execute(approved: review) { _, _ in }
        #expect(outcome.succeeded)
        #expect(fixture.launches.map(\.folder) == [fixture.folder])
    }

    @Test(arguments: [ManagedToolchain.Tool.npm, .pnpm], [false, true])
    func projectConfigEditsRequireNewApproval(tool: ManagedToolchain.Tool, member: Bool) async throws {
        let fixture = try Fixture(tool: tool, workspace: true)
        defer { fixture.remove() }
        let folder = member ? fixture.folder : fixture.root
        let npmrc = folder.appendingPathComponent(".npmrc")
        try Data().write(to: npmrc)
        let install = fixture.backend(onPrepare: {
            try Data("prefix=elsewhere".utf8).write(to: npmrc)
        })
        let review = try await install.review(fixture.verified())
        await #expect(throws: ManagedStoreError.stale) { try await install.execute(approved: review) { _, _ in } }
        _ = try await install.review(fixture.verified())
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

    @Test func coordinatorOwnsApprovalOutputAndHistoryWithoutProjectWorkflow() async throws {
        let fixture = try Fixture(tool: .npm, body: "echo installed")
        defer { fixture.remove() }
        let id = fixture.project.id
        let workspaces = WorkspaceOperations(journal: RunJournal(url: fixture.root.appendingPathComponent("runs.json")))
        await workspaces.recover()
        let output = ProjectOutputHistory()
        let installs = DependencyInstallCoordinator(backend: fixture.backend(), workspaces: workspaces,
                                                    output: output, settingsURL: fixture.projects.settingsURL)
        let review = try #require(installs.requestReview(fixture.verified()) { action in
            #expect(action == .none)
        })
        await review.value
        guard case .approval(let approval) = installs.states[id] else {
            Issue.record("Missing install approval"); return
        }
        #expect(!workspaces.hasDependencyOwnership(projectID: id))
        #expect(fixture.launches.isEmpty)
        let install = try #require(installs.confirm(projectID: id, approvalID: approval.id) { action in
            #expect(action == .refreshTools)
            #expect(!workspaces.hasDependencyOwnership(projectID: id))
        })
        #expect(workspaces.hasDependencyOwnership(projectID: id))
        #expect(installs.confirm(projectID: id, approvalID: approval.id) { _ in Issue.record("Replayed approval") } == nil)
        await install.value
        #expect(fixture.launches.count == 1)
        #expect(output.buffer(for: id).entries.contains { $0.text == "installed\n" })
        #expect(installs.states[id]?.completedResult == .succeeded)
        #expect(installs.lastInstall(projectID: id) == nil)
        installs.reset(projectID: id)
        #expect(installs.lastInstall(projectID: id)?.result == .succeeded)
        installs.removeProject(id)
        #expect(installs.lastInstall(projectID: id) == nil)
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let folder: URL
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
