import Darwin
import Foundation

nonisolated struct ProvisioningProcessResult: Sendable {
    let succeeded: Bool
    let stdout: String
    let stderr: String
    let terminationStatus: Int32
    let timedOut: Bool
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
    let cleanupUnconfirmed: Bool
    let cancelled: Bool
    /// True only after a successful spawn, even if the command was later killed.
    let didStart: Bool

    init(succeeded: Bool, stdout: String, stderr: String, terminationStatus: Int32, timedOut: Bool,
         stdoutTruncated: Bool = false, stderrTruncated: Bool = false, cancelled: Bool = false, cleanupUnconfirmed: Bool = false,
         didStart: Bool = false) {
        self.succeeded = succeeded && !cancelled && !cleanupUnconfirmed
        self.stdout = stdout; self.stderr = stderr; self.terminationStatus = terminationStatus
        self.cleanupUnconfirmed = cleanupUnconfirmed
        self.timedOut = timedOut; self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated; self.cancelled = cancelled
        self.didStart = didStart
    }
}

extension ProvisioningProcessResult {
    nonisolated func failureDescription(for command: String, timeout: TimeInterval) -> String {
        if timedOut {
            return "\(command) timed out after \(Int(timeout)) seconds"
        }
        let detail = stderr.firstNonEmptyLine ?? stdout.firstNonEmptyLine ?? "exit status \(terminationStatus)"
        return "\(command) failed: \(detail)"
    }
}

nonisolated private enum ProvisioningProcessError: LocalizedError, Sendable {
    case pipeFailed(String)
    case spawnFailed(String)

    nonisolated var errorDescription: String? {
        switch self {
        case let .pipeFailed(detail): return "Could not create provisioning output pipes: \(detail)"
        case let .spawnFailed(detail): return "Could not launch the provisioning command: \(detail)"
        }
    }
}

nonisolated enum ProvisioningStdoutCapture: Sendable {
    case diagnosticTail
    case managedJSON

    static let managedJSONLimit = 4 * 1024 * 1024
}

/// Synchronous delivery on the pipe drain workers, serialized across streams.
/// The callback must return promptly; don't enqueue a separate actor task per chunk.
typealias ProvisioningOutputCallback = @Sendable (ProvisioningOwnedProcess.Stream, Data) -> Void

nonisolated private final class ProvisioningOutputRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let callback: ProvisioningOutputCallback

    init(_ callback: @escaping ProvisioningOutputCallback) { self.callback = callback }

    func append(_ data: Data, stream: ProvisioningOwnedProcess.Stream) {
        lock.lock(); defer { lock.unlock() }
        callback(stream, data)
    }
}

nonisolated private final class ProvisioningOutputCollector: @unchecked Sendable {
    private static let maximumBytes = 12_000
    private let lock = NSLock()
    private let streaming: ProvisioningStreamingState?
    private let stdoutCapture: ProvisioningStdoutCapture

    init(streaming: ProvisioningStreamingState?, stdoutCapture: ProvisioningStdoutCapture) {
        self.streaming = streaming
        self.stdoutCapture = stdoutCapture
    }
    private var stdoutStorage = Data()
    private var stderrStorage = Data()
    private var stdoutTruncated = false
    private var stderrTruncated = false

    var snapshot: (stdout: String, stderr: String, stdoutTruncated: Bool, stderrTruncated: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (decodeTail(stdoutStorage, truncated: stdoutTruncated), decodeTail(stderrStorage, truncated: stderrTruncated), stdoutTruncated, stderrTruncated)
    }

    private func decodeTail(_ data: Data, truncated: Bool) -> String {
        let bytes = truncated ? data.drop(while: { $0 & 0xC0 == 0x80 }) : data[...]
        return String(decoding: bytes, as: UTF8.self)
    }

    func append(_ data: Data, stream: OutputStream) {
        if let streaming {
            streaming.append(data, stream: stream == .stdout ? .stdout : .stderr)
            return
        }
        lock.lock(); defer { lock.unlock() }
        switch stream {
        case .stdout:
            switch stdoutCapture {
            case .diagnosticTail:
                appendTail(data, to: &stdoutStorage, truncated: &stdoutTruncated)
            case .managedJSON:
                // Keep the whole document or none of it. Continue draining on overflow.
                guard !stdoutTruncated else { return }
                if data.count <= ProvisioningStdoutCapture.managedJSONLimit - stdoutStorage.count {
                    stdoutStorage.append(data)
                } else {
                    stdoutTruncated = true
                    stdoutStorage = Data()
                }
            }
        case .stderr: appendTail(data, to: &stderrStorage, truncated: &stderrTruncated)
        }
    }

    private func appendTail(_ data: Data, to storage: inout Data, truncated: inout Bool) {
        storage.append(data)
        if storage.count > Self.maximumBytes {
            truncated = true
            storage = Data(storage.suffix(Self.maximumBytes))
        }
    }

    enum OutputStream {
        case stdout
        case stderr
    }
}

