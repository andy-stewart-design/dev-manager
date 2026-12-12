import Foundation
import Testing
@testable import dev_manager

@Test("project folders and scripts persist with stable identity")
@MainActor
func projectSettingsRoundTrip() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let projectFolder = root.appendingPathComponent("sample-project", isDirectory: true)
    try writePackage(at: projectFolder)
    let settingsURL = root.appendingPathComponent("settings.json")

    let store = ProjectStore(settingsURL: settingsURL)
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev")

    let restoredStore = ProjectStore(settingsURL: settingsURL)
    #expect(restoredStore.projects.count == 1)
    #expect(restoredStore.projects[0].id == project.id)
    #expect(restoredStore.projects[0].folderPath == projectFolder.standardizedFileURL.path)
    #expect(restoredStore.projects[0].guidedScript == "dev")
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
        _ = try store.addProject(folderURL: projectFolder, guidedScript: "dev")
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
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev")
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
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev")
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
    let project = try store.addProject(folderURL: projectFolder, guidedScript: "dev")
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
        _ = try store.addProject(folderURL: projectFolder, guidedScript: "dev")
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

@Test("legacy reads do not write; explicit saves emit only schema 3 fields", arguments: [1, 2])
@MainActor
func legacySettingsRoundTrip(schemaVersion: Int) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("project")
    try writePackage(at: folder)
    let url = root.appendingPathComponent("settings.json")
    let id = UUID()
    let inertID = UUID()
    var row: [String: Any] = ["id": id.uuidString, "folderPath": folder.path, "command": "ignored"]
    if schemaVersion == 2 {
        row["guidedScript"] = "dev"
        row["guidedVersions"] = ["node": "24.2.0"]
    }
    let bytes = try JSONSerialization.data(withJSONObject: ["schemaVersion": schemaVersion, "projects": [
        row, ["id": inertID.uuidString, "folderPath": folder.path, "command": "ignored too"]
    ]])
    try bytes.write(to: url)
    let store = ProjectStore(settingsURL: url)
    let first = try #require(store.currentProjectForLaunch(id))
    let inert = try #require(store.currentProjectForLaunch(inertID))
    #expect(!store.isReadOnly)
    #expect(first.id == id && first.folderPath == folder.path)
    #expect(first.guidedScript == (schemaVersion == 2 ? "dev" : nil))
    #expect(first.guidedVersions?.node?.version == (schemaVersion == 2 ? "24.2.0" : nil))
    #expect(inert.guidedScript == nil && inert.guidedVersions == nil && inert.commandSummary == "Needs attention")
    #expect(throws: ProjectStoreError.invalidFormat) { try store.selectGuidedScript("dev", for: inert.id) }
    #expect(throws: ProjectStoreError.invalidFormat) { try store.updateGuidedVersions(.init(), for: inert.id) }
    #expect(try Data(contentsOf: url) == bytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["project", "settings.json"])

    try store.removeProject(id: inertID)
    let saved = try Data(contentsOf: url)
    let object = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    let rows = try #require(object["projects"] as? [[String: Any]])
    #expect(object["schemaVersion"] as? Int == 3)
    #expect(rows.count == 1 && rows.allSatisfy { $0["command"] == nil })
    #expect(ProjectStore(settingsURL: url).projects == [first])

    // The prior reader allowed only schema 1 and 2 and required command on every row.
    let oldSchema = try #require(object["schemaVersion"] as? Int)
    #expect(![1, 2].contains(oldSchema))
    struct OldRow: Decodable { let command: String }
    struct OldSettings: Decodable { let projects: [OldRow] }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(OldSettings.self, from: saved) }
    #expect(try Data(contentsOf: url) == saved)
}

