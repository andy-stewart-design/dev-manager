import Foundation
import Testing
@testable import dev_manager

struct ProjectSuggestionTests {
    @Test func rootHintsDoNotRequireWorkspaceMembershipOrCompatibleEngines() throws {
        let f = try MetadataFixture()
        defer { f.remove() }
        try f.write("gitdir: elsewhere", ".git")
        try f.write("22", ".nvmrc")
        try f.write("not a supported workspace document", "pnpm-workspace.yaml")
        try f.write(#"{"scripts":{"dev":"false"},"engines":{"node":"<18"}}"#, "apps/web/package.json")
        let folder = f.url("apps/web")
        let metadata = ProjectMetadataReader.inspect(folder)
        #expect(metadata.workspace == nil)
        let hints = ProjectSuggestions(metadata)
        #expect(hints.node == .release(major: 22))
        #expect(hints.manager == .latestPnpm)
        #expect(hints.nodeNote.contains("Repository"))
        #expect(hints.engines.contains("<18"))
        try f.write("v24.2.0", "apps/web/.node-version")
        try f.write("", "apps/web/package-lock.json")
        let local = ProjectSuggestions(ProjectMetadataReader.inspect(folder))
        #expect(local.node?.value == "24.2.0")
        #expect(local.manager == .bundledNpm)
    }

    @Test func noGitMeansNoAncestorDefaults() throws {
        let f = try MetadataFixture()
        defer { f.remove() }
        try f.write("22", ".nvmrc")
        try f.write("", "pnpm-lock.yaml")
        try f.write(#"{"scripts":{"serve":"true"}}"#, "child/package.json")
        let hints = ProjectSuggestions(ProjectMetadataReader.inspect(f.url("child")))
        #expect(hints.node == .lts && hints.manager == .bundledNpm)
    }

    @Test func conflictingHintsAskOnlyForTheDisputedChoice() throws {
        let f = try MetadataFixture()
        defer { f.remove() }
        try f.write(#"{"scripts":{"dev":"false"}}"#, "package.json")
        try f.write("", "package-lock.json")
        try f.write("", "pnpm-lock.yaml")
        let mixed = ProjectSuggestions(ProjectMetadataReader.inspect(f.root))
        #expect(mixed.node == .lts)
        #expect(mixed.manager == nil)
        try f.write("22", ".nvmrc")
        try f.write("24", ".node-version")
        try f.write(#"{"scripts":{"dev":"false"},"packageManager":"npm@11.4.0"}"#, "package.json")
        let exact = ProjectSuggestions(ProjectMetadataReader.inspect(f.root))
        #expect(exact.node == nil)
        #expect(exact.manager?.value == "11.4.0")
        #expect(exact.managerNote.contains("pnpm-lock.yaml"))
    }

    @Test(arguments: ["yarn@4.1.0", "bun@1.3.0", "pnpm@10.0.0", "npm@https://example.invalid", "pnpm@latest"])
    func unsupportedHintsAreNotCommands(_ hint: String) throws {
        let f = try MetadataFixture()
        defer { f.remove() }
        try f.write(#"{"scripts":{"dev":"false"},"packageManager":"\#(hint)"}"#, "package.json")
        try f.write("$(touch marker)", ".nvmrc")
        let metadata = ProjectMetadataReader.inspect(f.root)
        let suggestions = ProjectSuggestions(metadata)
        #expect(metadata.scripts == ["dev"])
        #expect(suggestions.manager == nil && suggestions.node == nil)
        #expect(!FileManager.default.fileExists(atPath: f.url("marker").path))
    }
}
