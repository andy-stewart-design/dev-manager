import Foundation
import Testing
@testable import dev_manager

actor ManagedToolchainFixture {
    typealias Pin = ManagedToolchain.Pin

    nonisolated let base: URL
    nonisolated let bootID = UUID()
    private let mise: URL
    private var data: URL?
    private var installed: [String: URL] = [:]
    private var overrides: [String: String] = [:]
    private var versions: [String: String] = [:]
    private var latest = "24.2.0"
    private var remoteWorks = true

    private var interrupt = false
    private var interruptLookup = false
    private var beforeInventory: (@Sendable () async -> Void)?
    private var failedInventory: ManagedToolchain.Tool?
    private(set) var calls: [StructuredInvocation] = []
    var cliCalls: [[String]] { calls.filter { $0.executable == mise }.map { Array($0.arguments.dropFirst(2)) } }

    init() throws {
        base = try makeTestTemporaryDirectory(resolvingRealPath: true)
        mise = base.appendingPathComponent("fake-mise")
    }

    nonisolated func remove() { try? FileManager.default.removeItem(at: base) }

    nonisolated func store(boot: (@Sendable () throws -> UUID)? = nil,
                           beforeInstall: @escaping @Sendable (String) async -> ProvisioningProcessResult? = { _ in nil }) -> ManagedToolchain {
        ManagedToolchain(root: base.appendingPathComponent("private store"), verifiedProvider: { self.mise },
                         run: { invocation, _ in
                             if invocation.arguments.dropFirst(2).first == "install",
                                let result = await beforeInstall(invocation.arguments[3]) {
                                 await self.record(invocation)
                                 return result
                             }
                             return await self.respond(invocation)
                         }, boot: boot ?? { self.bootID }, projectEnvironment: {
                             ["HOME": "/fixture/home", "PATH": "/fixture/tools:/usr/bin:/bin",
                              "FIXTURE_TOKEN": "fake-token", "npm_config_userconfig": "/fixture/home/custom-npmrc"]
                         })
    }
    private func record(_ call: StructuredInvocation) { calls.append(call) }

    func setLatest(_ output: String) { latest = output }
    func overridePrefix(for pin: Pin, to prefix: URL) { installed[backend(pin.tool) + "@" + pin.version] = prefix }
    func remoteUnavailable() { remoteWorks = false }
    func interruptNextInstall() { interrupt = true }
    func interruptNextLookup() { interruptLookup = true }
    func addInstalled(_ pin: Pin) throws { try create(backend(pin.tool) + "@" + pin.version) }
    func removeInstalled(_ pin: Pin) throws {
        if let prefix = installed.removeValue(forKey: backend(pin.tool) + "@" + pin.version) {
            try FileManager.default.removeItem(at: prefix)
        }
    }
    func overridePath(for pin: Pin, to path: String?) { overrides[backend(pin.tool) + "@" + pin.version] = path }
    func pauseNextInventory(_ pause: @escaping @Sendable () async -> Void) { beforeInventory = pause }
    func failInventory(for tool: ManagedToolchain.Tool) { failedInventory = tool }
    func overrideInstalledVersion(_ pin: Pin, entry: String, to version: String) throws {
        let prefix = try #require(installed[backend(pin.tool) + "@" + pin.version])
        versions[prefix.appendingPathComponent(entry).path] = version
    }
    func overrideVersion(for path: String, to version: String) { versions[path] = version }

    private func backend(_ tool: ManagedToolchain.Tool) -> String {
        switch tool {
        case .node: "core:node"
        case .npm: "aqua:npm/cli"
        case .pnpm: "aqua:pnpm/pnpm"
        }
    }

    private func create(_ request: String) throws {
        let parent = try #require(data)
        let prefix = parent.appendingPathComponent("arbitrary-layout", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        installed[request] = prefix
        let version = String(request.split(separator: "@")[1])
        let entries = if request.hasPrefix("core:node@") { ["node": "v" + version, "npm": "11.0.2"] }
            else if request.hasPrefix("aqua:npm/cli@") { ["npm": version] } else { ["pnpm": version] }
        for (name, output) in entries {
            let path = prefix.appendingPathComponent(name == "npm" ? "npm-cli.js" : name)
            try Data("inert".utf8).write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
            versions[path.path] = output
            if name == "npm" {
                try FileManager.default.createSymbolicLink(atPath: prefix.appendingPathComponent(name).path,
                                                           withDestinationPath: "npm-cli.js")
            }
        }
    }

    private func respond(_ call: StructuredInvocation) async -> ProvisioningProcessResult {
        calls.append(call)
        if call.executable != mise {
            if call.arguments.last == "--version" {
                let path = call.arguments.first?.hasSuffix("/npm-cli.js") == true ? call.arguments[0] : call.executable.path
                return result(versions[path])
            }
            return result("workload")
        }
        #expect(Array(call.arguments.prefix(2)) == ["--no-config", "--no-hooks"])
        let args = Array(call.arguments.dropFirst(2))
        #expect(call.folder.path == base.appendingPathComponent("private store/context").path)
        #expect(call.environment["PATH"] == "/usr/bin:/bin")
        #expect(call.environment["MISE_OFFLINE"] == (["install", "ls-remote", "latest"].contains(args[0]) ? "0" : "1"))
        #expect(call.environment["MISE_AUTO_INSTALL"] == "0")
        #expect(call.environment["MISE_NODE_VERIFY"] == "1")
        for key in ["HOME", "MISE_DATA_DIR", "MISE_CONFIG_DIR", "MISE_CACHE_DIR", "MISE_STATE_DIR"] {
            #expect(call.environment[key] == call.folder.appendingPathComponent(key).path)
        }
        for key in ["MISE_REGISTRY", "MISE_NODE_MIRROR_URL", "ZDOTDIR", "NODE_OPTIONS", "MISE_TRUSTED_CONFIG_PATHS"] {
            #expect(call.environment[key] == nil)
        }
        data = call.environment["MISE_DATA_DIR"].map { URL(fileURLWithPath: $0) }
        switch args[0] {
        case "latest":
            if args == ["latest", "aqua:pnpm/pnpm@12"] {
                return result(remoteWorks ? "12.1.0" : nil)
            }
            #expect(args == ["latest", "core:node@lts"] || args == ["latest", "core:node@24"])
            return result(remoteWorks ? latest : nil)

        case "ls":
            if let failedInventory, args[3] == backend(failedInventory) { return result(nil) }
            if let pause = beforeInventory {
                beforeInventory = nil
                await pause()
            }
            let rows: [[String: Any]] = installed.filter { $0.key.hasPrefix(args[3] + "@") }.map {
                ["version": String($0.key.split(separator: "@")[1]), "installed": true, "install_path": $0.value.path]
            }
            return result((try? JSONSerialization.data(withJSONObject: rows)).flatMap { String(data: $0, encoding: .utf8) })
        case "install":
            do { try create(args[1]) } catch { Issue.record(error); return result(nil) }
            if interrupt {
                interrupt = false
                return .init(succeeded: false, stdout: "", stderr: "interrupted", terminationStatus: -1,
                             timedOut: false, cancelled: true, cleanupUnconfirmed: true)
            }
            return result("")
        case "which":
            if interruptLookup {
                interruptLookup = false
                return .init(succeeded: false, stdout: "", stderr: "interrupted", terminationStatus: -1,
                             timedOut: false, cancelled: true, cleanupUnconfirmed: true)
            }
            return result(overrides[args[2]] ?? installed[args[2]]?.appendingPathComponent(args[3]).path)
        default:
            Issue.record("Unexpected provider operation: \(args)")
            return result(nil)
        }
    }

    private func result(_ stdout: String?) -> ProvisioningProcessResult {
        .init(succeeded: stdout != nil, stdout: stdout.map { $0 + "\n" } ?? "", stderr: "",
              terminationStatus: stdout == nil ? 1 : 0, timedOut: false)
    }
}
