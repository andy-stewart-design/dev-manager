import Darwin
import Foundation
import os
import Testing
@testable import dev_manager

@Suite(.timeLimit(.minutes(1)))
struct ManagedInvocationTests {
    @Test func literalArgumentsRegisteredFolderChildSelectionAndEOF() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = folder.appendingPathComponent("selected bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("node"), withDestinationURL: URL(fileURLWithPath: "/bin/echo"))
        let literal = "$(/bin/echo NOT_EVALUATED); '--flag value' *"
        // A benign local helper checks the process context. The untrusted value is argv, not shell text.
        let result = await StructuredInvocation(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [
            "-c", #"if read -r line; then exit 11; fi; test -z "${HOME+x}" || exit 12; /bin/pwd -P; command -v node; node "$1"; exit 7"#,
            "helper", literal
        ], folder: folder, environment: ["PATH": bin.path]).run(timeout: 8)
        #expect(result.terminationStatus == 7)
        #expect(!result.cleanupUnconfirmed)
        let physicalFolder = try #require(realpath(folder.path, nil))
        defer { free(physicalFolder) }
        #expect(result.stdout.split(separator: "\n").map(String.init) == [
            String(cString: physicalFolder), bin.appendingPathComponent("node").path, literal
        ])
    }

    @Test func lifecycleShellPinsBothToolsAndPreservesArgumentsAndOtherBins() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + " 'quoted'")
        let local = folder.appendingPathComponent("node_modules/.bin")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["node", "npm", "pnpm", "other"] {
            try FileManager.default.createSymbolicLink(at: local.appendingPathComponent(name),
                                                       withDestinationURL: URL(fileURLWithPath: "/usr/bin/false"))
        }
        let node = try #require(ManagedToolchain.Pin(tool: .node, version: "24.2.0"))
        let literal = "$(not-a-command); *"
        for tool in [ManagedToolchain.Tool.npm, .pnpm] {
            let manager = try #require(ManagedToolchain.Pin(tool: tool, version: "12.0.0"))
            let entry = folder.appendingPathComponent(tool.rawValue)
            // A stand-in CLI reports its path and final two arguments, ignoring fixed manager controls.
            let helper = """
            #!/bin/sh
            while [ "$#" -gt 2 ]; do shift; done
            printf '%s\\n' "$0" "$1" "$2"
            """
            try Data(helper.utf8).write(to: entry)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: entry.path)
            let selection = ManagedToolchain.Selection(node: node, nodeExecutable: URL(fileURLWithPath: "/bin/sh"),
                                                       manager: manager, managerEntry: entry, bundledNpm: false)
            let install = try ManagedToolchain.dependencyInstallCommand(for: selection)
            for workload in [ManagedExecutionEnvironment.Workload.script("dev"), .install(install)] {
                let launch = try ManagedExecutionEnvironment(selection: selection, workload: workload, folder: folder,
                                                              context: (folder, [:]), userEnvironment: ["PATH": "/fixture/tools:/bin"])
                defer { try? launch.prepared.removeLaunchDirectory() }
                let shell = try #require(launch.prepared.invocation.environment["npm_config_script_shell"])
                let script = #"node -c 'echo node' && "$1" run "$2" && command -v other"#
                let result = await StructuredInvocation(executable: URL(fileURLWithPath: shell),
                    arguments: ["-c", script, "script", tool.rawValue, literal], folder: folder,
                    environment: ["PATH": local.path + ":/bin"]).run(timeout: 8)
                #expect(result.succeeded)
                #expect(result.stdout == "node\n\(entry.path)\nrun\n\(literal)\n\(local.path)/other\n")
            }
        }
    }

    @Test func finderStyleLaunchLoadsInteractiveExportsWithoutAnInheritedShellPath() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("export PROJECT_EXAMPLE=from_login\n".utf8).write(to: home.appendingPathComponent(".zprofile"))
        try Data("export PROJECT_EXAMPLE=${PROJECT_EXAMPLE}_and_interactive\n".utf8).write(to: home.appendingPathComponent(".zshrc"))
        let env = await ProjectShellEnvironment.capture(inherited: ["PATH": "/usr/bin:/bin", "ZDOTDIR": home.path],
                                                        home: home, shellPath: "/bin/zsh")
        #expect(env["PROJECT_EXAMPLE"] == "from_login_and_interactive")
        #expect(env["HOME"] == home.path)
    }

    @Test func capturesLoginEnvironmentWithoutTreatingStartupNoiseAsVariables() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let shell = home.appendingPathComponent("fake-shell")
        let script = #"""
        #!/bin/sh
        test "$1 $2 $3" = '-l -i -c' || exit 12
        printf 'FAKE_TOKEN=wrong\n' >&2
        printf 'FAKE_TOKEN=also-wrong\n'
        export PATH='/fake/interactive/bin:/usr/bin:/bin'
        export FROM_LOGIN='a=b
        second line'
        unset REMOVED_BY_LOGIN
        exec /bin/sh -c "$4"
        """#
        try Data(script.utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let inherited = ["FAKE_TOKEN": "synthetic!", "REMOVED_BY_LOGIN": "old", "PATH": "/usr/bin:/bin"]
        let captured = await ProjectShellEnvironment.capture(inherited: inherited, home: home, shellPath: shell.path)
        #expect(captured["HOME"] == home.path)
        #expect(captured["FAKE_TOKEN"] == "synthetic!")
        #expect(captured["FROM_LOGIN"] == "a=b\nsecond line")
        #expect(captured["PATH"] == "/fake/interactive/bin:/usr/bin:/bin")
        #expect(captured["REMOVED_BY_LOGIN"] == nil)

        try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to: shell)
        let fallback = await ProjectShellEnvironment.capture(inherited: inherited, home: home, shellPath: shell.path,
                                                             timeout: 0.1)
        #expect(fallback["HOME"] == home.path)
        #expect(fallback["PATH"] == inherited["PATH"])
        #expect(fallback["FAKE_TOKEN"] == "synthetic!")
        #expect(fallback["FROM_LOGIN"] == nil)
    }

    @Test func streamsLiveOutputWithoutChangingBoundedCapture() async {
        let counts = OSAllocatedUnfairLock(initialState: [0, 0])
        let invocation = StructuredInvocation(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec 3>&2; /bin/dd if=/dev/zero bs=4096 count=20 2>/dev/null; /bin/dd if=/dev/zero bs=4096 count=20 2>/dev/null >&3"],
            folder: FileManager.default.temporaryDirectory, environment: [:])
        // Keep the second command's output on stderr without streaming dd statistics.
        let result = await invocation.run(timeout: 8) { stream, data in
                counts.withLock { $0[stream == .stdout ? 0 : 1] += data.count }
            }
        #expect(result.succeeded)
        #expect(result.stdoutTruncated && result.stderrTruncated)
        #expect(result.stdout.utf8.count == 12_000 && result.stderr.utf8.count == 12_000)
        #expect(counts.withLock { $0 } == [20 * 4096, 20 * 4096])
    }

    @Test func checkedWorkingDirectoryRejectsReplacement() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = parent.appendingPathComponent("registered")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let target = try #require(WorkspaceScope.Directory(folder).ancestry.last)
        let invocation = StructuredInvocation(executable: URL(fileURLWithPath: "/bin/pwd"), arguments: [],
                                              folder: folder, environment: [:])
        #expect(await invocation.run(timeout: 8, target: target).succeeded)
        try FileManager.default.moveItem(at: folder, to: parent.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let result = await invocation.run(timeout: 8, target: target)
        #expect(!result.succeeded && !result.cleanupUnconfirmed)
        #expect(result.stdout.isEmpty && result.stderr.contains("changed before launch"))
        #expect(throws: WorkspaceLeaseError.changed) {
            let unexpected = try ProcessLauncher.spawn(invocation, target: target)
            _ = ProcessLauncher.stop(identity: .init(processID: unexpected.processID, processGroupID: unexpected.processGroupID,
                                                      startTime: unexpected.startTime))
        }
    }

    @Test func deadlineStopsAndReapsOwnedProcess() async throws {
        let invocation = StructuredInvocation(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"printf '%s\n' "$$"; exec /bin/sleep 30"#],
            folder: FileManager.default.temporaryDirectory, environment: [:])
        let result = await invocation.run(timeout: 1)
        #expect(result.timedOut)
        #expect(!result.succeeded)
        #expect(!result.cleanupUnconfirmed)
        let pid = try #require(Int32(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        let status = kill(pid, 0)
        let signalError = errno
        #expect(status == -1 && signalError == ESRCH)
    }
}
