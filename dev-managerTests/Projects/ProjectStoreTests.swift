import Foundation
import Observation
import os
import Testing
@testable import dev_manager

extension ProjectStore {
    func addProject(folderURL: URL, guidedScript: String?, selection: GuidedVersions) throws -> Project {
        return try addProject(inspection: ProjectInspection(folderURL.standardizedFileURL),
                              guidedScript: guidedScript, selection: selection)
    }
}

extension ProjectSnapshot {
    init(_ project: Project) throws {
        try self.init(project: project, inspection: ProjectInspection(project.folderURL))
    }
}

@Test("project list and error banner observe separate store changes")
@MainActor
func projectStoreObservation() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try writePackage(at: root)
    let store = ProjectStore(settingsURL: root.appendingPathComponent("settings.json"))
    let changes = OSAllocatedUnfairLock(initialState: [String]())
    withObservationTracking {
        _ = store.projects
    } onChange: {
        changes.withLock { $0.append("projects") }
    }
    withObservationTracking {
        _ = store.errorMessage
    } onChange: {
        changes.withLock { $0.append("error") }
    }

    store.report(error: ProjectStoreError.invalidFormat)
    store.clearError()
    #expect(changes.withLock { $0 } == ["error"])
    _ = try store.addProject(folderURL: root, guidedScript: "dev", selection: testVersions())
    #expect(changes.withLock { $0 } == ["error", "projects"])
}

@Test("project folders and scripts persist with stable identity")
@MainActor
func projectSettingsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let projectFolder = root.appendingPathComponent("sample-project", isDirectory: true)
    try writePackage(at: projectFolder)
    let settingsURL = root.appendingPathComponent("settings.json")

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev", selection: testVersions())

    let restoredStore = ProjectStore(settingsURL: settingsURL)
    #expect(restoredStore.projects.count == 1)
    #expect(restoredStore.projects[0].id == project.id)
    #expect(restoredStore.projects[0].folderPath == projectFolder.standardizedFileURL.path)
    #expect(restoredStore.projects[0].guidedScript == "dev")
}

@Test("guided versions round-trip without a Start script")
@MainActor
func scriptlessSettingsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(#"{"name":"scriptless"}"#.utf8).write(to: root.appendingPathComponent("package.json"))
    let settingsURL = root.appendingPathComponent("settings.json")
    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: root, guidedScript: nil, selection: testVersions())

    let restoredStore = ProjectStore(settingsURL: settingsURL)
    #expect(restoredStore.projects == [project])
    #expect(restoredStore.projects.first?.isGuided == true)
    #expect(restoredStore.projects.first?.commandSummary == "No Start script")
}

