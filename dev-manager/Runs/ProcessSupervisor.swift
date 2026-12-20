import Foundation

nonisolated enum WebsiteOpeningPreparation: Sendable {
    case ready
    case cancelled
    case failed(String)
}

@MainActor
final class ProcessSupervisor {
    typealias GuidedPreparation = @MainActor @Sendable (VerifiedProject) async throws -> PreparedScript
    private let workspaces: WorkspaceOperations
    private let output: ProjectOutputHistory
    private let prepareGuided: GuidedPreparation?
    private let currentProject: (@MainActor (UUID) -> Project?)?
    private let stateHandler: (UUID, RunState) -> Void

    init(workspaces: WorkspaceOperations, output: ProjectOutputHistory, prepareGuided: GuidedPreparation? = nil,
         currentProject: (@MainActor (UUID) -> Project?)? = nil, stateHandler: @escaping (UUID, RunState) -> Void) {
        self.output = output
        self.workspaces = workspaces
        self.prepareGuided = prepareGuided
        self.currentProject = currentProject
        self.stateHandler = stateHandler
    }

    private final class ActiveRun {
        let projectID: UUID
        let runID: UUID
        var identity: ProcessIdentity?
        var prepared: PreparedScript?
        var journaled = false
        let logBuffer: LogBuffer
        var phase: RunPhase = .launching
        var message: String? = "Checking the selected script and local managed tools…"
        var cleanupError: String?
        var siteDiscoveryState: SiteDiscoveryState = .inactive
        var siteDiscovery: SiteDiscoveryCoordinator?
        var isOpeningWebsite = false
        var siteActionError: String?
        var cleanupCompleted = false
        var stdoutClosed = false
        var stderrClosed = false
        let outputAccumulator = RunOutputAccumulator()
        var readers: [OutputReader] = []
        var outputInbox: OutputInbox?
        var launchTask: Task<Void, Never>?
        var exitObserver: Task<Void, Never>?
        var cleanupTask: Task<StopResult, Never>?
        var stopRequested = false

        init(projectID: UUID, runID: UUID, logBuffer: LogBuffer) {
            self.logBuffer = logBuffer
            self.projectID = projectID
            self.runID = runID
        }
    }

    private var activeRuns: [UUID: ActiveRun] = [:]

    var activeProjectIDs: Set<UUID> { Set(activeRuns.keys) }

    func canStart(projectID: UUID) -> Bool {
        activeRuns[projectID] == nil && workspaces.canClaim(projectID: projectID)
    }

    func canStop(projectID: UUID) -> Bool { activeRuns[projectID] != nil }

