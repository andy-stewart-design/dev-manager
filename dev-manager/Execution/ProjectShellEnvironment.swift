import Darwin
import Foundation

/// Only trusted project workloads use the user's environment. Keep login output
/// and the environment snapshot in memory, never in an output log or journal.
nonisolated enum ProjectShellEnvironment {
    static func current() async -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        return await capture(inherited: inherited, home: home, shellPath: loginShell() ?? inherited["SHELL"])
    }

    private static func loginShell() -> String? {
        var account = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        return buffer.withUnsafeMutableBufferPointer { buffer in
            guard getpwuid_r(getuid(), &account, buffer.baseAddress, buffer.count, &result) == 0,
                  result != nil, let shell = account.pw_shell else { return nil }
            return String(cString: shell)
        }
    }

    static func capture(inherited: [String: String], home: URL, shellPath: String?,
                        timeout: TimeInterval = 3) async -> [String: String] {
        var fallback = inherited
        fallback["HOME"] = home.path
        guard let shellPath, shellPath.hasPrefix("/"), !shellPath.contains("\0") else { return fallback }
        fallback["SHELL"] = shellPath

        // The login shell reads interactive startup files. Frame a NUL-delimited
        // snapshot so banners, shell diagnostics and multiline values can't be
        // mistaken for assignments. The command contains no user values.
        let frame = UUID().uuidString
        let dump = "printf '\\000\(frame)\\000'; /usr/bin/env -0 && printf '\\000\(frame)\\000'"
        let invocation = StructuredInvocation(executable: URL(fileURLWithPath: shellPath),
            arguments: ["-l", "-i", "-c", "exec /bin/sh -c \"\(dump)\""],
            folder: home, environment: fallback, stdoutCapture: .managedJSON)
        let result = await invocation.run(timeout: timeout)
        let marker = "\0" + frame + "\0"
        guard result.succeeded, !result.stdoutTruncated,
              let start = result.stdout.range(of: marker),
              let end = result.stdout[start.upperBound...].range(of: marker) else { return fallback }
        var captured: [String: String] = [:]
        for record in result.stdout[start.upperBound..<end.lowerBound].split(separator: "\0") {
            guard let split = record.firstIndex(of: "="), split != record.startIndex else { return fallback }
            captured[String(record[..<split])] = String(record[record.index(after: split)...])
        }
        guard !captured.isEmpty else { return fallback }
        captured["HOME"] = home.path
        return captured
    }
}
