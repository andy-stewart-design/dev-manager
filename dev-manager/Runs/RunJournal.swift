import Darwin
import Foundation
import OSLog

/// A deliberately small recovery journal for the one supported app instance.
/// Concurrent app instances are unsupported; this is not an interprocess lock.
nonisolated struct RunJournalEntry: Codable, Sendable, Equatable {
    nonisolated struct ProcessStartTime: Codable, Sendable, Equatable {
        let seconds: UInt64
        let microseconds: UInt32
    }

    struct DependencyInstall: Codable, Sendable, Equatable {
        let owner: UUID
        let boot: UUID
    }

    let projectID: String
    let pid: Int32
    let pgid: Int32
    let OSprocessStartTime: ProcessStartTime
    var scope: WorkspaceScope? = nil
    var observedDescendantGroups: [Int32]? = nil
    var dependencyInstall: DependencyInstall? = nil

    static func dependencyInstall(projectID: UUID, scope: WorkspaceScope, owner: UUID, boot: UUID) -> Self {
        .init(projectID: projectID.uuidString, pid: 0, pgid: 0,
              OSprocessStartTime: .init(seconds: 0, microseconds: 0), scope: scope,
              dependencyInstall: .init(owner: owner, boot: boot))
    }

    var hasValidDependencyOwnership: Bool {
        dependencyInstall != nil && UUID(uuidString: projectID) != nil && scope?.hasPhysicalIdentity == true
            && pid == 0 && pgid == 0 && OSprocessStartTime == .init(seconds: 0, microseconds: 0)
            && observedDescendantGroups == nil
    }
}

