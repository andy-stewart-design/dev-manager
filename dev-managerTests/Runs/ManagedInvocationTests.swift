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

    @Test func lifecycleShellPrecedesLocalNodeAndKeepsOriginalArgumentsAndOtherBins() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + " 'quoted'")
        let local = folder.appendingPathComponent("node_modules/.bin")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["node", "other"] {
            try FileManager.default.createSymbolicLink(at: local.appendingPathComponent(name),
                                                       withDestinationURL: URL(fileURLWithPath: "/usr/bin/false"))
        }
        let shell = try ManagedToolchain.lifecycleShell(in: folder, node: URL(fileURLWithPath: "/bin/echo"))
        let literal = "$(not-a-command); *"
        let result = await StructuredInvocation(executable: shell, arguments: ["-c", #"node "$1"; command -v other"#, "script", literal],
                                                folder: folder, environment: ["PATH": local.path + ":/bin"]).run(timeout: 8)
        #expect(result.succeeded)
        #expect(result.stdout == literal + "\n" + local.appendingPathComponent("other").path + "\n")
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
