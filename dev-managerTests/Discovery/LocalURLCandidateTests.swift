import Foundation
import Testing
@testable import dev_manager

@Suite("Local URL candidate parsing")
struct LocalURLCandidateTests {
    @Test("Vite and Next output keep only the local URL")
    func frameworkOutput() {
        let vite = parse("  Local:   http://localhost:3000/\n  Network: http://192.168.1.20:3000/\n")
        #expect(vite.map(\.absoluteString) == ["http://localhost:3000/"])

        let next = parse("- Local:        http://localhost:3000\n- Network:      http://172.16.48.137:3000\n")
        #expect(next.map(\.absoluteString) == ["http://localhost:3000/"])
    }

    @Test("Vite's Local URL is the browser action, not the auxiliary listeners")
    func primarySite() throws {
        var parser = LocalURLParser()
        let vite = try #require(LocalURLCandidate(string: "http://localhost:3000/"))
        let helper = try #require(LocalURLCandidate(string: "http://127.0.0.1:49174/"))
        let devtools = try #require(LocalURLCandidate(string: "http://[::1]:4206/"))
        parser.feed(Data("Devtools: http://[::1]:4206/\n".utf8), from: .stderr)
        let output = "  ➜  \u{1B}[1mLocal:\u{1B}[0m   http://localhost:3000/\r\n"
        for byte in output.utf8 { parser.feed(Data([byte]), from: .stdout) }

        let sites = [helper, devtools, vite].map { LocalSite(candidate: $0) }
        let state = SiteDiscoveryState(phase: .responding, sites: sites, localAnnouncements: parser.localAnnouncements)
        #expect(state.primarySite?.candidate == vite)
        #expect(state.sites == sites)

        let remaining = SiteDiscoveryState(phase: .responding, sites: Array(sites.dropLast()),
                                           localAnnouncements: parser.localAnnouncements)
        #expect(remaining.primarySite == nil)
        #expect(SiteDiscoveryState(phase: .responding, sites: [sites[0]]).primarySite == sites[0])
    }

    @Test("A later announcement promotes a known URL before alias deduplication")
    func promotion() throws {
        var parser = LocalURLParser()
        let initial = parser.feed(Data("http://127.0.0.1:3000/ http://localhost:3000/\n".utf8), from: .stdout)
        let site = try #require(initial.last)
        #expect(parser.localAnnouncements.isEmpty)
        parser.feed(Data("- Local: http://localhost:3000/".utf8), from: .stderr)
        #expect(parser.finish(.stderr).isEmpty)
        #expect(parser.localAnnouncements == [site])
        #expect(parser.candidates.first == site)
    }

    @Test("Keep the chooser for multiple advertised apps and ignore unrelated lines")
    func multipleApps() {
        var parser = LocalURLParser()
        parser.feed(Data("Local:\n".utf8), from: .stdout)
        parser.feed(Data("http://localhost:4000/\n".utf8), from: .stdout)
        parser.feed(Data("Not Local: http://localhost:4001/\n".utf8), from: .stdout)
        #expect(parser.localAnnouncements.isEmpty)
        parser.feed(Data("┃ Local    http://localhost:4321/\n- Local: http://localhost:3000/\n".utf8), from: .stdout)
        let sites = parser.candidates.map { LocalSite(candidate: $0) }
        #expect(parser.localAnnouncements.count == 2)
        #expect(SiteDiscoveryState(phase: .responding, sites: sites, localAnnouncements: parser.localAnnouncements).primarySite == nil)
    }

    @Test("ANSI, UTF-8 and arbitrary chunks are streamed safely")
    func splitOutput() {
        let input = "\u{1B}[32mLocal:\u{1B}[0m http://LOCALHOST:4321/docs/é?q=1\u{1B}[0m\n"
        let values = Array(input.utf8).chunked(into: 1)
        var parser = LocalURLParser()
        var result: [LocalURLCandidate] = []
        for chunk in values { result += parser.feed(Data(chunk), from: .stdout) }
        result += parser.finish(.stdout)
        #expect(result.map(\.absoluteString) == ["http://localhost:4321/docs/%C3%A9?q=1"])
    }

    @Test("loopback policy, ports, schemes, and paths")
    func policy() {
        let accepted = parse("http://127.0.0.1:8080/base?q=1 https://[::1]:8443/app")
        #expect(accepted.map(\.absoluteString) == ["http://127.0.0.1:8080/base?q=1", "https://[::1]:8443/app"])

        let rejected = parse("ws://localhost:1 http://localhost.example.com:2 http://example.com/localhost http://10.0.0.1:3 http://localhost:99999")
        #expect(rejected.isEmpty)
    }

    @Test("duplicate roots and meaningful paths collapse correctly")
    func deduplication() {
        let values = parse("http://localhost:3000 http://localhost:3000/ http://localhost:3000/base http://localhost:3000/base")
        #expect(values.map(\.absoluteString) == ["http://localhost:3000/", "http://localhost:3000/base"])
    }

    @Test("an incomplete URL is not emitted at a chunk boundary")
    func incompleteChunk() {
        var parser = LocalURLParser()
        #expect(parser.feed(Data("http://local".utf8), from: .stderr).isEmpty)
        #expect(parser.feed(Data("host:3000/path".utf8), from: .stderr).isEmpty)
        #expect(parser.finish(.stderr).map(\.absoluteString) == ["http://localhost:3000/path"])
    }

    private func parse(_ text: String) -> [LocalURLCandidate] {
        var parser = LocalURLParser()
        var result = parser.feed(Data(text.utf8), from: .stdout)
        result += parser.finish(.stdout)
        return result
    }
}

private extension Array where Element == UInt8 {
    func chunked(into size: Int) -> [[UInt8]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
