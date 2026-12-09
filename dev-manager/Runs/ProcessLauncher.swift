import Darwin
import Foundation

nonisolated struct SpawnedProcess: Sendable {
    let processID: Int32
    let processGroupID: Int32
    let stdout: FileHandle
    let stderr: FileHandle
    let ready: FileHandle?
    let startTime: RunJournalEntry.ProcessStartTime
}

nonisolated struct ProcessIdentity: Sendable {
    let processID: Int32
    let processGroupID: Int32
    let startTime: RunJournalEntry.ProcessStartTime
}

nonisolated struct ProcessExit: Sendable {
    let status: Int32
    var exitCode: Int32? {
        if (status & 0x7f) == 0 { return (status >> 8) & 0xff }
        return nil
    }
    var signal: Int32? {
        let value = status & 0x7f
        return value == 0 ? nil : value
    }
}

enum ProcessLauncherError: LocalizedError, Sendable {
    case pipeFailed(String)
    case spawnFailed(String)
    case processGroupUnavailable
    case ownershipObservationFailed(String)

    var errorDescription: String? {
        switch self {
        case let .pipeFailed(message): return "Could not create command output pipes: \(message)"
        case let .spawnFailed(message): return "Could not launch the command: \(message)"
        case .processGroupUnavailable:
            return "Dev Manager could not establish a dedicated process group for this run. The command was not accepted."
        case let .ownershipObservationFailed(message):
            return "Dev Manager could not verify owned process cleanup: \(message)"
        }
    }
}

enum ReadyResult: Sendable {
    case ready
    case closed
    case timedOut
}

enum ProcessLauncher {
    private nonisolated static let minimumDescriptor = Int32(3)

    nonisolated static func spawn(shell: ShellEnvironment, folder: URL, command: String,
                                  target: WorkspaceScope.Directory.Identity? = nil) throws -> SpawnedProcess {
        try spawn(folder: folder, executable: shell.shellURL, environment: shell.environment,
                  customCommand: command, arguments: [], target: target)
    }

    nonisolated static func spawn(_ invocation: StructuredInvocation,
                                  target: WorkspaceScope.Directory.Identity? = nil) throws -> SpawnedProcess {
        guard invocation.isValid else { throw ProcessLauncherError.spawnFailed("invalid structured invocation") }
        return try spawn(folder: invocation.folder, executable: invocation.executable,
                         environment: invocation.environment, customCommand: nil, arguments: invocation.arguments,
                         target: target)
    }

    private nonisolated static func spawn(folder: URL, executable: URL, environment: [String: String],
                                         customCommand: String?, arguments literalArguments: [String],
                                         target: WorkspaceScope.Directory.Identity?) throws -> SpawnedProcess {
        var transferReaders = false
        let stdout = try makePipe()
        defer { close(stdout.write); if !transferReaders { close(stdout.read) } }
        let stderr = try makePipe()
        defer { close(stderr.write); if !transferReaders { close(stderr.read) } }
        let ready = try customCommand.map { _ in try makePipe() }
        defer { if let ready { close(ready.write); if !transferReaders { close(ready.read) } } }

        let openedStdin = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard openedStdin >= 0 else { throw ProcessLauncherError.pipeFailed("/dev/null: \(String(cString: strerror(errno)))") }
        let stdin = try normalizeDescriptor(openedStdin)
        defer { close(stdin) }

        var folderFD: Int32 = -1
        defer { if folderFD >= 0 { close(folderFD) } }
        if let target {
            let openedFolder = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard openedFolder >= 0 else { throw WorkspaceLeaseError.changed }
            folderFD = try normalizeDescriptor(openedFolder)
            var info = stat()
            guard fstat(folderFD, &info) == 0,
                  info.st_dev == target.device, info.st_ino == target.inode else { throw WorkspaceLeaseError.changed }
        }

        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw ProcessLauncherError.spawnFailed("could not initialize file actions")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw ProcessLauncherError.spawnFailed("could not initialize spawn attributes")
        }
        defer { posix_spawnattr_destroy(&attributes) }

