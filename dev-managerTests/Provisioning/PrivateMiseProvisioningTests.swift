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
        #expect(await service.inspect() == .missing)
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

    private func temporaryStore() throws -> (URL, URL) {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return (parent, parent.appendingPathComponent("provider"))
    }
}