nonisolated struct RunJournal: Sendable {
    let url: URL

    private let bootSession: @Sendable () throws -> UUID

    init(url: URL = Self.journalURL(), bootSession: @escaping @Sendable () throws -> UUID = PrivateMiseProvisioning.bootSession) {
        self.url = url
        self.bootSession = bootSession
    }

    func dependencyEntry(projectID: UUID, scope: WorkspaceScope, owner: UUID) -> RunJournalEntry? {
        guard let boot = try? bootSession() else { return nil }
        return .dependencyInstall(projectID: projectID, scope: scope, owner: owner, boot: boot)
    }

    func recordDependencyInstall(_ entry: RunJournalEntry) -> Bool {
        guard entry.hasValidDependencyOwnership, let marker = entry.dependencyInstall,
              var entries = load(), !entries.contains(where: { $0.dependencyInstall?.owner == marker.owner }) else { return false }
        entries.append(entry)
        return save(entries)
    }

    func removeDependencyInstall(_ entry: RunJournalEntry) -> Bool {
        guard entry.hasValidDependencyOwnership, let marker = entry.dependencyInstall,
              var entries = load(requireJournal: true) else { return false }
        let matches = entries.indices.filter { entries[$0].dependencyInstall?.owner == marker.owner }
        guard matches.count == 1, let index = matches.first, entries[index] == entry else { return false }
        entries.remove(at: index)
        return save(entries)
    }

    private static let logger = Logger(subsystem: "design.andystew.dev-manager", category: "RunJournal")

    nonisolated static func journalURL(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dev Manager", isDirectory: true)
            .appendingPathComponent("runs.json", isDirectory: false)
    }

    @discardableResult
    func record(projectID: UUID, identity: ProcessIdentity, scope: WorkspaceScope? = nil) -> Bool {
        let entry = RunJournalEntry(
            projectID: projectID.uuidString,
            pid: identity.processID,
            pgid: identity.processGroupID,
            OSprocessStartTime: identity.startTime, scope: scope
        )
        return update { entries in
            entries.removeAll { $0 == entry }
            entries.append(entry)
        }
    }

    func recordUnconfirmed(projectID: UUID, scope: WorkspaceScope) -> Bool {
        update { entries in
            entries.append(.init(projectID: projectID.uuidString, pid: 0, pgid: 0,
                                 OSprocessStartTime: .init(seconds: 0, microseconds: 0), scope: scope))
        }
    }

    @discardableResult
    func remove(projectID: UUID, identity: ProcessIdentity) -> Bool {
        update { entries in
            entries.removeAll {
                $0.dependencyInstall == nil && $0.projectID == projectID.uuidString &&
                $0.pid == identity.processID && $0.pgid == identity.processGroupID &&
                $0.OSprocessStartTime == identity.startTime
            }
        }
    }

    /// Performs all recovery inspection and bounded signaling away from the main actor.
    func recover(retaining retained: [RunJournalEntry] = [], requireJournal: Bool = false) -> [RunJournalEntry]? {
        guard var entries = load(requireJournal: requireJournal) else { return nil }
        // A missing record is not evidence of cleanup. Retain the exact install
        // marker or recheck the run identity and every known group.
        let loaded = entries
        for entry in retained {
            if let index = entries.firstIndex(where: {
                $0.projectID == entry.projectID && $0.pid == entry.pid && $0.pgid == entry.pgid &&
                    $0.OSprocessStartTime == entry.OSprocessStartTime && $0.scope == entry.scope &&
                    $0.dependencyInstall == entry.dependencyInstall
            }) {
                if let groups = entry.observedDescendantGroups {
                    entries[index].observedDescendantGroups = Set(entries[index].observedDescendantGroups ?? [])
                        .union(groups).sorted()
                }
            } else {
                entries.append(entry)
            }
        }
        if entries != loaded, !save(entries) { return nil }
        let dependencyMarkers = entries.compactMap(\.dependencyInstall)
        let dependencyOwners = Dictionary(grouping: dependencyMarkers, by: \.owner)
        let currentBoot = dependencyMarkers.isEmpty ? nil : try? bootSession()
        for index in entries.indices.reversed() {
            let entry = entries[index]
            if let marker = entry.dependencyInstall {
                // A boot change proves the command from that boot is no longer
                // running, not that installation succeeded. Never signal from a marker.
                if entry.hasValidDependencyOwnership, dependencyOwners[marker.owner]?.count == 1,
                   let currentBoot, currentBoot != marker.boot {
                    entries.remove(at: index)
                    guard save(entries) else { return nil }
                }
                continue
            }
            guard entry.pid > 0, entry.pid == entry.pgid else { continue }
            switch identityMatches(entry) {
            case .stale:
                guard groupsGone(entry) else { continue }
            case .ambiguous:
                continue
            case .match:
                guard case let .groups(discovered) = discoverDescendantGroups(root: entry) else { continue }
                let oldGroups = Set(entry.observedDescendantGroups ?? [])
                let groups = oldGroups.union(discovered.map(\.pgid))
                if groups != oldGroups {
                    // Preserve observed groups if the root disappears during recovery.
                    // These numbers are used only to block, never as signal authority.
                    entries[index].observedDescendantGroups = groups.sorted()
                    guard save(entries) else { return nil }
                }
                guard recover(entries[index], childGroups: discovered) else { continue }
            }
            entries.remove(at: index)
            guard save(entries) else { return nil }
        }
        return entries
    }

    private enum IdentityResult { case match, stale, ambiguous }

    private func identityMatches(_ entry: RunJournalEntry) -> IdentityResult {
        var currentGroup: pid_t = 0
        var seconds: UInt64 = 0
        var micros: UInt32 = 0
        let result = dm_process_identity(entry.pid, &currentGroup, &seconds, &micros)
        guard result >= 0 else {
            Self.logger.warning("Could not inspect journal PID \(entry.pid): errno \(-result); leaving process alone")
            return .ambiguous
        }
        guard result == 1 else { return .stale }
        guard seconds == entry.OSprocessStartTime.seconds,
              micros == entry.OSprocessStartTime.microseconds else { return .stale }
        guard entry.pid == entry.pgid, currentGroup == entry.pgid else {
            Self.logger.warning("Journal PID \(entry.pid) is not leader of recorded PGID \(entry.pgid); leaving process alone")
            return .ambiguous
        }
        return .match
    }

    private struct RecoveryProcess {
        let pid: Int32
        let pgid: Int32
        let startTime: RunJournalEntry.ProcessStartTime
    }

    private enum GroupDiscovery { case groups([RecoveryProcess]), failed }

    private func recover(_ entry: RunJournalEntry, childGroups: [RecoveryProcess]) -> Bool {
        // This orphan is not a direct child. Only a fresh full identity match
        // permits signaling; disappearance of a leader alone is not cleanup.
        let beforeChildren = identityMatches(entry)
        guard beforeChildren == .match else { return beforeChildren == .stale && groupsGone(entry) }

        // Recheck the root before child groups, then recheck every captured group
        // leader immediately before each signal. A failed child check is left alone.
        for group in childGroups {
            guard processIdentityMatches(group) else { continue }
            guard kill(-group.pgid, SIGTERM) == 0 else {
                if errno == ESRCH { continue }
                Self.logger.warning("Could not SIGTERM verified descendant group \(group.pgid): errno \(errno); leaving recovery incomplete")
                return false
            }
        }
        let beforeRootTerm = identityMatches(entry)
        guard beforeRootTerm == .match else {
            return beforeRootTerm == .stale && groupsGone(entry)
        }
        guard kill(-entry.pgid, SIGTERM) == 0 else {
            if errno == ESRCH { return groupsGone(entry) }
            Self.logger.warning("Could not SIGTERM journal process group \(entry.pgid): errno \(errno); leaving it alone")
            return false
        }

        // Preserve the existing finite TERM(2s)/KILL(1s) recovery phases. The
        // launcher root remains the authoritative stale-record identity.
        sleep(2)
        for group in childGroups {
            guard processIdentityMatches(group) else { continue }
            guard kill(-group.pgid, SIGKILL) == 0 else {
                if errno == ESRCH { continue }
                Self.logger.warning("Could not SIGKILL verified descendant group \(group.pgid): errno \(errno); leaving recovery incomplete")
                return false
            }
        }
        let beforeRootKill = identityMatches(entry)
        guard beforeRootKill == .match else {
            return beforeRootKill == .stale && groupsGone(entry)
        }
        guard kill(-entry.pgid, SIGKILL) == 0 else {
            if errno == ESRCH { return groupsGone(entry) }
            Self.logger.warning("Could not SIGKILL journal process group \(entry.pgid): errno \(errno); leaving it alone")
            return false
        }
        sleep(1)
        switch identityMatches(entry) {
        case .stale: return groupsGone(entry)
        case .match:
            Self.logger.warning("Journal process group \(entry.pgid) remains after SIGKILL; retaining record")
            return false
        case .ambiguous: return false
        }
    }

    private func groupsGone(_ entry: RunJournalEntry) -> Bool {
        ([entry.pgid] + (entry.observedDescendantGroups ?? [])).allSatisfy {
            $0 > 0 && dm_group_has_non_zombie_members($0, -1) == 0
        }
    }

    private func discoverDescendantGroups(root: RunJournalEntry) -> GroupDiscovery {
        var pending = [RecoveryProcess(pid: root.pid, pgid: root.pgid, startTime: root.OSprocessStartTime)]
        var visited = Set<Int32>()
        var groups = [RecoveryProcess]()
        let maximumDescendants = 4096

        while let parent = pending.popLast() {
            guard visited.insert(parent.pid).inserted else { return .failed }
            if visited.count > maximumDescendants {
                Self.logger.warning("Journal descendant inspection exceeded its bounded process limit; leaving recovery alone")
                return .failed
            }
            // Bracket enumeration AND child identity capture with checks of the
            // same parent instance; a reused PID cannot authorize the next level.
            guard processIdentityMatches(parent) else { return .failed }
            var children = [pid_t](repeating: 0, count: 256)
            let result = children.withUnsafeMutableBufferPointer { buffer in
                dm_process_children(parent.pid, buffer.baseAddress, buffer.count)
            }
            guard result >= 0 else {
                Self.logger.warning("Could not inspect descendants of journal PID \(parent.pid): errno \(-result); leaving recovery alone")
                return .failed
            }
            for child in children.prefix(Int(result)) {
                var currentGroup: pid_t = 0
                var seconds: UInt64 = 0
                var micros: UInt32 = 0
                let identityResult = dm_child_process_identity(child, parent.pid, &currentGroup, &seconds, &micros)
                guard identityResult == 1 else {
                    Self.logger.warning("Could not verify journal descendant PID \(child): inspection result \(identityResult); leaving recovery alone")
                    return .failed
                }
                let captured = RecoveryProcess(pid: child, pgid: currentGroup,
                                               startTime: .init(seconds: seconds, microseconds: micros))
                if child == currentGroup, currentGroup != root.pgid {
                    groups.append(captured)
                }
                pending.append(captured)
            }
            guard processIdentityMatches(parent) else { return .failed }
        }
        return .groups(groups)
    }

    private func processIdentityMatches(_ process: RecoveryProcess) -> Bool {
        var currentGroup: pid_t = 0
        var seconds: UInt64 = 0
        var micros: UInt32 = 0
        let result = dm_process_identity(process.pid, &currentGroup, &seconds, &micros)
        return result == 1 && currentGroup == process.pgid &&
            seconds == process.startTime.seconds && micros == process.startTime.microseconds
    }

    private func load(requireJournal: Bool = false) -> [RunJournalEntry]? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT && !requireJournal ? [] : nil }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        do {
            return try JSONDecoder().decode([RunJournalEntry].self, from: Data(contentsOf: url))
        } catch {
            Self.logger.error("Run journal could not be read; leaving it untouched: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func update(_ change: (inout [RunJournalEntry]) -> Void) -> Bool {
        guard var entries = load() else { return false }
        change(&entries)
        return save(entries)
    }

    private func save(_ entries: [RunJournalEntry]) -> Bool {
        do {
            let data = try JSONEncoder().encode(entries)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Self.logger.error("Run journal write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
