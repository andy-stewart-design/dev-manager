import Foundation

nonisolated enum WebsiteOpeningPreparation: Sendable {
    case ready
    case cancelled
    case failed(String)
}

@MainActor
final class ProcessSupervisor {
    typealias GuidedPreparation = @MainActor @Sendable (ProjectMetadata, String, ManagedToolchain.Selection?, GuidedVersions?) async throws -> PreparedScript
    let leases = WorkspaceLeaseRegistry()
    private let journal: RunJournal
    private let prepareGuided: GuidedPreparation?
    private let currentProject: (@MainActor (UUID) -> Project?)?
    private let configuredShellEnvironment: ShellEnvironment?
    private let stateHandler: (UUID, RunState) -> Void

    init(shellEnvironment: ShellEnvironment? = nil, journal: RunJournal, prepareGuided: GuidedPreparation? = nil,
         currentProject: (@MainActor (UUID) -> Project?)? = nil, stateHandler: @escaping (UUID, RunState) -> Void) {
        self.journal = journal
        self.prepareGuided = prepareGuided
        self.currentProject = currentProject
        self.configuredShellEnvironment = shellEnvironment
        self.stateHandler = stateHandler
    }

    private final class ActiveRun {
        let projectID: UUID
        let runID: UUID
        var identity: ProcessIdentity?
        var prepared: PreparedScript?
        var journaled = false
        let scope: WorkspaceScope
        let logBuffer = LogBuffer()
        var phase: RunPhase = .launching
        var message: String? = "Initializing zsh login/interactive environment…"
        var cleanupError: String?
        var siteDiscoveryState: SiteDiscoveryState = .inactive
        var siteDiscovery: SiteDiscoveryCoordinator?
        var isOpeningWebsite = false
        var siteActionError: String?
        var initialized = false
        var launcherExited = false
        var cleanupCompleted = false
        var stdoutClosed = false
        var stderrClosed = false
        let outputAccumulator = RunOutputAccumulator()
        var readers: [OutputReader] = []
        var outputInbox: OutputInbox?
        var initializationTask: Task<Void, Never>?
        var launchTask: Task<Void, Never>?
        var cleanupTask: Task<StopResult, Never>?
        var exit: ProcessExit?
        var stopRequested = false

        init(projectID: UUID, runID: UUID, scope: WorkspaceScope) {
            self.scope = scope
            self.projectID = projectID
            self.runID = runID
        }
    }

    private var activeRuns: [UUID: ActiveRun] = [:]

    var activeProjectIDs: Set<UUID> { Set(activeRuns.keys) }

    func canStart(projectID: UUID) -> Bool {
        activeRuns[projectID] == nil
    }

    func canStop(projectID: UUID) -> Bool { activeRuns[projectID] != nil }

    func canRemove(projectID: UUID) -> Bool {
        activeRuns[projectID] == nil
    }

    @discardableResult
    func start(project: Project, preferredPairing: ManagedToolchain.Selection? = nil) -> UUID? {
        guard canStart(projectID: project.id) else {
            if let current = activeRuns[project.id] {
                current.message = "Start ignored: run \(current.runID.uuidString.prefix(8)) is still owned by Dev Manager. Stop it and wait for cleanup before starting another run."
                publish(current)
            }
            return nil
        }

        let runID = UUID()
        let metadata: ProjectMetadata
        let scope: WorkspaceScope
        do {
            if let error = project.validationError { throw error }
            let target = try WorkspaceScope.Directory(project.folderURL)
            metadata = ProjectMetadataReader.inspect(project.folderURL)
            scope = try WorkspaceScope(folder: project.folderURL, metadata: metadata)
            guard target == scope.target else { throw WorkspaceLeaseError.changed }
            try leases.acquire(scope, owner: runID)
        } catch {
            stateHandler(project.id, RunState(id: runID, processID: nil, processGroupID: nil, phase: .failed, logs: [], didTruncateLogs: false, message: actionableMessage(for: error), cleanupError: nil))
            return nil
        }

        let run = ActiveRun(projectID: project.id, runID: runID, scope: scope)
        activeRuns[project.id] = run
        if project.guidedScript != nil { run.message = "Checking the selected script and local managed tools…" }
        publish(run)

        let configuredShellEnvironment = self.configuredShellEnvironment
        let prepareGuided = self.prepareGuided
        run.launchTask = Task.detached(priority: .userInitiated) { [weak self] in
            var prepared: PreparedScript?
            do {
                try Task.checkCancellation()
                if let script = project.guidedScript {
                    guard let prepareGuided else {
                        throw ProjectMetadata.Diagnostic(level: .attention, message: "The app-managed tool store is unavailable. No installation was attempted.")
                    }
                    guard metadata.scripts.contains(script), !metadata.diagnostics.contains(where: { $0.level == .attention }) else {
                        throw metadata.diagnostics.first(where: { $0.level == .attention }) ?? ProjectMetadata.Diagnostic(level: .attention,
                            message: "The selected script is no longer declared in the project.")
                    }
                    prepared = try await prepareGuided(metadata, script, preferredPairing, project.guidedVersions)
                }
                try Task.checkCancellation()
                let shell = try prepared == nil ? (configuredShellEnvironment ?? ShellEnvironment.currentZsh()) : nil
                try await self?.commitLaunch(project: project, scope: scope, metadata: metadata,
                                             runID: runID, prepared: prepared, shell: shell)
            } catch {
                await self?.launchCompleted(process: nil, prepared: prepared, project: project, runID: runID, error: error)
            }
        }
        return runID
    }

