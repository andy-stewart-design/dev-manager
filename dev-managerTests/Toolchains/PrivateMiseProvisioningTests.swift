import Darwin
import Foundation
import Testing
@testable import dev_manager

@Suite(.timeLimit(.minutes(1)))
struct PrivateMiseProvisioningTests {
    @Test func noDownloadWithoutExplicitApproval() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        let service = PrivateMiseProvisioning(root: root, download: { _, _ in
            Issue.record("Inspection must not fetch mise")
        })
        #expect(await service.inspect() == .missing)
        #expect(await service.prepareToQuit() == .missing)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func failedIntegrityNeverBecomesReady() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        let service = PrivateMiseProvisioning(root: root, download: { source, stage in
            #expect(source == PrivateMiseProvisioning.Release.arm64.url)
            let file = try FileHandle(forWritingTo: stage)
            defer { try? file.close() }
            try file.write(contentsOf: Data("wrong bytes".utf8))
        }, probe: { _, _, _ in
            Issue.record("An integrity failure must never reach the version probe")
            return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false)
        })
        guard case .failed(let detail) = await service.installAfterApproval().state else {
            Issue.record("Expected a confirmed integrity failure")
            return
        }
        #expect(detail.contains("pinned artifact"))
        let afterFailure = await service.inspect()
        #expect(afterFailure == .missing)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("mise").path))
    }

    @Test func interruptedStagingCannotBecomeReadyAfterRelaunch() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        // Persist the disk state a terminated acquisition leaves before verification.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let journal = root.appendingPathComponent("transaction")
        let stage = root.appendingPathComponent("mise.staged")
        #expect(FileManager.default.createFile(atPath: stage.path, contents: Data("interrupted bytes".utf8),
                                               attributes: [.posixPermissions: 0o600]))
        var info = stat()
        try #require(lstat(stage.path, &info) == 0)
        let marker = "staging \(info.st_dev):\(info.st_ino)"
        #expect(FileManager.default.createFile(atPath: journal.path, contents: Data(marker.utf8),
                                               attributes: [.posixPermissions: 0o600]))
        let reopened = PrivateMiseProvisioning(root: root, download: { _, _ in
            Issue.record("Reconciliation must not fetch mise")
        }, integrity: { _, _ in
            Issue.record("Reconciliation must not treat staging as installed")
            return true
        }, probe: { _, _, _ in
            Issue.record("Reconciliation must not run staging")
            return .init(succeeded: true, stdout: "2026.11.10", stderr: "", terminationStatus: 0, timedOut: false)
        })
        #expect(await reopened.inspect() == .missing)
        #expect(!FileManager.default.fileExists(atPath: stage.path))
        #expect(!FileManager.default.fileExists(atPath: journal.path))
    }

    // SHA-256 of "abc"; exercise the real digest check without running a binary.
    private static let release = PrivateMiseProvisioning.Release(
        version: "1.2.3", url: URL(string: "https://example.invalid/mise")!,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )

    @Test func committedCopySurvivesDeviceChangeAndNeedsNoPermanentJournal() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        let service = PrivateMiseProvisioning(root: root, release: Self.release, download: { _, stage in
            try Data("abc".utf8).write(to: stage)
        }, probe: { _, _, _ in
            .init(succeeded: true, stdout: "1.2.3", stderr: "", terminationStatus: 0, timedOut: false)
        })
        guard case .ready(let installed) = await service.installAfterApproval().state else {
            Issue.record("Expected a verified installation"); return
        }
        let journal = root.appendingPathComponent("transaction")
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        var info = stat()
        try #require(lstat(installed.path, &info) == 0)
        let oldMarker = "committing \(info.st_dev ^ 1):\(info.st_ino)"
        try #require(FileManager.default.createFile(atPath: journal.path, contents: Data(oldMarker.utf8),
                                                    attributes: [.posixPermissions: 0o600]))
        let reopened = PrivateMiseProvisioning(root: root, release: Self.release, download: { _, _ in
            Issue.record("A valid committed copy must not be downloaded again")
        })
        #expect(await reopened.inspect() == .ready(installed))
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(await reopened.inspect() == .ready(installed))
        #expect(await reopened.installAfterApproval(.repair).state == .ready(installed))
    }

    @Test func repairRequiresConsentAndPreservesTheOriginalUntilVerified() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let installed = root.appendingPathComponent("mise")
        let journal = root.appendingPathComponent("transaction")
        let original = Data("broken".utf8)
        try #require(FileManager.default.createFile(atPath: installed.path, contents: original,
                                                    attributes: [.posixPermissions: 0o500]))
        let failed = PrivateMiseProvisioning(root: root, release: Self.release, download: { _, stage in
            try Data("invalid replacement".utf8).write(to: stage)
        }, probe: { _, _, _ in
            Issue.record("Never probe an invalid download")
            return .init(succeeded: false, stdout: "", stderr: "", terminationStatus: 1, timedOut: false)
        })
        #expect(await failed.inspect() == .needsRepair)
        #expect(await failed.installAfterApproval(.install).state == .needsRepair)
        guard case .failed = await failed.installAfterApproval(.repair).state else {
            Issue.record("An invalid replacement should fail"); return
        }
        #expect(try Data(contentsOf: installed) == original)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(await failed.inspect() == .needsRepair)

        let repair = PrivateMiseProvisioning(root: root, release: Self.release, download: { _, stage in
            try Data("abc".utf8).write(to: stage)
        }, probe: { stage, _, _ in
            #expect(stage.lastPathComponent == "mise.staged")
            #expect((try? Data(contentsOf: installed)) == original)
            return .init(succeeded: true, stdout: "1.2.3", stderr: "", terminationStatus: 0, timedOut: false)
        })
        guard case .ready(let url) = await repair.installAfterApproval(.repair).state else {
            Issue.record("Expected verified replacement"); return
        }
        let afterRepair = await repair.inspect()
        #expect(afterRepair == .ready(url))
        #expect(try Data(contentsOf: installed) == Data("abc".utf8))
        #expect(!FileManager.default.fileExists(atPath: journal.path))
    }

    @Test func sameBootProbeBlocksRepairEvenWithAnInstalledCopy() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let installed = root.appendingPathComponent("mise")
        let staged = root.appendingPathComponent("mise.staged")
        let journal = root.appendingPathComponent("transaction")
        for file in [installed, staged] {
            try #require(FileManager.default.createFile(atPath: file.path, contents: Data("bad".utf8),
                                                        attributes: [.posixPermissions: 0o500]))
        }
        var info = stat()
        try #require(lstat(staged.path, &info) == 0)
        let marker = "probing \(try PrivateMiseProvisioning.bootSession()) \(info.st_dev):\(info.st_ino)"
        try #require(FileManager.default.createFile(atPath: journal.path, contents: Data(marker.utf8),
                                                    attributes: [.posixPermissions: 0o600]))
        let service = PrivateMiseProvisioning(root: root, release: Self.release, download: { _, _ in
            Issue.record("An unconfirmed probe cannot be replaced")
        })
        guard case .unresolved = await service.installAfterApproval(.repair).state else {
            Issue.record("Expected the unresolved probe to block repair"); return
        }
        #expect(FileManager.default.fileExists(atPath: staged.path))
        #expect(FileManager.default.fileExists(atPath: journal.path))
    }

    @Test func unsafeCommittedPathIsNotRepairable() async throws {
        let (parent, root) = try temporaryStore()
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let installed = root.appendingPathComponent("mise")
        let target = parent.appendingPathComponent("other")
        try Data("abc".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: target)
        let service = PrivateMiseProvisioning(root: root, release: Self.release, download: { _, _ in
            Issue.record("Never replace an unsafe path")
        })
        guard case .unresolved = await service.inspect(),
              case .unresolved = await service.installAfterApproval(.repair).state else {
            Issue.record("A symlink must block both inspection and repair"); return
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: installed.path) == target.path)
    }

    private func temporaryStore() throws -> (URL, URL) {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return (parent, parent.appendingPathComponent("provider"))
    }
}