@Test("folder validation rejects missing and non-directory inputs")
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
        _ = try Project.validate(folderURL: missingURL)
        Issue.record("A missing folder was accepted")
    } catch let error as ProjectValidationError {
        #expect(error == .directoryMissing(missingURL.path))
    }

    do {
        _ = try Project.validate(folderURL: fileURL)
        Issue.record("A regular file was accepted as a project folder")
    } catch let error as ProjectValidationError {
        #expect(error == .notDirectory(fileURL.path))
    }

    try Project.validate(folderURL: folderURL)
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
    try writePackage(at: projectFolder)

    let store = ProjectStore(settingsURL: settingsURL)
    #expect(store.isReadOnly)
    #expect(store.projects.isEmpty)
    #expect(store.errorMessage != nil)

    do {
        _ = try store.addProject(folderURL: projectFolder, guidedScript: "dev", selection: testVersions())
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
    try writePackage(at: projectFolder)
    let projectFile = projectFolder.appendingPathComponent("keep.txt")
    let originalBytes = Data("project data".utf8)
    try originalBytes.write(to: projectFile)
    let settingsURL = root.appendingPathComponent("settings.json")

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev", selection: testVersions())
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
    try writePackage(at: projectFolder)

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev", selection: testVersions())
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
    try writePackage(at: projectFolder)
    let settingsURL = root.appendingPathComponent("settings.json")
    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev", selection: testVersions())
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
    try writePackage(at: projectFolder)

    let store = ProjectStore(settingsURL: settingsURL)
    do {
        _ = try store.addProject(folderURL: projectFolder, guidedScript: "dev", selection: testVersions())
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

private func writePackage(at folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(#"{"scripts":{"dev":"false","start":"false"}}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
}

@Test("older projects retain only identity across an unrelated save and relaunch", arguments: [1, 2, 3])
@MainActor
func oldProjectsRemainInactive(schema: Int) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let id = UUID()
    var row: [String: Any] = ["id": id.uuidString, "folderPath": "/missing"]
    if schema < 3 { row["command"] = "ignored" }
    if schema > 1 {
        row["guidedScript"] = "dev"
        row["guidedVersions"] = ["node": "22.2.0", "pnpm": "12.0.1"]
    }
    let bytes = try JSONSerialization.data(withJSONObject: ["schemaVersion": schema, "projects": [row]])
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    let inactive = Project(id: id, folderPath: "/missing")
    #expect(store.projects == [inactive])
    #expect(throws: ProjectStoreError.invalidFormat) { try store.saveSelection(testVersions(), script: "dev", for: id) }
    #expect(try Data(contentsOf: url) == bytes)
    try writePackage(at: root)
    let added = try store.addProject(folderURL: root, guidedScript: "dev", selection: testVersions())
    let restored = ProjectStore(settingsURL: url)
    #expect(restored.projects == [inactive, added])
    try restored.removeProject(id: id)
    #expect(ProjectStore(settingsURL: url).projects == [added])
}

@Test("bad identities and incomplete current registrations are protected", arguments: [
    #"{"schemaVersion":5,"projects":[]}"#,
    #"{"schemaVersion":3,"schemaVersion":1,"projects":[]}"#,
    #"{"schemaVersion":1,"projects":[{"folderPath":"/tmp"}]}"#,
    #"{"schemaVersion":3,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","unknown":true}]}"#,
    #"{"schemaVersion":3,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"relative"}]}"#,
    #"{"schemaVersion":4,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","guidedScript":"dev"}]}"#,
    #"{"schemaVersion":4,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","guidedVersions":{"node":"lts","npm":"not-a-version"}}]}"#
])
@MainActor
func invalidRegistrations(json: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let bytes = Data(json.utf8)
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    #expect(store.isReadOnly)
    #expect(try Data(contentsOf: url) == bytes)
}

@Test("exact and pending choices persist independently of inventory and other registrations")
@MainActor
func projectSelectionsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    try writePackage(at: root)
    let store = ProjectStore(settingsURL: url)
    let node = ManagedToolchain.Pin(tool: .node, version: "24.2.0")!
    let npm = ManagedToolchain.Pin(tool: .npm, version: "11.18.0")!
    let pnpm = ManagedToolchain.Pin(tool: .pnpm, version: "12.0.1")!
    let choices: [GuidedVersions] = try [
        .init(nodeChoice: .exact(node), managerChoice: .bundledNpm),
        .init(nodeChoice: .exact(node), managerChoice: .exact(npm)),
        .init(nodeChoice: .exact(node), managerChoice: .exact(pnpm)),
        .init(nodeChoice: .release(major: 22), managerChoice: .latestPnpm),
        .init(nodeChoice: .release(major: 24, minor: 2), managerChoice: .exact(npm)),
        .init(nodeChoice: .lts, managerChoice: .bundledNpm)
    ]
    #expect(throws: ProjectStoreError.invalidFormat) {

        try store.addProject(folderURL: root, guidedScript: "missing", selection: choices[0])
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    let projects = try choices.map { try store.addProject(folderURL: root, guidedScript: "dev", selection: $0) }
    let restored = ProjectStore(settingsURL: url)
    #expect(restored.projects.map(\.id) == projects.map(\.id))
    #expect(restored.projects.compactMap(\.guidedVersions) == choices)
    #expect(throws: ProjectStoreError.invalidFormat) { try GuidedVersions(nodeChoice: .exact(npm), managerChoice: .bundledNpm) }
    #expect(throws: ProjectStoreError.invalidFormat) { try GuidedVersions(nodeChoice: .lts, managerChoice: .exact(node)) }
    let bytes = try Data(contentsOf: url)

    #expect(try Data(contentsOf: url) == bytes)

    // Resolving a pending choice changes only that registration.
    try restored.saveSelection(choices[2], script: "start", for: projects[3].id)
    let confirmed = ProjectStore(settingsURL: url)
    #expect(confirmed.currentProjectForLaunch(projects[3].id)?.guidedVersions == choices[2])
    #expect(confirmed.currentProjectForLaunch(projects[3].id)?.guidedScript == "start")
    #expect(confirmed.currentProjectForLaunch(projects[4].id) == projects[4])
}

@Test("failed selection upgrade does not change the registration or replace external edits")
@MainActor
func selectionUpgradeFailure() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    try writePackage(at: root)
    let store = ProjectStore(settingsURL: url)
    let project = try store.addProject(folderURL: root, guidedScript: "dev", selection: testVersions())
    let replacement = Data(#"{"schemaVersion":3,"projects":[]}"#.utf8)
    try replacement.write(to: url)
    let selection = try GuidedVersions(nodeChoice: .lts, managerChoice: .latestPnpm)
    #expect(throws: ProjectStoreError.self) { try store.saveSelection(selection, script: "start", for: project.id) }
    #expect(store.isReadOnly)
    #expect(store.projects == [project])
    #expect(try Data(contentsOf: url) == replacement)
}

@Test("ambiguous selections stay read-only", arguments: [
    (4, #"{"node":"lts"}"#), (4, #"{"pnpm":"latest"}"#),
    (4, #"{"node":"22.*","npm":"bundled"}"#), (4, #"{"node":"022","npm":"bundled"}"#),
    (4, #"{"node":"22.","npm":"bundled"}"#), (4, #"{"node":"22.1.2.3","pnpm":"latest"}"#),
    (4, #"{"node":"22.1.0-beta"}"#), (4, #"{"node":"lts","node":"22"}"#),
    (4, #"{"npm":"latest"}"#), (4, #"{"pnpm":"10.0.0"}"#), (4, #"{"pnpm":null}"#),
    (4, #"{"npm":"bundled","pnpm":"12.0.1"}"#), (4, #"{"node":"22","path":"/tmp/node"}"#)
])
@MainActor
func invalidToolSelections(schema: Int, fields: String) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let json = #"{"schemaVersion":\#(schema),"projects":[{"id":"\#(UUID())","folderPath":"/tmp","guidedScript":"dev","guidedVersions":\#(fields)}]}"#
    let bytes = Data(json.utf8)
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    #expect(store.isReadOnly && store.projects.isEmpty)
    #expect(try Data(contentsOf: url) == bytes)
}

@Test("oversized settings remain protected")
@MainActor
func oversizedProjectSettingsAreProtected() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let bytes = Data(#"{"schemaVersion":3,"projects":[]}"#.utf8) + Data(repeating: 32, count: 1024 * 1024)
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    #expect(store.isReadOnly)
    #expect(throws: ProjectStoreError.readOnly) { try store.addProject(folderURL: root, guidedScript: "dev", selection: testVersions()) }
    #expect(try Data(contentsOf: url) == bytes)
}
