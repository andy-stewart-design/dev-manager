import Darwin
import Foundation
import Testing
@testable import dev_manager

/// Declarative fixtures only: no repository commands, provider or executable test doubles.
struct ProjectMetadataTests {
    @Test func missingMalformedAndValidWithoutGit() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let folder = try fixture.directory("app")
        var result = ProjectMetadataReader.inspect(folder)
        #expect(!result.recognized)
        #expect(result.diagnostics.contains { $0.message.contains("No package.json") })
        try fixture.write("{oops", "app/package.json")
        result = ProjectMetadataReader.inspect(folder)
        #expect(!result.recognized)
        #expect(result.diagnostics.contains { $0.message.contains("Malformed") })
        try fixture.write("{}", "app/package.json")
        result = ProjectMetadataReader.inspect(folder)
        #expect(result.recognized)
        #expect(result.diagnostics.isEmpty)
        #expect(result.registeredFolder == folder)
        #expect(!ProjectMetadataReader.inspect(fixture.url("missing")).recognized)
    }

    @Test(arguments: [true, false])
    func checkoutBoundaryAndStandaloneFolderUsePhysicalPaths(worktree: Bool) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let relative = "inner/\u{0301}app"
        try fixture.write("{}", relative + "/package.json")
        if worktree { try fixture.write("gitdir: not-followed", "inner/.git") }
        let folder = fixture.url(relative)
        let scope = try ProjectMetadataReader.dependencyInputs(folder, tool: .npm).scope
        #expect(!scope.exclusive)
        #expect(scope.workspace == (try WorkspaceScope.Directory(worktree ? fixture.url("inner") : folder)))
        try fixture.write(#"{"workspaces":["inner/**"]}"#, "package.json")
        #expect(ProjectMetadataReader.inspect(folder).recognized)
        let outer = try ProjectMetadataReader.dependencyInputs(folder, tool: .npm).scope
        #expect(!outer.exclusive)
        #expect(outer.workspace == (try WorkspaceScope.Directory(fixture.root)))
    }

    @Test(arguments: [
        #"{"packageManager":"npm@10.0.0","packageManager":"pnpm@12.20.0"}"#,
        #"{"workspaces":[],"work\u0073paces":["*"]}"#,
        #"{"scripts":{},"scripts":{"dev":"node app.js"}}"#,
        #"{"engines":{"node":"24"},"engines":{"node":"25"}}"#,
        #"{"scripts":{"d\u0065v":"first","dev":"second"}}"#,
        #"{"engines":{"node":"24","n\u006fde":"25"}}"#,
    ])
    func rejectsDuplicateManifestKeys(raw: String) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(raw, "package.json")
        let metadata = ProjectMetadataReader.inspect(fixture.root)
        #expect(!metadata.recognized)
        #expect(metadata.diagnostics.contains { $0.level == .attention && $0.message.contains("Duplicate JSON key") })
    }

    @Test func lexicallySimilarStringsAndKeysInSeparateObjectsAreNotDuplicates() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"scr\u0069pts":{"dev":"node app.js"},"other":[{"dev":1},{"dev":2}],"text":"{\"scripts\":{}}"}"#, "package.json")
        let metadata = ProjectMetadataReader.inspect(fixture.root)
        #expect(metadata.recognized)
        #expect(metadata.scripts == ["dev"])
        #expect(metadata.diagnostics.isEmpty)
    }

    @Test func invalidAndUnsupportedManifestEncodingsAreDiagnosed() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        for bytes in [Data([0x7B, 0xFF, 0x7D]), Data([0xFF, 0xFE, 0x7B, 0, 0x7D, 0])] {
            try bytes.write(to: fixture.url("package.json"))
            let metadata = ProjectMetadataReader.inspect(fixture.root)
            #expect(!metadata.recognized)
            #expect(metadata.diagnostics.contains { $0.level == .attention && $0.message.contains("encoding") })
        }
    }

    @Test func boundedParsedFilesButLockfileIsPresenceOnly() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let cap = 1_048_576
        let manifest = fixture.url("package.json")
        let atLimit = "{}" + String(repeating: " ", count: cap - 2)
        try fixture.write(atLimit, "package.json")
        try fixture.write(String(repeating: "?", count: cap + 1), "package-lock.json")
        let atCap = ProjectMetadataReader.inspect(fixture.root)
        #expect(atCap.recognized)
        #expect(atCap.package?.managerEvidence.map(\.value) == ["npm"])
        #expect(atCap.diagnostics.isEmpty)
        try fixture.write(atLimit + " ", "package.json")
        #expect(ProjectMetadataReader.inspect(fixture.root).diagnostics.contains { $0.message.contains("1 MiB") })
        #expect(try Data(contentsOf: manifest).count == cap + 1)
    }

    @Test func skipsSpecialFilesBehindMetadataAliasesAndKeepsSelectedFolderAlias() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let physical = try fixture.directory("actual/app")
        let registered = fixture.url("registered")
        try FileManager.default.createSymbolicLink(at: registered, withDestinationURL: physical)
        try fixture.write("{}", "actual/app/package.json")
        let outside = fixture.url("outside-fifo")
        try #require(mkfifo(outside.path, 0o600) == 0)
        let selector = physical.appendingPathComponent(".nvmrc")
        try FileManager.default.createSymbolicLink(at: selector, withDestinationURL: outside)
        // The target is not a regular file; the reader never consumes it.
        let escaped = ProjectMetadataReader.inspect(registered)
        #expect(escaped.registeredFolder == registered)
        #expect(escaped.recognized)
        #expect(escaped.diagnostics.contains { $0.message.contains(".nvmrc") && $0.message.contains("normal file") })
        try FileManager.default.removeItem(at: selector)
        try #require(mkfifo(selector.path, 0o600) == 0)
        #expect(ProjectMetadataReader.inspect(registered).diagnostics.contains { $0.message.contains("normal file") })
        try FileManager.default.removeItem(at: selector)
        let safe = ProjectMetadataReader.inspect(registered)
        #expect(safe.registeredFolder == registered)
        #expect(safe.package?.folder.hasSuffix("actual/app") == true)
        #expect(safe.diagnostics.isEmpty)
    }

    @Test func installsUseStampsWithoutInterpretingTrustedConfiguration() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{malformed", "package.json")
        try fixture.write("{}", "workspace/app/package.json")
        try fixture.write("configDependencies: {}\nmodulesDir: custom\n", "workspace/pnpm-workspace.yaml")
        try fixture.write("registry=https://example.invalid/\n" + String(repeating: " ", count: 1_048_576), "settings")
        try fixture.write("module.exports = {}", "workspace/.pnpmfile.cjs")
        try FileManager.default.createSymbolicLink(at: fixture.url("workspace/.npmrc"), withDestinationURL: fixture.url("settings"))
        try fixture.write("lock input", "lock")
        try #require(link(fixture.url("lock").path, fixture.url("workspace/pnpm-lock.yaml").path) == 0)
        try FileManager.default.createSymbolicLink(at: fixture.url("workspace/node_modules"), withDestinationURL: fixture.url("absent"))
        let folder = fixture.url("workspace/app")
        let initial = try ProjectMetadataReader.dependencyInputs(folder, tool: .pnpm)
        #expect(!initial.scope.exclusive)
        #expect(initial.scope.workspace == (try WorkspaceScope.Directory(fixture.url("workspace"))))
        try fixture.write("changed lock input", "lock")
        #expect(try ProjectMetadataReader.dependencyInputs(folder, tool: .pnpm) == initial)
        try fixture.write("changed registry", "settings")
        let edited = try ProjectMetadataReader.dependencyInputs(folder, tool: .pnpm)
        #expect(edited != initial)
        try fixture.write("arbitrary hook edit", "workspace/.pnpmfile.cjs")
        #expect(try ProjectMetadataReader.dependencyInputs(folder, tool: .pnpm) != edited)
    }

    @Test func scriptDiscoveryDoesNotGateInstallInspection() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let manyScripts = Dictionary(uniqueKeysWithValues: (0..<256).map { ("script-\($0)", "echo ok") })
        let manifest = try JSONSerialization.data(withJSONObject: ["scripts": manyScripts])
        try manifest.write(to: fixture.url("package.json"))
        #expect(ProjectMetadataReader.inspect(fixture.root).scripts.count == manyScripts.count)
        _ = try ProjectMetadataReader.dependencyInputs(fixture.root, tool: .npm)
        try fixture.write(#"{"scripts":false}"#, "package.json")
        let project = ProjectMetadataReader.inspect(fixture.root)
        #expect(project.recognized)
        #expect(project.scripts.isEmpty)
        _ = try ProjectMetadataReader.dependencyInputs(fixture.root, tool: .npm)
    }

    @Test func stopsAtFiniteAncestorLimit() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let deep = Array(repeating: "d", count: 34).joined(separator: "/")
        try fixture.write("{}", deep + "/package.json")
        #expect(ProjectMetadataReader.inspect(fixture.url(deep)).diagnostics.contains { $0.message.contains("ancestor limit") })
        #expect(try ProjectMetadataReader.dependencyInputs(fixture.url(deep), tool: .pnpm).scope.exclusive)
    }
}

struct MetadataFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    func directory(_ relative: String) throws -> URL {
        let path = url(relative)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    func write(_ content: String, _ relative: String) throws {
        let path = url(relative)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: path)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
