import Foundation
import Testing
@testable import dev_manager

@Test("project folders and commands persist with stable identity")
@MainActor
func projectSettingsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let projectFolder = root.appendingPathComponent("sample-project", isDirectory: true)
    try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: false)
    let settingsURL = root.appendingPathComponent("settings.json")

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder)
    try store.updateCommand(for: project.id, command: "npm run dev")

    let restoredStore = ProjectStore(settingsURL: settingsURL)
    #expect(restoredStore.projects.count == 1)
    #expect(restoredStore.projects[0].id == project.id)
    #expect(restoredStore.projects[0].folderPath == projectFolder.standardizedFileURL.path)
    #expect(restoredStore.projects[0].command == "npm run dev")
}

@Test("folder and command validation rejects missing, non-directory, and blank inputs")
@MainActor
func projectInputValidation() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let fileURL = root.appendingPathComponent("not-a-folder")
    try Data("fixture".utf8).write(to: fileURL)
    let missingURL = root.appendingPathComponent("missing", isDirectory: true)
    let folderURL = root.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)

    do {
        _ = try Project(folderURL: missingURL)
        Issue.record("A missing folder was accepted")
    } catch let error as ProjectValidationError {
        #expect(error == .directoryMissing(missingURL.path))
    }

    do {
        _ = try Project(folderURL: fileURL)
        Issue.record("A regular file was accepted as a project folder")
    } catch let error as ProjectValidationError {
        #expect(error == .notDirectory(fileURL.path))
    }

    do {
        _ = try Project(folderURL: folderURL, command: "   ")
        Issue.record("A blank command was accepted")
    } catch let error as ProjectValidationError {
        #expect(error == .emptyCommand)
    }
}

@Test("corrupt settings are retained and block destructive replacement")
@MainActor
func corruptSettingsAreRecoverable() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let settingsURL = root.appendingPathComponent("settings.json")
    let originalBytes = Data("this is not settings".utf8)
    try originalBytes.write(to: settingsURL)
    let projectFolder = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: false)

    let store = ProjectStore(settingsURL: settingsURL)
    #expect(store.isReadOnly)
    #expect(store.projects.isEmpty)
    #expect(store.errorMessage != nil)

    do {
        _ = try store.addProject(folderURL: projectFolder)
        Issue.record("A corrupt settings file was replaced")
    } catch let error as ProjectStoreError {
        #expect(error == .readOnly)
    }
    #expect(try Data(contentsOf: settingsURL) == originalBytes)
}

@Test("removing a project persists while leaving its folder and files untouched")
@MainActor
func projectRemovalPersistsWithoutTouchingDisk() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let projectFolder = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: false)
    let projectFile = projectFolder.appendingPathComponent("keep.txt")
    let originalBytes = Data("project data".utf8)
    try originalBytes.write(to: projectFile)
    let settingsURL = root.appendingPathComponent("settings.json")

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder)
    try store.removeProject(id: project.id)

    #expect(store.projects.isEmpty)
    #expect(FileManager.default.fileExists(atPath: projectFolder.path))
    #expect(try Data(contentsOf: projectFile) == originalBytes)
    #expect(ProjectStore(settingsURL: settingsURL).projects.isEmpty)
}

@Test("failed project removal retains the in-memory entry and reports the save error")
@MainActor
func projectRemovalWriteFailureRetainsEntry() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let settingsDirectory = root.appendingPathComponent("settings", isDirectory: true)
    let settingsURL = settingsDirectory.appendingPathComponent("projects.json")
    let projectFolder = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: false)

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder)
    try FileManager.default.removeItem(at: settingsURL)
    try FileManager.default.removeItem(at: settingsDirectory)
    let preservedPathBytes = Data("keep this path".utf8)
    try preservedPathBytes.write(to: settingsDirectory)

    do {
        try store.removeProject(id: project.id)
        Issue.record("A failed removal was reported as successful")
    } catch let error as ProjectStoreError {
        if case .writeFailed = error {
            // Expected.
        } else {
            Issue.record("Unexpected store error: \(error.localizedDescription)")
        }
    }

    #expect(store.projects == [project])
    #expect(store.errorMessage?.contains("could not be saved") == true)
    #expect(try Data(contentsOf: settingsDirectory) == preservedPathBytes)
}

