import Darwin
import Foundation

nonisolated struct SpawnedProcess: Sendable {
    let processID: Int32
    let processGroupID: Int32
    let stdout: FileHandle
    let stderr: FileHandle
    let startTime: RunJournalEntry.ProcessStartTime
}

nonisolated struct ProcessIdentity: Sendable {
    let processID: Int32
    let processGroupID: Int32
    let startTime: RunJournalEntry.ProcessStartTime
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

enum ProcessLauncher {
    nonisolated static func spawn(_ invocation: StructuredInvocation,
                                  target: WorkspaceScope.Directory.Identity? = nil) throws -> SpawnedProcess {
        guard invocation.isValid else { throw ProcessLauncherError.spawnFailed("invalid structured invocation") }
        let descriptors = LaunchDescriptors(pipeFailure: ProcessLauncherError.pipeFailed)
        let spawn = ProcessSpawn(descriptors: descriptors, failure: ProcessLauncherError.spawnFailed)
        return try descriptors.withOutputPipes(nullFailure: ProcessLauncherError.pipeFailed) { pipes in
            let child = try spawn.start(executable: invocation.executable, arguments: invocation.arguments,
                                        environment: invocation.environment, workingDirectory: invocation.folder,
                                        target: target, streams: .pipes(pipes), inheritance: .resetIDsAndSignals)
            return try accept(child, pipes: pipes)
        }
    }

    private nonisolated static func accept(_ child: pid_t, pipes: LaunchDescriptors.OutputPipes) throws -> SpawnedProcess {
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

        return SpawnedProcess(
            processID: child,
            processGroupID: child,
            stdout: FileHandle(fileDescriptor: pipes.stdout.read, closeOnDealloc: true),
            stderr: FileHandle(fileDescriptor: pipes.stderr.read, closeOnDealloc: true),
            startTime: RunJournalEntry.ProcessStartTime(seconds: startSeconds, microseconds: startMicros)
        )
    }

    // Only cleanup may reap the leader. Suspend between nonblocking checks so
    // long-lived dev servers don't tie up Swift concurrency workers.
    @concurrent
    nonisolated static func waitForExitObservation(processID: Int32) async throws {
        do {
            while try !ProcessExit.observed(processID: processID) {
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch let error as POSIXError {
            throw ProcessLauncherError.ownershipObservationFailed("waitid failed: \(String(cString: strerror(error.code.rawValue)))")
        }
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
        (try? ProcessExit.observed(processID: processID)) == true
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
        let deadline = ContinuousClock.now + .seconds(timeout)
        repeat {
            if !hasNonZombieMembers(groupID: groupID, leaderID: leaderID) { return true }
            usleep(50_000)
        } while ContinuousClock.now < deadline
        return !hasNonZombieMembers(groupID: groupID, leaderID: leaderID)
    }
}

nonisolated struct StopResult: Sendable {
    let groupGone: Bool
    let exit: ProcessExit?
    let error: String?
}