        let groupFlags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_RESETIDS | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        guard posix_spawnattr_setflags(&attributes, groupFlags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw ProcessLauncherError.spawnFailed("could not configure process-group ownership")
        }
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        guard posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0,
              posix_spawnattr_setsigmask(&attributes, &emptyMask) == 0 else {
            throw ProcessLauncherError.spawnFailed("could not reset inherited signal state")
        }

        let chdirResult: Int32
        if folderFD < 0 {
            chdirResult = posix_spawn_file_actions_addchdir_np(&actions, folder.path)
        } else if #available(macOS 26, *) {
            chdirResult = posix_spawn_file_actions_addfchdir(&actions, folderFD)
        } else {
            chdirResult = posix_spawn_file_actions_addfchdir_np(&actions, folderFD)
        }
        guard chdirResult == 0,
              posix_spawn_file_actions_adddup2(&actions, stdin, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout.write, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr.write, STDERR_FILENO) == 0 else {
            throw ProcessLauncherError.spawnFailed("could not configure the project directory or output streams")
        }

        var handshakeSource: Int32 = -1
        defer { if handshakeSource >= 0 { close(handshakeSource) } }
        let arguments: [String]
        if let customCommand, let ready {
            // Give only Custom zsh a private inherited readiness descriptor.
            let maximum = max(stdin, folderFD, stdout.read, stdout.write, stderr.read, stderr.write, ready.read, ready.write)
            handshakeSource = fcntl(ready.write, F_DUPFD_CLOEXEC, maximum + 1)
            let fd = handshakeSource + 1
            guard handshakeSource >= 0, posix_spawn_file_actions_adddup2(&actions, handshakeSource, fd) == 0 else {
                throw ProcessLauncherError.spawnFailed("could not reserve shell readiness descriptor")
            }
            // Keep the command positional: startup files cannot replace it via the environment.
            let script = "setopt no_monitor; print -nu \(fd) -- READY; _dev_manager_ready_fd=\(fd); exec {_dev_manager_ready_fd}>&-; unset _dev_manager_ready_fd; eval -- \"$1\""
            arguments = [executable.path, "-l", "-i", "-c", script, "--", customCommand]
        } else {
            arguments = [executable.path] + literalArguments
        }
        let sources = [stdin, folderFD, stdout.read, stdout.write, stderr.read, stderr.write,
                       ready?.read ?? -1, ready?.write ?? -1, handshakeSource]
        for fd in sources where fd >= 0 {
            guard posix_spawn_file_actions_addclose(&actions, fd) == 0 else {
                throw ProcessLauncherError.spawnFailed("could not close a private launch descriptor")
            }
        }
        var argv = arguments.map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            argv.compactMap { $0 }.forEach { free($0) }
            envp.compactMap { $0 }.forEach { free($0) }
        }
        guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else {
            throw ProcessLauncherError.spawnFailed("could not allocate launch arguments")
        }
        argv.append(nil)
        envp.append(nil)

        var child: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(&child, executable.path, &actions, &attributes, argvBuffer.baseAddress, envBuffer.baseAddress)
            }
        }
        guard result == 0 else { throw ProcessLauncherError.spawnFailed(String(cString: strerror(result))) }

        var currentGroup: pid_t = 0
        var startSeconds: UInt64 = 0
        var startMicros: UInt32 = 0
        // Keep the direct child unreaped through cleanup. Accept a zombie here so
        // a fast script still hands its output and real exit status to supervision.
        guard dm_created_process_identity(child, &currentGroup, &startSeconds, &startMicros) == 1,
              currentGroup == child else {
            // Only this unreaped child can be signaled without the full identity.
            _ = terminateAndReapCreatedChild(child)
            throw ProcessLauncherError.ownershipObservationFailed("the created launcher process-group identity could not be verified")
        }

        transferReaders = true
        return SpawnedProcess(
            processID: child,
            processGroupID: child,
            stdout: FileHandle(fileDescriptor: stdout.read, closeOnDealloc: true),
            stderr: FileHandle(fileDescriptor: stderr.read, closeOnDealloc: true),
            ready: ready.map { FileHandle(fileDescriptor: $0.read, closeOnDealloc: true) },
            startTime: RunJournalEntry.ProcessStartTime(seconds: startSeconds, microseconds: startMicros)
        )
    }

    nonisolated static func waitForExitObservation(processID: Int32) -> Result<Void, Error> {
        var info = siginfo_t()
        while true {
            let result = waitid(P_PID, id_t(processID), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0, info.si_pid != 0 { return .success(()) }
            if result < 0 {
                if errno == EINTR { continue }
                return .failure(ProcessLauncherError.ownershipObservationFailed("waitid failed: \(String(cString: strerror(errno)))"))
            }
            usleep(50_000)
        }
    }

    nonisolated static func waitForReady(_ handle: FileHandle, timeout: TimeInterval) -> ReadyResult {
        let fd = handle.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var byte = UInt8.zero
        while !Task.isCancelled && Date() < deadline {
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let waitMilliseconds = Int32(max(1, min(100, Int((deadline.timeIntervalSinceNow * 1000).rounded(.up)))))
            let result = poll(&pollFD, 1, waitMilliseconds)
            if result < 0 {
                if errno == EINTR { continue }
                return .closed
            }
            guard result > 0 else { continue }
            let readResult = read(fd, &byte, 1)
            if readResult == 1 { return byte == 82 ? .ready : .closed }
            if readResult == 0 { return .closed }
            if errno != EINTR { return .closed }
        }
        return .timedOut
    }

    nonisolated static func stop(identity: ProcessIdentity) -> StopResult {
        let groupID = identity.processGroupID
        if let error = ownershipError(groupID: groupID, leaderID: identity.processID) {
            return StopResult(groupGone: false, exit: nil, error: error)
        }
        let leaderExited = hasObservedExit(processID: identity.processID)
        guard leaderExited || matches(identity) || hasObservedExit(processID: identity.processID) else {
            return StopResult(groupGone: false, exit: nil, error: "The owned launcher identity no longer matches; no signal was sent.")
        }
        guard stopGroup(identity: identity, leaderID: leaderExited ? identity.processID : -1) else {
            return StopResult(groupGone: false, exit: nil, error: "Owned process group \(groupID) did not disappear after the finite SIGINT/SIGTERM/SIGKILL escalation. Ownership is retained; no unrelated process was signaled.")
        }
        guard let exit = reap(processID: identity.processID) else {
            return StopResult(groupGone: false, exit: nil, error: "The owned launcher could not be reaped after cleanup; ownership is retained.")
        }
        return StopResult(groupGone: true, exit: exit, error: nil)
    }

    nonisolated static func isGroupAlive(_ groupID: Int32) -> Bool {
        hasNonZombieMembers(groupID: groupID, leaderID: groupID)
    }

    private nonisolated static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else {
            throw ProcessLauncherError.pipeFailed(String(cString: strerror(errno)))
        }
        var normalizedRead: Int32 = -1
        var normalizedWrite: Int32 = -1
        do {
            normalizedRead = try normalizeDescriptor(fds[0])
            normalizedWrite = try normalizeDescriptor(fds[1])
            return (normalizedRead, normalizedWrite)
        } catch {
            if fds[0] >= 0 { close(fds[0]) }
            if fds[1] >= 0 { close(fds[1]) }
            if normalizedRead >= 0 && normalizedRead != fds[0] { close(normalizedRead) }
            if normalizedWrite >= 0 && normalizedWrite != fds[1] && normalizedWrite != normalizedRead { close(normalizedWrite) }
            throw error
        }
    }

    private nonisolated static func normalizeDescriptor(_ fd: Int32) throws -> Int32 {
        if fd >= minimumDescriptor { return fd }
        let replacement = fcntl(fd, F_DUPFD_CLOEXEC, minimumDescriptor)
        close(fd)
        guard replacement >= 0 else {
            throw ProcessLauncherError.pipeFailed("could not protect file descriptor: \(String(cString: strerror(errno)))")
        }
        return replacement
    }

    private nonisolated static func terminateAndReapCreatedChild(_ processID: Int32) -> Bool {
        _ = kill(processID, SIGKILL)
        var status: Int32 = 0
        while waitpid(processID, &status, 0) < 0 {
            if errno == EINTR { continue }
            return false
        }
        return true
    }

    private nonisolated static func hasObservedExit(processID: Int32) -> Bool {
        var info = siginfo_t()
        while true {
            let result = waitid(P_PID, id_t(processID), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 { return info.si_pid != 0 }
            if errno == EINTR { continue }
            return false
        }
    }

    private nonisolated static func reap(processID: Int32) -> ProcessExit? {
        var status: Int32 = 0
        while true {
            let result = waitpid(processID, &status, 0)
            if result == processID { return ProcessExit(status: status) }
            if result < 0, errno == EINTR { continue }
            return nil
        }
    }

    private nonisolated static func ownershipError(groupID: Int32, leaderID: Int32) -> String? {
        let result = dm_group_has_non_zombie_members(groupID, leaderID)
        guard result < 0 else { return nil }
        let code = Int32(-result)
        return ProcessLauncherError.ownershipObservationFailed("process-group inspection failed: \(String(cString: strerror(code)))").localizedDescription
    }

    private nonisolated static func hasNonZombieMembers(groupID: Int32, leaderID: Int32) -> Bool {
        // Inspection failure is conservatively treated as live/unknown. This prevents
        // a signal after the owned identity can no longer be verified.
        dm_group_has_non_zombie_members(groupID, leaderID) != 0
    }

    private nonisolated static func stopGroup(identity: ProcessIdentity, leaderID: Int32) -> Bool {
        let groupID = identity.processGroupID
        if hasNonZombieMembers(groupID: groupID, leaderID: leaderID) {
            if send(signal: SIGINT, to: identity, leaderID: leaderID), waitUntilGone(groupID: groupID, leaderID: leaderID, timeout: 3.0) == false {
                if send(signal: SIGTERM, to: identity, leaderID: leaderID), waitUntilGone(groupID: groupID, leaderID: leaderID, timeout: 2.0) == false {
                    if send(signal: SIGKILL, to: identity, leaderID: leaderID), waitUntilGone(groupID: groupID, leaderID: leaderID, timeout: 1.0) == false {
                        return false
                    }
                }
            }
        }
        return !hasNonZombieMembers(groupID: groupID, leaderID: leaderID)
    }

    private nonisolated static func send(signal: Int32, to identity: ProcessIdentity, leaderID: Int32) -> Bool {
        let groupID = identity.processGroupID
        let members = dm_group_has_non_zombie_members(groupID, leaderID)
        if members == 0 { return true }
        // macOS can stop exposing a zombie's start time. A WNOWAIT observation
        // proves this is still our unreaped direct child, reserving its already
        // verified group ID. A live leader instead needs the full identity match.
        guard members > 0, matches(identity) || hasObservedExit(processID: identity.processID) else { return false }
        return kill(-groupID, signal) == 0 || errno == ESRCH
    }

    private nonisolated static func matches(_ identity: ProcessIdentity) -> Bool {
        var observedGroup: pid_t = 0
        var seconds: UInt64 = 0
        var micros: UInt32 = 0
        return identity.processGroupID == identity.processID &&
            dm_created_process_identity(identity.processID, &observedGroup, &seconds, &micros) == 1 &&
            observedGroup == identity.processGroupID && seconds == identity.startTime.seconds && micros == identity.startTime.microseconds
    }

    private nonisolated static func waitUntilGone(groupID: Int32, leaderID: Int32, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if !hasNonZombieMembers(groupID: groupID, leaderID: leaderID) { return true }
            usleep(50_000)
        } while Date() < deadline
        return !hasNonZombieMembers(groupID: groupID, leaderID: leaderID)
    }
}

nonisolated struct StopResult: Sendable {
    let groupGone: Bool
    let exit: ProcessExit?
    let error: String?
}