@Test("unsupported or ambiguous settings cannot be overwritten", arguments: [
    "{\"schemaVersion\":5,\"projects\":[]}",
    "{\"schemaVersion\":2,\"schemaVersion\":1,\"projects\":[]}",
    #"{"schemaVersion":1,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":"pnpm dev","guidedScript":"dev"}]}"#,
    #"{"schemaVersion":2,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":"pnpm dev","guidedScript":null}]}"#,
    #"{"schemaVersion":2,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":12}]}"#,
    #"{"schemaVersion":2,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":" "}]}"#,
    #"{"schemaVersion":2,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp"}]}"#,
    #"{"schemaVersion":3,"projects":[{"id":"F00E5981-02A7-42D9-8D49-011A7928EE3A","folderPath":"/tmp","command":"pnpm dev"}]}"#,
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
    #expect(throws: ProjectStoreError.readOnly) { try store.addProject(folderURL: root, guidedScript: "dev") }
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
    try writePackage(at: root)
    #expect(throws: ProjectStoreError.invalidFormat) { try store.addProject(folderURL: root, guidedScript: " ", guidedVersions: deferred) }
    let beforeAdd = ProjectStore(settingsURL: url)
    let withoutChoices = try store.addProject(folderURL: root, guidedScript: "dev")
    let initialBytes = try Data(contentsOf: url)
    #expect(ProjectStore(settingsURL: url).projects == [withoutChoices])
    #expect(try Data(contentsOf: url) == initialBytes)
    let project = try store.addProject(folderURL: root, guidedScript: "dev", guidedVersions: deferred)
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
    let exact = try GuidedVersions(node: node)
    try store.updateGuidedVersions(exact, for: project.id)
    try store.selectGuidedScript("start", for: project.id)
    let updated = try #require(ProjectStore(settingsURL: url).projects.last)
    #expect(updated.id == project.id && updated.guidedScript == "start")
    #expect(updated.guidedVersions == exact)
    let bytes = try Data(contentsOf: url)
    #expect(throws: ProjectStoreError.self) { try other.updateGuidedVersions(exact, for: project.id) }
    #expect(other.projects.last == project && other.isReadOnly)
    #expect(try Data(contentsOf: url) == bytes)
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
    #expect(throws: ProjectStoreError.readOnly) { try store.addProject(folderURL: root, guidedScript: "dev") }
    #expect(try Data(contentsOf: url) == bytes)
}

@Test("confirming one selection preserves the other registrations without inspecting their folders", arguments: [2, 3])
@MainActor
func projectSelectionUpgrade(schema: Int) throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("settings.json")
    let ids = (0..<6).map { _ in UUID() }
    let rows = ids.enumerated().map { index, id -> [String: Any] in
        var row: [String: Any] = ["id": id.uuidString, "folderPath": root.appendingPathComponent("missing-\(index)").path]
        if schema == 2 { row["command"] = "ignored" }
        if index != 5 { row["guidedScript"] = "dev" }
        switch index {
        case 1: row["guidedVersions"] = ["pnpm": "12.0.1"]
        case 2: row["guidedVersions"] = ["node": "22.3.0"]
        case 3: row["guidedVersions"] = [String: String]()
        case 4: row["guidedVersions"] = ["node": "24.2.0", "pnpm": "11.2.0"]
        default: break
        }
        return row
    }
    let original = try JSONSerialization.data(withJSONObject: ["schemaVersion": schema, "projects": rows])
    try original.write(to: url)
    let store = ProjectStore(settingsURL: url)
    try #require(store.projects.count == ids.count)
    let before = store.projects
    #expect(before[0].guidedVersions == nil)
    #expect(before[1].guidedVersions?.nodeChoice == .unconfirmed)
    #expect(before[1].guidedVersions?.managerChoice == .exact(.init(tool: .pnpm, version: "12.0.1")!))
    #expect(before[2].guidedVersions?.managerChoice == .unconfirmed)
    #expect(before[3].guidedVersions?.nodeChoice == .unconfirmed)
    #expect(before[3].guidedVersions?.managerChoice == .unconfirmed)
    #expect(before[4].guidedVersions?.hasBothChoices == true)
    #expect(before[5].guidedScript == nil)
    let selection = try GuidedVersions(nodeChoice: .lts, managerChoice: .bundledNpm)
    #expect(throws: ProjectStoreError.invalidFormat) { try store.saveSelection(selection, script: "dev", for: ids[5]) }
    #expect(throws: ProjectStoreError.invalidFormat) { try store.saveSelection(.init(), script: "dev", for: ids[0]) }
    #expect(try Data(contentsOf: url) == original)
    try store.saveSelection(selection, script: "serve", for: ids[0])
    let bytes = try Data(contentsOf: url)
    let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    #expect(object["schemaVersion"] as? Int == 4)
    let restored = ProjectStore(settingsURL: url)
    #expect(restored.projects.first?.guidedVersions == selection)
    #expect(restored.projects.first?.guidedScript == "serve")
    #expect(restored.projects.first?.id == ids[0])
    #expect(restored.projects.dropFirst() == before.dropFirst())
    #expect(try Data(contentsOf: url) == bytes)
    try restored.removeProject(id: ids[1])
    #expect(ProjectStore(settingsURL: url).projects == restored.projects)
    #expect(ProjectStore(settingsURL: url).usesToolSelections)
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
        try store.addProject(folderURL: root, guidedScript: "dev", selection: .init())
    }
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
    #expect(throws: ProjectStoreError.invalidFormat) { try restored.updateGuidedVersions(.init(), for: projects[0].id) }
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
    let project = try store.addProject(folderURL: root, guidedScript: "dev")
    let replacement = Data(#"{"schemaVersion":3,"projects":[]}"#.utf8)
    try replacement.write(to: url)
    let selection = try GuidedVersions(nodeChoice: .lts, managerChoice: .latestPnpm)
    #expect(throws: ProjectStoreError.self) { try store.saveSelection(selection, script: "start", for: project.id) }
    #expect(store.isReadOnly && !store.usesToolSelections)
    #expect(store.projects == [project])
    #expect(try Data(contentsOf: url) == replacement)
}

@Test("new selection keys belong only to schema 4; ambiguous selections stay read-only", arguments: [
    (3, #"{"node":"lts"}"#), (3, #"{"npm":"bundled"}"#), (3, #"{"pnpm":"latest"}"#),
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
    #expect(throws: ProjectStoreError.readOnly) { try store.addProject(folderURL: root, guidedScript: "dev") }
    #expect(try Data(contentsOf: url) == bytes)
}