@Test("removing an unknown project is safe and does not rewrite settings")
@MainActor
func unknownProjectRemovalIsSafe() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let projectFolder = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: false)
    let settingsURL = root.appendingPathComponent("settings.json")
    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder)
    let originalSettings = try Data(contentsOf: settingsURL)

    do {
        try store.removeProject(id: UUID())
        Issue.record("An unknown project removal was accepted")
    } catch let error as ProjectStoreError {
        #expect(error == .projectNotFound)
    }

    #expect(store.projects == [project])
    #expect(try Data(contentsOf: settingsURL) == originalSettings)
}

@Test("settings write failures are visible without changing the in-memory list")
@MainActor
func settingsWriteFailureIsVisible() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let parentFile = root.appendingPathComponent("not-a-directory")
    let originalBytes = Data("keep this file".utf8)
    try originalBytes.write(to: parentFile)
    let settingsURL = parentFile.appendingPathComponent("settings.json")
    let projectFolder = root.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: false)

    let store = ProjectStore(settingsURL: settingsURL)
    do {
        _ = try store.addProject(folderURL: projectFolder)
        Issue.record("A write failure was not reported")
    } catch let error as ProjectStoreError {
        if case .writeFailed = error {
            // Expected.
        } else {
            Issue.record("Unexpected store error: \(error.localizedDescription)")
        }
    }
    #expect(store.projects.isEmpty)
    #expect(store.errorMessage?.contains("could not be saved") == true)
    #expect(try Data(contentsOf: parentFile) == originalBytes)
}

@MainActor
private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("dev-manager-step1-1-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

@Test("schema 1 stays Custom; Guided keeps the saved command and does not downgrade")
@MainActor
func guidedSettingsKeepCustomCommand() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let original = ProjectStore(settingsURL: url)
    let first = try original.addProject(folderURL: root, command: "my custom command")
    let second = try original.addProject(folderURL: root)
    let v1 = try Data(contentsOf: url)
    #expect(String(decoding: v1, as: UTF8.self).contains("\"schemaVersion\" : 1"))
    let store = ProjectStore(settingsURL: url)
    #expect(store.projects == [first, second])
    #expect(try Data(contentsOf: url) == v1)

    try store.selectGuidedScript("dev", for: first.id)
    let guided = ProjectStore(settingsURL: url)
    #expect(guided.projects.first?.guidedScript == "dev")
    #expect(guided.projects.first?.command == first.command)
    #expect(guided.projects.first?.id == first.id)
    #expect(guided.projects.first?.folderPath == first.folderPath)
    #expect(guided.projects.last == second)

    let untouched = try Data(contentsOf: url)
    #expect(throws: ProjectStoreError.self) { try original.updateCommand(for: first.id, command: "stale write") }
    #expect(original.projects == [first, second])
    #expect(try Data(contentsOf: url) == untouched)
    try guided.updateCommand(for: first.id, command: first.command)
    #expect(ProjectStore(settingsURL: url).projects == [first, second])
    #expect(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("\"schemaVersion\" : 2"))
}

@Test("unsupported or ambiguous settings cannot be overwritten", arguments: [
    "{\"schemaVersion\":3,\"projects\":[]}",
    "{\"schemaVersion\":2,\"schemaVersion\":1,\"projects\":[]}",
    #"{"schemaVersion":1,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":"pnpm dev","guidedScript":"dev"}]}"#,
    #"{"schemaVersion":2,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":"pnpm dev","guidedScript":null}]}"#,
])
@MainActor
func invalidGuidedSettingsAreProtected(json: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let bytes = Data(json.utf8)
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    #expect(store.isReadOnly)
    #expect(throws: ProjectStoreError.readOnly) { try store.addProject(folderURL: root) }
    #expect(try Data(contentsOf: url) == bytes)
}

