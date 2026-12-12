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
        #expect(result.workspace == nil)
        #expect(result.diagnostics.isEmpty)
        #expect(result.registeredFolder == folder)
        #expect(!ProjectMetadataReader.inspect(fixture.url("missing")).recognized)
    }

    @Test func nearestWorkspaceRequiresMembershipAndDoesNotScanDescendants() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"workspaces":["near/packages/*"],"packageManager":"npm@10.0.0"}"#, "package.json")
        try fixture.write(#"{"workspaces":["./packages/app-*"],"packageManager":"pnpm@12.20.0"}"#, "near/package.json")
        try fixture.write("24", "near/.node-version")
        let member = try fixture.directory("near/packages/app-one")
        try fixture.write("{}", "near/packages/app-one/package.json")
        // A descendant would fail inspection if read; an unrelated ancestor supplies no requirements.
        try fixture.write("{not JSON", "near/packages/app-one/sub/package.json")
        let unrelated = try fixture.directory("near/other")
        try fixture.write("{}", "near/other/package.json")
        let inherited = ProjectMetadataReader.inspect(member, forInstall: true)
        #expect(inherited.workspace?.manager?.value == "pnpm@12.20.0")
        #expect(inherited.workspace?.selectors.map(\.value) == ["24"])
        #expect(inherited.membershipSources.first?.hasSuffix("near/package.json (workspaces)") == true)
        #expect(inherited.registeredFolder == member)
        #expect(inherited.diagnostics.isEmpty)
        let independent = ProjectMetadataReader.inspect(unrelated, forInstall: true)
        #expect(independent.workspace == nil)
        #expect(independent.diagnostics.isEmpty)
    }

    @Test func gitFileAndDirectoryBoundWorkspaceSearchButBoundaryMayBeWorkspace() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"workspaces":["inner/*"]}"#, "package.json")
        try fixture.write("gitdir: not-followed", "inner/.git")
        try fixture.write("{}", "inner/app/package.json")
        let member = fixture.url("inner/app")
        #expect(ProjectMetadataReader.inspect(member, forInstall: true).workspace == nil)
        try fixture.write("packages:\n  # Members\n  - 'app' # literal\n", "inner/pnpm-workspace.yaml")
        #expect(ProjectMetadataReader.inspect(member, forInstall: true).membershipSources.first?.hasSuffix("inner/pnpm-workspace.yaml") == true)
        _ = try fixture.directory("inner/app/.git")
        #expect(ProjectMetadataReader.inspect(member, forInstall: true).workspace == nil)
    }

    @Test(arguments: ["packages:\n  - apps/*", #"'packages': ["apps/*",] # members"#])
    func pnpmOnlyReadsWorkspaceMembership(packages: String) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write("{}", "package.json")
        try fixture.write("{}", "apps/member/package.json")
        try fixture.write("{}", "@scope/excluded/package.json")
        try fixture.write("""
            allowBuilds: { esbuild: true }
            minimumReleaseAgeExclude:
            - '@scope/excluded' # not a workspace member
            - "@scope/other@0.0.2"
            catalogs:
              examples:
                quoted: "café # not a comment"
                packages: ["@scope/excluded"]
            \(packages)
            overrides: { 'example': '1.0.0' }
            """, "pnpm-workspace.yaml")
        let member = ProjectMetadataReader.inspect(fixture.url("apps/member"), forInstall: true)
        #expect(member.membershipSources.first?.hasSuffix("pnpm-workspace.yaml") == true)
        #expect(member.diagnostics.isEmpty)
        let excluded = ProjectMetadataReader.inspect(fixture.url("@scope/excluded"), forInstall: true)
        #expect(excluded.workspace == nil)
        #expect(excluded.diagnostics.isEmpty)
    }

    @Test(arguments: [true, false])
    func combiningMarkDoesNotHidePhysicalPathSeparator(gitBoundary: Bool) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let relative = "inner/\u{0301}app"
        try fixture.write("{}", relative + "/package.json")
        if gitBoundary { try fixture.write("gitdir: not-followed", "inner/.git") }
        try fixture.write(gitBoundary ? #"{"workspaces":["inner/*"]}"# : #"{"workspaces":["*"]}"#, "package.json")
        let metadata = ProjectMetadataReader.inspect(fixture.url(relative), forInstall: true)
        #expect(metadata.recognized)
        #expect(metadata.workspace == nil)
        #expect(metadata.diagnostics.isEmpty)

        // The same member must match when both physical levels are in scope.
        if gitBoundary { try FileManager.default.removeItem(at: fixture.url("inner/.git")) }
        try fixture.write(#"{"workspaces":["inner/*"]}"#, "package.json")
        #expect(ProjectMetadataReader.inspect(fixture.url(relative), forInstall: true).membershipSources.count == 1)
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

    @Test(arguments: ["!packages/app", "packages/**", "../app", "packages/{app,other}"])
    func unsupportedMembershipIsDiagnosedEvenAfterAMatchingPattern(pattern: String) throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let manifest = try JSONSerialization.data(withJSONObject: ["workspaces": ["packages/*", pattern]])
        try manifest.write(to: fixture.url("package.json"))
        try fixture.write("{}", "packages/app/package.json")
        let metadata = ProjectMetadataReader.inspect(fixture.url("packages/app"), forInstall: true)
        #expect(metadata.recognized)
        #expect(metadata.workspace == nil)
        #expect(metadata.diagnostics.contains { $0.level == .attention && $0.message.contains("Unsupported workspace pattern") })
    }

    @Test func conflictingWorkspaceFormatsAreNotSilentlyForced() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"workspaces":["apps/*"]}"#, "package.json")
        try fixture.write("packages:\n  - 'other/*'\n", "pnpm-workspace.yaml")
        try fixture.write("{}", "apps/app/package.json")
        let metadata = ProjectMetadataReader.inspect(fixture.url("apps/app"), forInstall: true)
        #expect(metadata.workspace == nil)
        #expect(metadata.diagnostics.contains { $0.message.contains("disagree") })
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

    @Test func refusesMetadataAliasesAndSpecialFilesButKeepsSelectedFolderAlias() throws {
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
        // The escaping FIFO cannot be read: inspection rejects symlinks at fstatat and opens with O_NOFOLLOW.
        let escaped = ProjectMetadataReader.inspect(registered)
        #expect(escaped.registeredFolder == registered)
        #expect(escaped.recognized)
        #expect(escaped.diagnostics.contains { $0.message.contains(".nvmrc") && $0.message.contains("symlinks") })
        try FileManager.default.removeItem(at: selector)
        try #require(mkfifo(selector.path, 0o600) == 0)
        #expect(ProjectMetadataReader.inspect(registered).diagnostics.contains { $0.message.contains("expected a normal file") })
        try FileManager.default.removeItem(at: selector)
        let safe = ProjectMetadataReader.inspect(registered)
        #expect(safe.registeredFolder == registered)
        #expect(safe.package?.folder.hasSuffix("actual/app") == true)
        #expect(safe.diagnostics.isEmpty)
    }

    @Test func stopsAtFiniteAncestorAndDeclarationLimits() throws {
        let fixture = try MetadataFixture()
        defer { fixture.remove() }
        let deep = Array(repeating: "d", count: 34).joined(separator: "/")
        try fixture.write("{}", deep + "/package.json")
        #expect(ProjectMetadataReader.inspect(fixture.url(deep), forInstall: true).diagnostics.contains { $0.message.contains("ancestor limit") })
        let manifest = try JSONSerialization.data(withJSONObject: ["workspaces": Array(repeating: "short", count: 129)])
        try manifest.write(to: fixture.url("package.json"))
        try fixture.write("{}", "short/package.json")
        #expect(ProjectMetadataReader.inspect(fixture.url("short"), forInstall: true).diagnostics.contains { $0.message.contains("Too many workspace declarations") })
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