nonisolated private final class ProvisioningDrainCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

nonisolated enum ProvisioningCommandRunner {
    /// The timeout is an internal injection point for deterministic DEBUG tests. Production
    /// checks use the eight-second policy; installers use their separate fifteen-minute policy.
    nonisolated static func run(
        _ executableURL: URL,
        arguments: [String],
        environment: [String: String] = [:],
        timeout: TimeInterval = ProvisioningConfiguration.commandTimeout
    ) async -> ProvisioningProcessResult {
        let mergedEnvironment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runSynchronously(
                    executableURL: executableURL,
                    arguments: arguments,
                    environment: mergedEnvironment,
                    label: nil,
                    timeout: timeout
                ))
            }
        }
    }

    nonisolated static func runCancellable(
        _ executableURL: URL, arguments: [String], environment: [String: String] = [:],
        timeout: TimeInterval? = ProvisioningConfiguration.commandTimeout,
        isolatedWorkingDirectory: URL? = nil,
        stdoutCapture: ProvisioningStdoutCapture = .diagnosticTail,
        target: WorkspaceScope.Directory.Identity? = nil,
        terminalInput: ProvisioningTerminalInput? = nil,
        onOutput: ProvisioningOutputCallback? = nil
    ) async -> ProvisioningProcessResult {
        let state = ProvisioningDrainCancellation()
        let childEnvironment = isolatedWorkingDirectory == nil
            ? ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            : environment
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runSynchronously(
                        executableURL: executableURL, arguments: arguments, environment: childEnvironment,
                        label: nil, timeout: timeout, commandCancellation: state,
                        workingDirectory: isolatedWorkingDirectory, stdoutCapture: stdoutCapture,
                        target: target, terminalInput: terminalInput, outputRelay: onOutput.map(ProvisioningOutputRelay.init)))
                }
            }
        } onCancel: { state.cancel() }
    }

    nonisolated static func runInstallProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        label: String
    ) async -> ProvisioningProcessResult {
        let mergedEnvironment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runSynchronously(
                    executableURL: executableURL,
                    arguments: arguments,
                    environment: mergedEnvironment,
                    label: label,
                    timeout: ProvisioningConfiguration.installTimeout
                ))
            }
        }
    }

    private nonisolated static func runSynchronously(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        label: String?,
        timeout: TimeInterval?,
        streaming: ProvisioningStreamingState? = nil,
        commandCancellation: ProvisioningDrainCancellation? = nil,
        workingDirectory: URL? = nil,
        stdoutCapture: ProvisioningStdoutCapture = .diagnosticTail,
        target: WorkspaceScope.Directory.Identity? = nil,
        terminalInput: ProvisioningTerminalInput? = nil,
        outputRelay: ProvisioningOutputRelay? = nil
    ) -> ProvisioningProcessResult {
        if commandCancellation?.isCancelled == true {
            return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: -1, timedOut: false, cancelled: true)
        }
        let spawned: ProvisioningSpawn
        do {
            spawned = try spawnProcess(
                executableURL: executableURL,
                arguments: arguments,
                environment: environment,
                workingDirectory: workingDirectory, target: target, terminal: terminalInput != nil
            )
        } catch {
            return ProvisioningProcessResult(
                succeeded: false,
                stdout: "",
                stderr: streaming == nil ? (label.map { "\($0): \(error.localizedDescription)" } ?? error.localizedDescription) : "",
                terminationStatus: -1,
                timedOut: false
            )
        }

        let collector = ProvisioningOutputCollector(streaming: streaming, stdoutCapture: stdoutCapture)
        let cancellation = ProvisioningDrainCancellation()
        let drains = DispatchGroup()
        terminalInput?.attach(spawned.stdout)
        drains.enter()
        DispatchQueue.global(qos: .utility).async {
            drain(spawned.stdout, into: collector, stream: .stdout, cancellation: cancellation,
                  outputRelay: outputRelay, terminalInput: terminalInput)
            drains.leave()
        }
        if let stderr = spawned.stderr {
            drains.enter()
            DispatchQueue.global(qos: .utility).async {
                drain(stderr, into: collector, stream: .stderr, cancellation: cancellation, outputRelay: outputRelay)
                drains.leave()
            }
        }

        let deadline = timeout.map { ProcessInfo.processInfo.systemUptime + max(0, $0) }
        var leaderExited = false
        var outputCollected = false
        // Without a deadline, never wait indefinitely for inherited writers after
        // the leader exits. Clean the group, then do a bounded final drain.
        while deadline.map({ ProcessInfo.processInfo.systemUptime < $0 }) ?? true {
            if streaming?.reason != nil || commandCancellation?.isCancelled == true { break }
            if !leaderExited { leaderExited = hasObservedExit(spawned.processID) }
            outputCollected = drains.wait(timeout: .now()) == .success
            if leaderExited && (outputCollected || deadline == nil || terminalInput != nil) { break }
            usleep(20_000)
        }
        if !leaderExited { leaderExited = hasObservedExit(spawned.processID) }
        outputCollected = drains.wait(timeout: .now()) == .success

        terminalInput?.detach()
        var timedOut = deadline != nil && (!leaderExited || (!outputCollected && terminalInput == nil))
            && commandCancellation?.isCancelled != true
        if timedOut && streaming == nil {
            collector.append(Data("\nTimed out; terminating the provisioning process group.\n".utf8), stream: .stderr)
        }

        // Cleanup is always finite. On the timeout path it also closes descendants' inherited
        // pipe writers, allowing the drain workers to finish and preserving whatever tail exists.
        // The process-group cleanup is intentionally scoped to this spawned group; a detached
        // setsid descendant is not tracked or chased. Drain cancellation still bounds capture
        // even if such a process retains an inherited pipe writer.
        let groupWasClean = cleanupProcessGroup(
            processID: spawned.processID,
            grace: ProvisioningConfiguration.processCleanupGrace
        )
        if !groupWasClean {
            if streaming == nil && commandCancellation == nil { timedOut = true }
            streaming?.cleanupFailed()
        }

        if !outputCollected {
            if drains.wait(timeout: .now() + ProvisioningConfiguration.processCleanupGrace) == .success {
                outputCollected = true
            } else {
                cancellation.cancel()
                _ = drains.wait(timeout: .now() + ProvisioningConfiguration.processDrainCancellationGrace)
            }
        }
        if !outputCollected && deadline != nil && commandCancellation?.isCancelled != true { timedOut = true }

        guard let status = reapProcess(
            spawned.processID,
            timeout: ProvisioningConfiguration.processCleanupGrace
        ) else {
            if streaming == nil && commandCancellation == nil { timedOut = true }
            streaming?.cleanupFailed()
            let output = collector.snapshot
            return ProvisioningProcessResult(
                succeeded: false,
                stdout: output.stdout,
                stderr: output.stderr,
                terminationStatus: -1,
                timedOut: timedOut, stdoutTruncated: output.stdoutTruncated, stderrTruncated: output.stderrTruncated, cancelled: commandCancellation?.isCancelled == true,
                cleanupUnconfirmed: true, didStart: true
            )
        }

        // A clean owned group is not enough for an isolated probe if we had to
        // abandon its drains. A detached writer may still be using the private context.
        // outputCollected stays false even if the drain workers exit after cancellation.
        let cleanupUnconfirmed = !groupWasClean || ((workingDirectory != nil || terminalInput != nil) && !outputCollected)
        let terminationStatus = exitCode(status)
        let output = collector.snapshot
        return ProvisioningProcessResult(
            succeeded: !timedOut && outputCollected && groupWasClean && terminationStatus == 0
                && (stdoutCapture != .managedJSON || !output.stdoutTruncated),
            stdout: output.stdout,
            stderr: output.stderr,
            terminationStatus: terminationStatus,
            timedOut: timedOut, stdoutTruncated: output.stdoutTruncated, stderrTruncated: output.stderrTruncated, cancelled: commandCancellation?.isCancelled == true,
            cleanupUnconfirmed: cleanupUnconfirmed, didStart: true
        )
    }

    nonisolated static func runOwned(
        executableURL: URL, arguments: [String], environment: [String: String],
        timeout: TimeInterval, state: ProvisioningStreamingState
    ) async -> ProvisioningOwnedProcess.Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    if state.reason != nil {
                        continuation.resume(returning: state.reason ?? .cancelled)
                        return
                    }
                    let result = runSynchronously(executableURL: executableURL, arguments: arguments,
                                                  environment: environment, label: nil, timeout: timeout,
                                                  streaming: state)
                    let outcome = state.reason ?? (result.timedOut ? .deadlineExceeded :
                        (result.terminationStatus == -1 ? .launchFailed : .exited(result.terminationStatus)))
                    continuation.resume(returning: outcome)
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private nonisolated struct ProvisioningSpawn: Sendable {
        let processID: Int32
        let stdout: Int32
        let stderr: Int32?
    }

    private nonisolated static func spawnProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL?,
        target: WorkspaceScope.Directory.Identity?,
        terminal: Bool
    ) throws -> ProvisioningSpawn {
        var descriptors: [Int32] = []
        defer { descriptors.forEach { close($0) } }
        let stdin: Int32, stdout: Int32, stderr: Int32
        let stdoutRead: Int32, stderrRead: Int32?
        if terminal {
            let (master, slave) = try makeTerminal()
            descriptors += [master, slave]
            (stdin, stdout, stderr) = (slave, slave, slave)
            (stdoutRead, stderrRead) = (master, nil)
        } else {
            let stdoutPipe = try makePipe()
            descriptors += [stdoutPipe.read, stdoutPipe.write]
            let stderrPipe = try makePipe()
            descriptors += [stderrPipe.read, stderrPipe.write]
            let null = open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard null >= 0 else {
                throw ProvisioningProcessError.spawnFailed("/dev/null: \(String(cString: strerror(errno)))")
            }
            do { stdin = try normalizeDescriptor(null) }
            catch { close(null); throw error }
            descriptors.append(stdin)
            (stdout, stderr) = (stdoutPipe.write, stderrPipe.write)
            (stdoutRead, stderrRead) = (stdoutPipe.read, stderrPipe.read)
        }

        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw ProvisioningProcessError.spawnFailed("could not initialize file actions")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw ProvisioningProcessError.spawnFailed("could not initialize process-group attributes")
        }
        defer { posix_spawnattr_destroy(&attributes) }

        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdin, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO) == 0,
              descriptors.allSatisfy({ posix_spawn_file_actions_addclose(&actions, $0) == 0 }) else {
            throw ProvisioningProcessError.spawnFailed("could not configure the provisioning process group or streams")
        }

        let commandArguments = [executableURL.path] + arguments
        var argv = commandArguments.map { strdup($0) }
        argv.append(nil)
        defer { argv.compactMap { $0 }.forEach { free($0) } }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer { envp.compactMap { $0 }.forEach { free($0) } }

        var processID: pid_t = 0
        guard setNonBlocking(stdoutRead), stderrRead.map(setNonBlocking) ?? true else {
            throw ProvisioningProcessError.spawnFailed("could not configure nonblocking output streams")
        }

        var folderFD: Int32 = -1
        defer { if folderFD >= 0 { close(folderFD) } }
        if let target {
            guard let workingDirectory else { throw WorkspaceLeaseError.changed }
            let opened = open(workingDirectory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard opened >= 0 else { throw WorkspaceLeaseError.changed }
            do { folderFD = try normalizeDescriptor(opened) }
            catch { close(opened); throw error }
            var info = stat()
            guard fstat(folderFD, &info) == 0, info.st_dev == target.device, info.st_ino == target.inode else {
                throw WorkspaceLeaseError.changed
            }
            let status: Int32
            if #available(macOS 26, *) {
                status = posix_spawn_file_actions_addfchdir(&actions, folderFD)
            } else {
                status = posix_spawn_file_actions_addfchdir_np(&actions, folderFD)
            }
            guard status == 0 else { throw WorkspaceLeaseError.changed }
        } else if let workingDirectory, posix_spawn_file_actions_addchdir_np(&actions, workingDirectory.path) != 0 {
            throw ProvisioningProcessError.spawnFailed("could not set the provisioning working directory")
        }

        let result = argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(
                    &processID,
                    executableURL.path,
                    &actions,
                    &attributes,
                    argvBuffer.baseAddress,
                    envBuffer.baseAddress
                )
            }
        }
        guard result == 0 else {
            throw ProvisioningProcessError.spawnFailed(String(cString: strerror(result)))
        }
        descriptors.removeAll { $0 == stdoutRead || $0 == stderrRead }
        return ProvisioningSpawn(processID: processID, stdout: stdoutRead, stderr: stderrRead)
    }

    private nonisolated static func makeTerminal() throws -> (Int32, Int32) {
        var master: Int32 = -1, slave: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            throw ProvisioningProcessError.spawnFailed("could not open terminal: \(String(cString: strerror(errno)))")
        }
        do {
            master = try normalizeDescriptor(master)
            slave = try normalizeDescriptor(slave)
            var settings = termios()
            guard fcntl(master, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(slave, F_SETFD, FD_CLOEXEC) == 0,
                  tcgetattr(slave, &settings) == 0 else {
                throw ProvisioningProcessError.spawnFailed("could not configure terminal descriptors")
            }
            // Start with canonical line input but never let the terminal echo it.
            // Node/readline may switch to raw mode to read keys and escape sequences.
            settings.c_lflag &= ~tcflag_t(ECHO | ECHONL)
            guard tcsetattr(slave, TCSANOW, &settings) == 0 else {
                throw ProvisioningProcessError.spawnFailed("could not disable terminal echo")
            }
            return (master, slave)
        } catch {
            close(master); close(slave)
            throw error
        }
    }

    private nonisolated static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else {
            throw ProvisioningProcessError.pipeFailed(String(cString: strerror(errno)))
        }
        do {
            fds[0] = try normalizeDescriptor(fds[0])
            fds[1] = try normalizeDescriptor(fds[1])
            return (fds[0], fds[1])
        } catch {
            if fds[0] >= 0 { close(fds[0]) }
            if fds[1] >= 0 { close(fds[1]) }
            throw error
        }
    }

    private nonisolated static func normalizeDescriptor(_ descriptor: Int32) throws -> Int32 {
        guard descriptor < 3 else { return descriptor }
        let replacement = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard replacement >= 0 else {
            throw ProvisioningProcessError.pipeFailed("could not protect file descriptor: \(String(cString: strerror(errno)))")
        }
        close(descriptor)
        return replacement
    }

    private nonisolated static func setNonBlocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0 else { return false }
        return fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }

    private nonisolated static func hasObservedExit(_ processID: Int32) -> Bool {
        var info = siginfo_t()
        while true {
            let result = waitid(P_PID, id_t(processID), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 { return info.si_pid != 0 }
            if errno == EINTR { continue }
            return false
        }
    }

    private nonisolated static func cleanupProcessGroup(processID: Int32, grace: TimeInterval) -> Bool {
        // dm_group_has_non_zombie_members intentionally excludes its leader. Keep the
        // owned leader as the group anchor until it is dead, otherwise a timed-out
        // leader with no children would receive no signal and cleanup could claim success.
        let hasLiveOwnedProcess = {
            hasLiveLeader(processID: processID) || dm_group_has_non_zombie_members(processID, processID) != 0
        }
        guard hasLiveOwnedProcess() else { return true }
        _ = kill(-processID, SIGTERM)
        let termDeadline = ProcessInfo.processInfo.systemUptime + grace
        while hasLiveOwnedProcess() && ProcessInfo.processInfo.systemUptime < termDeadline { usleep(50_000) }
        if hasLiveOwnedProcess() {
            _ = kill(-processID, SIGKILL)
            let killDeadline = ProcessInfo.processInfo.systemUptime + grace
            while hasLiveOwnedProcess() && ProcessInfo.processInfo.systemUptime < killDeadline { usleep(50_000) }
        }
        return !hasLiveOwnedProcess()
    }

    private nonisolated static func hasLiveLeader(processID: Int32) -> Bool {
        var groupID: pid_t = 0
        var startSeconds: UInt64 = 0
        var startMicroseconds: UInt32 = 0
        // A negative inspection result is conservatively live/unknown: cleanup must
        // not return success while ownership of the unreaped leader is uncertain.
        return dm_process_identity(
            processID,
            &groupID,
            &startSeconds,
            &startMicroseconds
        ) != 0
    }

    private nonisolated static func reapProcess(_ processID: Int32, timeout: TimeInterval) -> Int32? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var status: Int32 = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            let result = waitpid(processID, &status, WNOHANG)
            if result == processID { return status }
            if result < 0, errno != EINTR { return nil }
            usleep(50_000)
        }
        return nil
    }

    private nonisolated static func exitCode(_ status: Int32) -> Int32 {
        (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
    }

    private nonisolated static func drain(
        _ descriptor: Int32,
        into collector: ProvisioningOutputCollector,
        stream: ProvisioningOutputCollector.OutputStream,
        cancellation: ProvisioningDrainCancellation,
        outputRelay: ProvisioningOutputRelay?,
        terminalInput: ProvisioningTerminalInput? = nil
    ) {
        defer { terminalInput?.detach(); close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !cancellation.isCancelled {
            var pollDescriptor = pollfd(
                fd: descriptor,
                events: Int16(POLLIN | POLLHUP | POLLERR),
                revents: 0
            )
            let pollResult = poll(&pollDescriptor, 1, 100)
            if pollResult < 0 {
                if errno == EINTR { continue }
                return
            }
            guard pollResult > 0 else { continue }

            while !cancellation.isCancelled {
                let count = read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    let data = Data(buffer.prefix(count))
                    collector.append(data, stream: stream)
                    outputRelay?.append(data, stream: stream == .stdout ? .stdout : .stderr)
                    continue
                }
                if count == 0 { return }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                return
            }
        }
    }
}