@Test("Guided version changes preserve project identity and commit only after the checked write")
@MainActor
func guidedVersionsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let store = ProjectStore(settingsURL: url)
    let deferred = try GuidedVersions()
    #expect(throws: ProjectStoreError.invalidFormat) { try store.addProject(folderURL: root, guidedVersions: deferred) }
    let beforeAdd = ProjectStore(settingsURL: url)
    let legacy = try store.addProject(folderURL: root, guidedScript: "dev")
    let legacyBytes = try Data(contentsOf: url)
    #expect(ProjectStore(settingsURL: url).projects == [legacy])
    #expect(try Data(contentsOf: url) == legacyBytes)
    let project = try store.addProject(folderURL: root, command: "custom", guidedScript: "dev", guidedVersions: deferred)
    let addedBytes = try Data(contentsOf: url)
    #expect(throws: ProjectStoreError.self) {
        try beforeAdd.addProject(folderURL: root, guidedScript: "dev", guidedVersions: deferred)
    }
    #expect(beforeAdd.projects.isEmpty && beforeAdd.isReadOnly)
    #expect(try Data(contentsOf: url) == addedBytes)
    let other = ProjectStore(settingsURL: url)
    #expect(other.projects.last?.guidedVersions == deferred)

    let node = ManagedToolchain.Pin(tool: .node, version: "24.2.0")!
    let pnpm = ManagedToolchain.Pin(tool: .pnpm, version: "12.0.1")!
    #expect(throws: ProjectStoreError.invalidFormat) { try GuidedVersions(node: pnpm, pnpm: node) }
    let exact = try GuidedVersions(node: node, pnpm: pnpm)
    try store.updateGuidedVersions(exact, for: project.id)
    try store.selectGuidedScript("start", for: project.id)
    let updated = try #require(ProjectStore(settingsURL: url).projects.last)
    #expect(updated.id == project.id && updated.command == "custom" && updated.guidedScript == "start")
    #expect(updated.guidedVersions == exact)
    let bytes = try Data(contentsOf: url)
    #expect(throws: ProjectStoreError.self) { try other.updateGuidedVersions(exact, for: project.id) }
    #expect(other.projects.last == project && other.isReadOnly)
    #expect(try Data(contentsOf: url) == bytes)
    try store.updateCommand(for: project.id, command: project.command)
    let custom = try #require(ProjectStore(settingsURL: url).projects.last)
    #expect(custom.id == project.id && custom.command == "custom")
    #expect(custom.guidedVersions == nil && custom.guidedScript == nil)
    #expect(throws: ProjectStoreError.invalidFormat) { try store.updateGuidedVersions(exact, for: project.id) }
}

@Test("invalid Guided version fields remain read-only", arguments: [
    #""guidedVersions":{}"#,
    #""guidedScript":"dev","guidedVersions":null"#,
    #""guidedScript":"dev","guidedVersions":{"npm":"11.5.0"}"#,
    #""guidedScript":"dev","guidedVersions":{"node":{"tool":"pnpm","version":"12.0.1"}}"#,
    #""guidedScript":"dev","guidedVersions":{"node":"24.0.0-rc.1"}"#,
    #""guidedScript":"dev","guidedVersions":{"pnpm":"10.0.1"}"#,
    #""guidedScript":"dev","guidedVersions":{"pnpm":null}"#,
    #""guidedScript":"dev","guidedVersions":{"node":"24.0.0","node":"25.0.0"}"#,
])
@MainActor
func invalidGuidedVersionsAreProtected(fields: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let json = #"{"schemaVersion":2,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":"pnpm dev",\#(fields)}]}"#
    let bytes = Data(json.utf8)
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    #expect(store.isReadOnly)
    #expect(throws: ProjectStoreError.readOnly) { try store.addProject(folderURL: root) }
    #expect(try Data(contentsOf: url) == bytes)
}
