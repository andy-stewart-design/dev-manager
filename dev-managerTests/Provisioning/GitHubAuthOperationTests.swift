#if DEBUG
import Foundation
import Testing
@testable import dev_manager

private final class OwnedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<ProvisioningOwnedProcess.Outcome, Never>?
    func set(_ value: Task<ProvisioningOwnedProcess.Outcome, Never>) {
        lock.lock(); task = value; lock.unlock()
    }
    func cancel() {
        lock.lock(); let value = task; lock.unlock()
        value?.cancel()
    }
}

private let fakeLoginHelp: ProvisioningGitHubCLIInspector.Runner = { _, _, _, _ in
    .init(succeeded: true, stdout: "  -h, --hostname string  Host\n      --web  Web\n      --git-protocol string  Protocol\n      --clipboard  Copy\n", stderr: "", terminationStatus: 0, timedOut: false)
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct GitHubAuthOperationTests {
    @Test(arguments: [false, true]) func cleanupFailureSurvivesOperationMapping(helpFails: Bool) async throws {
        let host = try GitHubHostname("enterprise.example")
        let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.101.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { url, args, env, timeout in
            if helpFails {
                return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: -1,
                    timedOut: true, cleanupUnconfirmed: true)
            }
            return await fakeLoginHelp(url, args, env, timeout)
        }, run: { _, _, _, _, _, _ in
            #expect(!helpFails)
            return .cleanupFailed
        })
        #expect(result.completion == .cleanupUnconfirmed)
    }

    @Test("login uses the selected host and disables interactive helpers")
    func argumentsAndEnvironment() async throws {
        let host = try GitHubHostname("enterprise.example")
        let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.101.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: fakeLoginHelp) { url, args, env, _, _, output in
            #expect(url.path == "/tmp/fake-gh")
            #expect(args == ["auth", "login", "--hostname", "enterprise.example", "--git-protocol", "https", "--web", "--clipboard=true"])
            #expect(env["GH_PROMPT_DISABLED"] == "1")
            #expect(env["GH_DEBUG"] == "" && env["DEBUG"] == "")
            #expect(env["GH_BROWSER"] == "/usr/bin/true" && env["BROWSER"] == "/usr/bin/true")
            #expect(output(.stdout, Data("First copy your one-time code: ABCD-1234\nOpen this URL to continue in your web browser: https://enterprise.example/login/device\n".utf8)))
            return .exited(0)
        }
        #expect(result.completion == .exited(0))
    }

    @Test("unsupported versions and environment credentials never launch")
    func blockedBeforeSpawn() async throws {
        let host = try GitHubHostname("enterprise.example")
        let runner: GitHubAuthOperation.Runner = { _, _, _, _, _, _ in
            Issue.record("unexpected child")
            return .launchFailed
        }
        let unsupported = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "3.0.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: fakeLoginHelp, run: runner)
        #expect(unsupported.completion == .failed(.unsupportedCLI))
        let token = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.101.0"), hostname: host, onEvent: { _ in }, environment: ["GH_ENTERPRISE_TOKEN": "fake"], helpRun: fakeLoginHelp, run: runner)
        #expect(token.completion == .failed(.unavailable))
    }

    @Test("unknown output stops consumption with a fixed safe error")
    func unknownOutput() async throws {
        let host = try GitHubHostname("enterprise.example")
        let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.101.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: fakeLoginHelp) { _, _, _, _, _, output in
            #expect(!output(.stderr, Data("unrecognized sensitive output\n".utf8)))
            return .consumerStopped
        }
        #expect(result.completion == .failed(.unsupportedOutput))
    }

    @Test(arguments: [false, true]) func warningsSurviveBadLine(split: Bool) async throws {
        let host = try GitHubHostname("enterprise.example")
        let warnings = "! Authentication credentials saved in plain text\n! Host did not issue an expiring refreshable token\n"
        let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.101.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: fakeLoginHelp) { _, _, _, _, _, output in
            let badLine = "unexpected output\n"
            if split {
                for byte in warnings.utf8 { #expect(output(.stderr, Data([byte]))) }
                #expect(!output(.stderr, Data(badLine.utf8)))
            } else {
                #expect(!output(.stderr, Data((warnings + badLine).utf8)))
            }
            return .consumerStopped
        }
        #expect(result.completion == .failed(.unsupportedOutput))
        #expect(result.warnedAboutPlaintextStorage && result.warnedAboutNonExpiringToken)
    }

    @Test func warningTailSurvivesIncompleteFlow() async throws {
        let host = try GitHubHostname("enterprise.example")
        let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.101.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: fakeLoginHelp) { _, _, _, _, _, output in
            #expect(output(.stdout, Data("! Authentication credentials saved in plain text".utf8)))
            #expect(output(.stderr, Data("! Host did not issue an expiring refreshable token".utf8)))
            return .exited(0)
        }
        #expect(result.completion == .failed(.unsupportedOutput))
        #expect(result.warnedAboutPlaintextStorage && result.warnedAboutNonExpiringToken)
    }

    @Test("canonical stable versions use bounded help before login")
    func versions() async throws {
        let host = try GitHubHostname("enterprise.example")
        for version in ["2.81.0", "2.102.7", "2.106.0", "2.106.1", "2.200.3"] {
            let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: version), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { url, args, env, timeout in
                #expect(url.path == "/tmp/fake-gh" && args == ["auth", "login", "--help"])
                #expect(timeout == 8 && env["GH_PROMPT_DISABLED"] == "1" && env["GH_DEBUG"] == "")
                return await fakeLoginHelp(url, args, env, timeout)
            }, run: { _, args, _, _, _, output in
                #expect(args == ["auth", "login", "--hostname", "enterprise.example", "--git-protocol", "https", "--web", "--clipboard=true"])
                _ = output(.stderr, Data("! Expiring tokens require GitHub Enterprise Server 3.23 or later. Requesting a non-expiring token instead.\n! One-time code (ABCD-1234) copied to clipboard\nOpen this URL to continue in your web browser: https://enterprise.example/login/device\n".utf8))
                return .exited(0)
            })
            #expect(result.completion == .exited(0) && result.warnedAboutNonExpiringToken && !result.warnedAboutPlaintextStorage)
        }
        for version in ["2.80.9", "3.0.0", "2.106", "2.106.0-rc.1", "2.0106.0", "2.106.01", "2.99999999999999999999999999.0"] {
            let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: version), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { _, _, _, _ in
                Issue.record("unexpected help"); return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false)
            }, run: { _, _, _, _, _, _ in Issue.record("unexpected login"); return .launchFailed })
            #expect(result.completion == .failed(.unsupportedCLI))
        }
    }

    @Test("help failures and misleading option descriptions fail closed")
    func invalidHelp() async throws {
        let host = try GitHubHostname("enterprise.example")
        let fixtures: [(String, Int32, Bool)] = [
            ("  --hostname string  host\n  --web  web\n  --git-protocol string  protocol\n", 0, false),
            ("  --hostname string  host\n  --webhook  --web\n  --git-protocol string  protocol\n  --clipboard  copy\n", 0, false),
            ("  --hostname string  host\n  --web  web\n  --git-protocol string  protocol\n  --clipboard  copy\n", 1, false),
            ("", 0, true)
        ]
        for (index, fixture) in fixtures.enumerated() {
            let (text, status, timedOut) = fixture
            let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.106.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { _, _, _, _ in
                .init(succeeded: status == 0, stdout: text, stderr: "", terminationStatus: status, timedOut: timedOut)
            }, run: { _, _, _, _, _, _ in Issue.record("unexpected login"); return .launchFailed })
            #expect(result.completion == .failed(timedOut ? .capabilityCheckTimedOut : (index == 2 ? .capabilityCheckFailed : .unrecognizedCapabilities)))
        }
    }

    @Test("truncated help fails closed")
    func truncatedHelp() async throws {
        let host = try GitHubHostname("enterprise.example")
        let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.106.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { _, _, _, _ in
            .init(succeeded: true, stdout: "--hostname\n--web\n--git-protocol\n--clipboard\n", stderr: "", terminationStatus: 0, timedOut: false, stdoutTruncated: true)
        }, run: { _, _, _, _, _, _ in Issue.record("unexpected login"); return .launchFailed })
        #expect(result.completion == .failed(.unrecognizedCapabilities))
    }

    @Test("documented and host flag declarations work on either help stream")
    func helpFormats() async throws {
        let host = try GitHubHostname("enterprise.example")
        let fixtures = [
            "  -c, --clipboard             Copy one-time OAuth device code to clipboard\n  -p, --git-protocol string   Protocol\n  -h, --hostname string       Host\n  -w, --web                   Open browser\n",
            "  -c,  --clipboard[=true|false]  Copy\n  -p,\t--git-protocol string  Protocol\n  -h,  --hostname string Host\n  -w,\t--web[=true|false]  Browser\n",
            "--clipboard[=true] Copy\n--git-protocol string Protocol\n--hostname string Host\n--web[=true] Browser\n"
        ]
        for text in fixtures {
            for stderrOnly in [false, true] {
                let result = await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.106.1"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { _, _, _, _ in
                    .init(succeeded: true, stdout: stderrOnly ? "" : text, stderr: stderrOnly ? text : "", terminationStatus: 0, timedOut: false)
                }, run: { _, _, _, _, _, output in
                    _ = output(.stdout, Data("First copy your one-time code: ABCD-1234\nOpen this URL to continue in your web browser: https://enterprise.example/login/device\n".utf8))
                    return .exited(0)
                })
                #expect(result.completion == .exited(0))
            }
        }
    }

    @Test("cancellation while help is blocked prevents login")
    func cancelledHelp() async throws {
        let host = try GitHubHostname("enterprise.example")
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            await GitHubAuthOperation.run(using: .init(executableURL: URL(fileURLWithPath: "/tmp/fake-gh"), version: "2.106.0"), hostname: host, onEvent: { _ in }, environment: [:], helpRun: { url, args, env, timeout in
                started.continuation.yield(())
                for await _ in gate.stream { break }
                return await fakeLoginHelp(url, args, env, timeout)
            }, run: { _, _, _, _, _, _ in Issue.record("unexpected login"); return .launchFailed })
        }
        for await _ in started.stream { break }
        task.cancel()
        gate.continuation.yield(())
        gate.continuation.finish()
        #expect(await task.value.completion == .cancelled)
    }

    @Test("production help cancellation terminates its process before login")
    func productionHelpCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("pid")
        let script = directory.appendingPathComponent("fake-gh")
        try "#!/bin/sh\necho $$ > \"$MARKER\"\nsleep 30 & wait\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let host = try GitHubHostname("enterprise.example")
        let task = Task {
            await GitHubAuthOperation.run(using: .init(executableURL: script, version: "2.106.0"), hostname: host,
                onEvent: { _ in }, environment: ["MARKER": marker.path], run: { _, _, _, _, _, _ in
                    Issue.record("unexpected login"); return .launchFailed
                })
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = try #require(Int32(String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        task.cancel()
        #expect(await task.value.completion == .cancelled)
        #expect(!ProcessLauncher.isGroupAlive(pid))
    }

    @Test("owned output is delivered before the child exits")
    func liveOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = directory.appendingPathComponent("gate")
        let received = directory.appendingPathComponent("received")
        let script = directory.appendingPathComponent("child.sh")
        try "printf 'hello\\n'\nwhile [ ! -e \"$GATE\" ]; do sleep 0.05; done\n".write(to: script, atomically: true, encoding: .utf8)
        let task = Task {
            await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: [script.path], environment: ["GATE": gate.path]) { _, data in
                if !data.isEmpty { FileManager.default.createFile(atPath: received.path, contents: nil) }
                return true
            }
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: received.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: received.path))
        FileManager.default.createFile(atPath: gate.path, contents: nil)
        #expect(await task.value == .exited(0))
    }

    @Test("output limit aborts a flooding child")
    func outputLimit() async {
        let outcome = await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "yes x"], environment: [:], timeout: 5, maximumOutputBytes: 65536) { _, _ in true }
        #expect(outcome == .outputLimitExceeded)
    }

    @Test("callback can synchronously cancel its own task")
    func callbackCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = directory.appendingPathComponent("gate")
        let pidFile = directory.appendingPathComponent("pid")
        let box = OwnedTaskBox()
        let task = Task {
            await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo $$ > \"$PIDFILE\"; sleep 30 & while [ ! -e \"$GATE\" ]; do sleep 0.05; done; echo ready; wait"],
                environment: ["GATE": gate.path, "PIDFILE": pidFile.path], timeout: 5) { _, _ in
                    box.cancel()
                    return false
                }
        }
        box.set(task)
        FileManager.default.createFile(atPath: gate.path, contents: nil)
        #expect(await task.value == .cancelled)
        let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        let group = try #require(pid)
        #expect(!ProcessLauncher.isGroupAlive(group))
    }

    @Test("inherited pipe writer is cleaned up after leader exit")
    func inheritedWriterDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let start = Date()
        let outcome = await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo $$ > \"$PIDFILE\"; sleep 30 & exit 0"],
            environment: ["PIDFILE": pidFile.path], timeout: 0.5) { _, _ in true }
        #expect(outcome == .deadlineExceeded)
        #expect(Date().timeIntervalSince(start) < 10)
        let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(!ProcessLauncher.isGroupAlive(try #require(pid)))
    }

    @Test("pre-cancelled owned task never executes command")
    func cancellationBeforeSpawn() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate.stream { break }
            return await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "touch \"$MARKER\""], environment: ["MARKER": marker.path]) { _, _ in true }
        }
        task.cancel()
        gate.continuation.yield(())
        gate.continuation.finish()
        #expect(await task.value == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("consumer stop cleans up the owned group")
    func consumerStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let outcome = await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo $$ > \"$PIDFILE\"; sleep 30 & echo unknown; wait"],
            environment: ["PIDFILE": pidFile.path], timeout: 5) { _, _ in false }
        #expect(outcome == .consumerStopped)
        let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(!ProcessLauncher.isGroupAlive(try #require(pid)))
    }

    @Test("cancellation terminates an owned leader and pipe-holding child")
    func cancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("pid")
        let childFile = directory.appendingPathComponent("child")
        let task = Task {
            await ProvisioningOwnedProcess.run(executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo $$ > \"$PIDFILE\"; sleep 30 & echo $! > \"$CHILDFILE\"; wait"],
                environment: ["PIDFILE": pidFile.path, "CHILDFILE": childFile.path]) { _, _ in true }
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: childFile.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        let group = try #require(pid)
        #expect(ProcessLauncher.isGroupAlive(group))
        task.cancel()
        #expect(await task.value == .cancelled)
        #expect(!ProcessLauncher.isGroupAlive(group))
    }
}
#endif