    @discardableResult
    func start(_ verified: VerifiedProject, onInvalidated: @escaping @MainActor () -> Void = {}) -> UUID? {
        let snapshot = verified.snapshot
        let project = snapshot.project
        guard canStart(projectID: project.id) else {
            if let current = activeRuns[project.id] {
                current.message = "Start ignored: run \(current.runID.uuidString.prefix(8)) is still owned by Dev Manager. Stop it and wait for cleanup before starting another run."
                publish(current)
            }
            return nil
        }

        let runID = UUID()
        let scope = snapshot.inspection.scope
        let executables: [ExecutableStamp]
        do {
            try checkRegistration(project)
            executables = try ExecutableStamp.capture(verified.pairing)
            try workspaces.claimRun(projectID: project.id, scope: scope, owner: runID)
        } catch {
            stateHandler(project.id, RunState(id: runID, processID: nil, processGroupID: nil, phase: .failed, message: actionableMessage(for: error), cleanupError: nil))
            if (error as? ManagedStoreError) == .stale { onInvalidated() }
            return nil
        }

        let run = ActiveRun(projectID: project.id, runID: runID, logBuffer: output.buffer(for: project.id))
        activeRuns[project.id] = run
        publish(run)

        run.launchTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            var prepared: PreparedScript?
            do {
                try Task.checkCancellation()
                guard let prepareGuided else {
                    throw ProjectMetadata.Diagnostic(level: .attention, message: "The app-managed tool store is unavailable. No installation was attempted.")
                }
                try await revalidate(snapshot, runID: runID)
                let invocation = try await prepareGuided(verified)
                prepared = invocation // Retain ownership of the launch directory if commit fails.
                try await revalidate(snapshot, runID: runID)
                try commitLaunch(verified, executables: executables, runID: runID, prepared: invocation)
            } catch {
                launchCompleted(process: nil, prepared: prepared, project: project, runID: runID, error: error)
                if !Task.isCancelled, !(error is CancellationError),
                   error is ManagedToolchain.Attention || error is ManagedStoreError || (error as? WorkspaceLeaseError) == .changed {
                    onInvalidated()
                }
            }
        }
        return runID
    }

    // App-owned settings edits and Stop also run on the main actor. Do not
    // suspend between the final checks, spawn, and transfer of ownership.
    private func commitLaunch(_ verified: VerifiedProject, executables: [ExecutableStamp],
                              runID: UUID, prepared: PreparedScript) throws {
        let snapshot = verified.snapshot
        let project = snapshot.project
        let scope = snapshot.inspection.scope
        try Task.checkCancellation()
        guard let run = activeRuns[project.id], run.runID == runID, !run.stopRequested else {
            throw CancellationError()
        }
        guard prepared.invocation.folder.path == project.folderURL.path,
              let target = scope.target.ancestry.last else { throw WorkspaceLeaseError.changed }
        guard try ExecutableStamp.capture(verified.pairing) == executables else { throw ManagedStoreError.stale }
        let label = prepared.outputCommand.map { "[RUN] \($0)" } ?? "[RUN]"
        run.logBuffer.begin(label, operationID: runID)
        let process = try ProcessLauncher.spawn(prepared.invocation, target: target)
        launchCompleted(process: process, prepared: prepared, project: project, runID: runID, error: nil)
    }

    private func revalidate(_ snapshot: ProjectSnapshot, runID: UUID) async throws {
        try await workspaces.check(projectID: snapshot.project.id, scope: snapshot.inspection.scope, owner: runID)
        try await snapshot.checkStart()
        try Task.checkCancellation()
        try checkRegistration(snapshot.project)
    }

    private func checkRegistration(_ project: Project) throws {
        if let currentProject, currentProject(project.id) != project { throw ManagedStoreError.stale }
    }

    private func launchCompleted(process: SpawnedProcess?, prepared: PreparedScript?, project: Project, runID: UUID, error: Error?) {
        guard let run = activeRuns[project.id], run.runID == runID else {
            // A run is normally retained until this callback. If that invariant is
            // ever broken after a successful spawn, clean only the created identity.
            if let process {
                _ = ProcessLauncher.stop(identity: ProcessIdentity(processID: process.processID, processGroupID: process.processGroupID, startTime: process.startTime))
            }
            return
        }

        run.prepared = prepared
        guard let process else {
            if let error, isUnresolvedLaunch(error) {
                run.phase = .failed
                let recorded = workspaces.retainUnconfirmedLaunch(projectID: project.id, owner: runID)
                activeRuns.removeValue(forKey: project.id)
                run.cleanupError = "Launch cleanup is unconfirmed; the workspace remains reserved. \(error.localizedDescription)" +
                    (recorded ? "" : " The unresolved scope could not be saved to the run record.")
                run.message = run.cleanupError
                publish(run)
                return
            }
            run.cleanupCompleted = true
            run.stdoutClosed = true
            run.stderrClosed = true
            run.phase = run.stopRequested ? .exited : .failed
            run.message = run.stopRequested ? "Start cancelled before a process was launched." : actionableMessage(for: error ?? CancellationError())
            publish(run)
            finalizeIfReady(run)
            return
        }

        let identity = ProcessIdentity(processID: process.processID, processGroupID: process.processGroupID, startTime: process.startTime)
        run.identity = identity
        run.journaled = workspaces.recordRun(projectID: project.id, owner: runID, identity: identity)
        if !run.journaled {
            run.stopRequested = true
            run.cleanupError = "Could not record process ownership; stopping the command."
        }
        // Create discovery before the pipe readers so the first output chunk is retained.
        run.siteDiscovery = SiteDiscoveryCoordinator(identity: identity) { [weak self, weak run] state in
            guard let self, let run, self.activeRuns[project.id]?.runID == runID else { return }
            run.siteDiscoveryState = state
            self.publish(run)
        }
        let inbox = OutputInbox { [weak self] stream, data, eof, droppedBytes in
            self?.receive(data: data, stream: stream, eof: eof, droppedBytes: droppedBytes, projectID: project.id, runID: runID)
        }
        run.outputInbox = inbox
        let stdoutReader = OutputReader(handle: process.stdout, stream: .stdout) { stream, data, eof in
            inbox.enqueue(stream: stream, data: data, eof: eof)
        }
        let stderrReader = OutputReader(handle: process.stderr, stream: .stderr) { stream, data, eof in
            inbox.enqueue(stream: stream, data: data, eof: eof)
        }
        run.readers = [stdoutReader, stderrReader]
        publish(run)

        run.exitObserver = Task(priority: .utility) { [weak self] in
            do {
                try await ProcessLauncher.waitForExitObservation(processID: identity.processID)
                self?.launcherExited(projectID: project.id, runID: runID, error: nil)
            } catch is CancellationError {
                // Explicit Stop took over observation and cleanup.
            } catch {
                self?.launcherExited(projectID: project.id, runID: runID, error: error)
            }
        }

        if run.stopRequested {
            run.siteDiscovery?.cancel()
            run.phase = .stopping
            run.message = run.cleanupError ?? "Stopping the process group requested during launch…"
            publish(run)
            _ = beginCleanup(run)
        } else {
            run.phase = .running
            run.message = ""
            run.siteDiscovery?.startScanning()
            publish(run)
        }
    }

    func stop(projectID: UUID) {
        guard let run = activeRuns[projectID] else { return }
        requestStop(run, forQuit: false)
        _ = beginCleanup(run)
    }

    private func requestStop(_ run: ActiveRun, forQuit: Bool) {
        guard !run.cleanupCompleted else { return }
        run.isOpeningWebsite = false
        run.stopRequested = true
        run.siteDiscovery?.cancel()
        run.launchTask?.cancel()
        run.phase = .stopping
        run.message = forQuit ? "Stopping for application quit…" :
            (run.identity.map { "Stopping owned process group \($0.processGroupID)…" } ?? "Cancelling pending launch…")
        publish(run)
    }

    /// Start or join one cleanup operation per owned run.
    func stopAll() async -> Bool {
        let runs = Array(activeRuns.values)
        for run in runs { requestStop(run, forQuit: true) }

        // A pending launch must settle first. If it produces a process despite the
        // cancellation request, launchCompleted immediately transfers ownership to
        // the same cleanup path used by an already-running command.
        await withTaskGroup(of: Void.self) { group in
            for run in runs {
                if let launchTask = run.launchTask {
                    group.addTask { await launchTask.value }
                }
            }
        }

        let work = runs.compactMap { beginCleanup($0) }
        var allSucceeded = true
        for task in work {
            let result = await task.value
            allSucceeded = allSucceeded && result.groupGone && result.exit != nil && result.error == nil
        }
        // Cleanup completion and the final pipe deliveries are separate callbacks.
        // Wait for normal draining, but do not claim cleanup if a detached process
        // still holds a pipe (or a launch remained unconfirmed).
        let deadline = ContinuousClock.now + .seconds(2)
        while allSucceeded, !activeRuns.isEmpty, ContinuousClock.now < deadline,
              activeRuns.values.allSatisfy({ $0.cleanupCompleted }), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return allSucceeded && activeRuns.isEmpty
    }

    private func beginCleanup(_ run: ActiveRun) -> Task<StopResult, Never>? {
        guard activeRuns[run.projectID]?.runID == run.runID else { return nil }
        if run.cleanupCompleted {
            finalizeIfReady(run) // Retry finalization, not signaling an already-reaped child.
            return run.cleanupTask
        }
        if let task = run.cleanupTask { return task }
        guard let identity = run.identity else { return nil }
        let (projectID, runID) = (run.projectID, run.runID)
        run.exitObserver?.cancel()
        run.exitObserver = nil
        let task = Task { @MainActor [weak self] in
            // Signal escalation and reaping can block. Don't occupy a Swift
            // concurrency worker, and always join cleanup even if Quit is cancelled.
            let result = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: ProcessLauncher.stop(identity: identity))
                }
            }
            self?.apply(stopResult: result, projectID: projectID, runID: runID)
            return result
        }
        run.cleanupTask = task
        return task
    }

    private func receive(data: Data, stream: RunOutputStream, eof: Bool, droppedBytes: Int, projectID: UUID, runID: UUID) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        if droppedBytes > 0 {
            run.logBuffer.append(runID: run.runID, stream: stream, text: "[Dev Manager dropped \(droppedBytes) bytes of pending output to keep controls responsive.]\n")
        }
        if !data.isEmpty {
            run.siteDiscovery?.receive(data, from: stream)
            run.outputAccumulator.consume(data: data, stream: stream, runID: run.runID, logBuffer: run.logBuffer)
        }
        if eof {
            run.siteDiscovery?.finish(stream)
            run.outputAccumulator.finish(stream: stream, runID: run.runID, logBuffer: run.logBuffer)
            if stream == .stdout { run.stdoutClosed = true } else { run.stderrClosed = true }
            finalizeIfReady(run)
        }
        run.logBuffer.publish()
    }

    private func launcherExited(projectID: UUID, runID: UUID, error: Error?) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        // Stop may already have taken ownership while this callback was queued.
        guard run.exitObserver != nil else { return }
        run.exitObserver = nil
        run.siteDiscovery?.cancel()
        if let error {
            run.phase = .failed
            run.message = "The launcher exit could not be observed safely: \(error.localizedDescription)"
        } else if run.phase != .stopping {
            run.message = "Command exited; finishing owned-process cleanup."
        }
        publish(run)
        _ = beginCleanup(run)
    }

    private func apply(stopResult: StopResult, projectID: UUID, runID: UUID) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        if stopResult.groupGone, stopResult.error == nil, let exit = stopResult.exit {
            run.cleanupCompleted = true
            run.cleanupError = nil
            if !run.stopRequested, exit.exitCode != 0 { run.phase = .failed }
            if !run.journaled {
                run.phase = .failed
                run.message = "Startup was not accepted because process ownership could not be recorded. The process group was stopped."
            } else {
                run.message = run.stopRequested ? "Owned process group stopped." : exitMessage(exit)
            }
        } else {
            // This task is the sole result applier, so no stale waiter can clear a retry.
            run.cleanupTask = nil
            let error = stopResult.error ?? "Owned process cleanup did not complete."
            run.cleanupError = run.journaled ? error : "Process ownership could not be recorded. \(error)"
            run.message = run.cleanupError
            run.phase = .stopping
        }
        publish(run)
        finalizeIfReady(run)
    }

    private func finalizeIfReady(_ run: ActiveRun) {
        guard run.cleanupCompleted, run.stdoutClosed, run.stderrClosed else { return }
        run.siteDiscovery?.cancel()
        run.readers.forEach { $0.cancel() }
        do {
            try run.prepared?.removeLaunchDirectory()
        } catch {
            run.cleanupError = "Could not remove the managed launch directory: \(error.localizedDescription)"
            run.message = run.cleanupError
            run.phase = .failed
            publish(run)
            return
        }
        guard workspaces.finishRun(projectID: run.projectID, owner: run.runID) else {
            run.cleanupError = "Could not clear the owned run record; the workspace remains reserved."
            run.message = run.cleanupError
            run.phase = .failed
            publish(run)
            return
        }
        run.cleanupError = nil
        run.phase = run.phase != .failed ? .exited : .failed
        if run.message == "Owned process group stopped." { run.message = "" }
        publish(run)
        activeRuns.removeValue(forKey: run.projectID)
    }

    private func exitMessage(_ exit: ProcessExit) -> String {
        if let code = exit.exitCode {
            return "Command exited with status \(code)."
        }
        if let signal = exit.signal { return "Command exited after signal \(signal)." }
        return "Command exited."
    }

    /// Validate a browser target without opening it. The coordinator performs a
    /// fresh, read-only ownership scan; it never probes the URL again after the
    /// startup verification already recorded in site discovery.
    func prepareWebsiteOpening(projectID: UUID, runID: UUID, site: LocalSite) async -> WebsiteOpeningPreparation {
        guard let run = activeRuns[projectID], run.runID == runID,
              run.phase == .running, !run.stopRequested,
              run.siteDiscoveryState.phase == .responding,
              run.siteDiscoveryState.sites.contains(site), !run.isOpeningWebsite,
              let discovery = run.siteDiscovery else { return .cancelled }

        run.isOpeningWebsite = true
        run.siteActionError = nil
        publish(run)

        let validation = await discovery.validateFreshURLOwnership(site)
        guard let current = activeRuns[projectID], current.runID == runID,
              current.phase == .running, !current.stopRequested else {
            return .cancelled
        }
        switch validation {
        case .valid:
            return .ready
        case let .invalid(message):
            current.isOpeningWebsite = false
            current.siteActionError = message
            publish(current)
            return .failed(message)
        case .cancelled:
            current.isOpeningWebsite = false
            publish(current)
            return .cancelled
        }
    }

    func finishWebsiteOpening(projectID: UUID, runID: UUID, error: String?) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        run.isOpeningWebsite = false
        if let error, run.phase == .running, !run.stopRequested {
            run.siteActionError = error
        }
        publish(run)
    }

    private func publish(_ run: ActiveRun) {
        stateHandler(run.projectID, RunState(id: run.runID, processID: run.identity?.processID, processGroupID: run.identity?.processGroupID, phase: run.phase, message: run.message, cleanupError: run.cleanupError, siteState: run.siteDiscoveryState, isOpeningWebsite: run.isOpeningWebsite, siteActionError: run.siteActionError))
    }

    private func isUnresolvedLaunch(_ error: Error) -> Bool {
        switch error {
        case ProcessLauncherError.ownershipObservationFailed, ProcessLauncherError.processGroupUnavailable,
             ManagedStoreError.cleanupUnconfirmed, ManagedToolchain.Attention.cleanupUnconfirmed: return true
        default: return false
        }
    }

    private func actionableMessage(for error: Error) -> String {
        if (error as? ManagedStoreError) == .stale { return "The project or tools changed. Review the selected script and tools before starting again." }
        if let diagnostic = error as? ProjectMetadata.Diagnostic { return diagnostic.message }
        if let projectError = error as? ProjectValidationError { return projectError.localizedDescription }
        if let launcherError = error as? ProcessLauncherError { return launcherError.localizedDescription }
        return "Could not start the command: \(error.localizedDescription)"
    }
}
