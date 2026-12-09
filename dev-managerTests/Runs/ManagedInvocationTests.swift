import Darwin
import Foundation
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