    // App-owned settings edits and Stop also run on the main actor. Do not
    // suspend between the final checks, spawn, and transfer of ownership.
    private func commitLaunch(project: Project, scope: WorkspaceScope, metadata: ProjectMetadata,
                              runID: UUID, prepared: PreparedScript?, shell: ShellEnvironment?) throws {
        try Task.checkCancellation()
        guard let run = activeRuns[project.id], run.runID == runID, !run.stopRequested else {
            throw CancellationError()
        }
        try revalidate(project: project, scope: scope, metadata: metadata, owner: runID)
        let process: SpawnedProcess
        if let prepared {
            guard prepared.invocation.folder.path == project.folderURL.path else { throw WorkspaceLeaseError.changed }
            process = try ProcessLauncher.spawn(prepared.invocation, target: scope.target.ancestry.last)
        } else if let shell {
            process = try ProcessLauncher.spawn(shell: shell, folder: project.folderURL, command: project.command,
                                                target: scope.target.ancestry.last)
        } else {
            throw CancellationError()
        }
        launchCompleted(process: process, prepared: prepared, project: project, runID: runID, error: nil)
    }

    private func revalidate(project: Project, scope: WorkspaceScope, metadata: ProjectMetadata, owner: UUID) throws {
        let fresh = ProjectMetadataReader.inspect(project.folderURL)
        guard try WorkspaceScope(folder: project.folderURL, metadata: fresh) == scope,
              project.guidedScript == nil || (metadata == fresh && (currentProject.map { $0(project.id) == project } ?? true)) else {
            throw WorkspaceLeaseError.changed
        }
        try leases.check(scope, owner: owner)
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
                let recorded = journal.recordUnconfirmed(projectID: project.id, scope: run.scope)
                run.cleanupError = "Launch cleanup is unconfirmed; the workspace remains reserved. \(error.localizedDescription)" +
                    (recorded ? "" : " The unresolved scope could not be saved to the run record.")
                run.message = run.cleanupError
                publish(run)
                return
            }
            run.launcherExited = true
            run.cleanupCompleted = true
            run.stdoutClosed = true
            run.stderrClosed = true
            run.phase = run.stopRequested ? .exited : .failed
            run.message = run.stopRequested ? "Start cancelled before a process was launched." : actionableMessage(for: error ?? CancellationError())
            publish(run)
            finalizeIfReady(run)
            return
        }

        run.identity = ProcessIdentity(processID: process.processID, processGroupID: process.processGroupID, startTime: process.startTime)
        run.journaled = journal.record(projectID: project.id, identity: run.identity!, scope: run.scope)
        if !run.journaled {
            run.stopRequested = true
            run.cleanupError = "Could not record process ownership; stopping the command."
        }
        if process.ready == nil { run.initialized = true }
        // Create discovery before the pipe readers so the first output chunk is retained.
        run.siteDiscovery = SiteDiscoveryCoordinator(identity: run.identity!) { [weak self, weak run] state in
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

        Task.detached(priority: .utility) { [weak self] in
            switch ProcessLauncher.waitForExitObservation(processID: process.processID) {
            case .success:
                await self?.launcherExited(projectID: project.id, runID: runID, exit: nil, error: nil)
            case let .failure(error):
                await self?.launcherExited(projectID: project.id, runID: runID, exit: nil, error: error)
            }
        }

        if run.stopRequested {
            run.siteDiscovery?.cancel()
            run.phase = .stopping
            run.message = run.cleanupError ?? "Stopping the process group requested during launch…"
            publish(run)
            _ = beginCleanup(run)
        } else if let readyPipe = process.ready {
            run.initializationTask = Task.detached(priority: .utility) { [weak self] in
                let ready = ProcessLauncher.waitForReady(readyPipe, timeout: 10)
                await self?.readyObserved(ready, projectID: project.id, runID: runID)
            }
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
        run.initializationTask?.cancel()
        run.launchTask?.cancel()
        // A launch without a verifiable identity cannot be stopped by retrying.
        guard run.identity != nil || run.cleanupError == nil else { return }
        run.phase = .stopping
        run.message = forQuit ? "Stopping for application quit…" :
            (run.identity.map { "Stopping owned process group \($0.processGroupID)…" } ?? "Cancelling pending launch…")
        publish(run)
    }

    /// Starts/join one cleanup operation per owned run. The blocking OS calls are
    /// explicitly detached; the main actor only coordinates state and completion.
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
        let task = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                ProcessLauncher.stop(identity: identity)
            }.value
            self?.apply(stopResult: result, projectID: projectID, runID: runID)
            return result
        }
        run.cleanupTask = task
        return task
    }

    private func readyObserved(_ result: ReadyResult, projectID: UUID, runID: UUID) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        guard !run.initialized, !run.launcherExited, run.phase != .stopping else { return }
        switch result {
        case .ready:
            run.initialized = true
            run.phase = .running
            run.message = ""
            run.initializationTask = nil
            run.siteDiscovery?.startScanning()
            publish(run)
        case .timedOut:
            run.phase = .stopping
            run.stopRequested = true
            run.message = "Shell initialization exceeded 10 seconds. Stop was requested; inspect shell startup output for prompts or slow setup."
            publish(run)
            _ = beginCleanup(run)
        case .closed:
            run.message = "Shell initialization ended before Dev Manager's private readiness handshake. Check the shell output for startup-file errors."
            run.phase = .failed
            publish(run)
            _ = beginCleanup(run)
        }
    }

    private func receive(data: Data, stream: RunOutputStream, eof: Bool, droppedBytes: Int, projectID: UUID, runID: UUID) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        if droppedBytes > 0 {
            run.logBuffer.append(runID: run.runID, stream: stream, phase: run.initialized ? .command : .shellInitialization, text: "[Dev Manager dropped \(droppedBytes) bytes of pending output to keep controls responsive.]\n")
        }
        let phase: RunOutputPhase = run.initialized ? .command : .shellInitialization
        if !data.isEmpty {
            run.siteDiscovery?.receive(data, from: stream)
            run.outputAccumulator.consume(data: data, stream: stream, phase: phase, runID: run.runID, logBuffer: run.logBuffer)
        }
        if eof {
            run.siteDiscovery?.finish(stream)
            run.outputAccumulator.finish(stream: stream, phase: phase, runID: run.runID, logBuffer: run.logBuffer)
            if stream == .stdout { run.stdoutClosed = true } else { run.stderrClosed = true }
            finalizeIfReady(run)
        }
        publish(run)
    }

    private func launcherExited(projectID: UUID, runID: UUID, exit: ProcessExit?, error: Error?) {
        guard let run = activeRuns[projectID], run.runID == runID else { return }
        run.siteDiscovery?.cancel()
        run.launcherExited = true
        // The cleanup result is authoritative, including if its reap wins the
        // race with this exit observer or a failed attempt needs a retry.
        guard !run.cleanupCompleted, run.cleanupError == nil else { return }
        if let error {
            run.phase = .failed
            run.message = "The launcher exit could not be observed safely: \(error.localizedDescription)"
        } else if !run.initialized && run.phase != .stopping {
            run.phase = .failed
            run.message = "Shell initialization ended before Dev Manager could start the command. Check the shell output for startup-file errors."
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
            run.exit = exit
            run.cleanupError = nil
            run.launcherExited = true
            if run.prepared != nil, !run.stopRequested, exit.exitCode != 0 { run.phase = .failed }
            if !run.journaled {
                run.phase = .failed
                run.message = "Startup was not accepted because process ownership could not be recorded. The process group was stopped."
            } else {
                run.message = run.stopRequested ? "Owned process group stopped." : exitMessage(exit, guided: run.prepared != nil)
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
        run.initializationTask?.cancel()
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
        if let identity = run.identity, run.journaled,
           !journal.remove(projectID: run.projectID, identity: identity) {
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
        leases.release(owner: run.runID)
    }

    private func exitMessage(_ exit: ProcessExit, guided: Bool) -> String {
        if let code = exit.exitCode {
            if code == 127 && !guided { return "Command could not be found (exit 127). Check the command name and the zsh startup environment; no installation was attempted." }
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
        let snapshot = run.logBuffer.snapshot()
        stateHandler(run.projectID, RunState(id: run.runID, processID: run.identity?.processID, processGroupID: run.identity?.processGroupID, phase: run.phase, logs: snapshot.0, didTruncateLogs: snapshot.1, message: run.message, cleanupError: run.cleanupError, siteState: run.siteDiscoveryState, isOpeningWebsite: run.isOpeningWebsite, siteActionError: run.siteActionError))
    }

    private func isUnresolvedLaunch(_ error: Error) -> Bool {
        switch error {
        case ProcessLauncherError.ownershipObservationFailed, ProcessLauncherError.processGroupUnavailable,
             ManagedStoreError.cleanupUnconfirmed, ManagedToolchain.Attention.cleanupUnconfirmed: return true
        default: return false
        }
    }

    private func actionableMessage(for error: Error) -> String {
        if let diagnostic = error as? ProjectMetadata.Diagnostic { return diagnostic.message }
        if let projectError = error as? ProjectValidationError { return projectError.localizedDescription }
        if let shellError = error as? ShellEnvironmentError { return shellError.localizedDescription }
        if let launcherError = error as? ProcessLauncherError { return launcherError.localizedDescription }
        return "Could not start the command: \(error.localizedDescription)"
    }
}
