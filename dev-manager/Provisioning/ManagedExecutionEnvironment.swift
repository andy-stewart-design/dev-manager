import Darwin
import Foundation

/// Builds the exact project workload separately from private tool checks. The
/// prepared script owns the launch directory until process cleanup is confirmed.
nonisolated struct ManagedExecutionEnvironment {
    typealias Context = (cwd: URL, environment: [String: String])
    typealias Pin = ManagedToolchain.Pin
    private typealias Attention = ManagedToolchain.Attention
    static let systemPath = "/usr/bin:/bin"

    enum Workload {
        case script(String)
        case install(ManagedToolchain.DependencyInstallCommand)
    }

    let prepared: PreparedScript

    // Prevent pnpm from handing off to a different manager.
    static let pnpmSelectionArguments = ["--pm-on-fail=ignore"]

    init(selection: ManagedToolchain.Selection, workload: Workload, folder: URL, context: Context,
         userEnvironment: [String: String]) throws {
        let pin = selection.manager
        let npm = pin.tool == .npm
        let executable = npm ? selection.nodeExecutable : selection.managerEntry
        let launch = context.cwd.appendingPathComponent(UUID().uuidString)
        let bin = launch.appendingPathComponent("bin")
        let shell = launch.appendingPathComponent("script-shell")
        guard !bin.path.contains(":") else { throw Attention.workloadBlocked }

        // The runtime setting preserves the selected Node for Start and nested
        // commands; Install also has the explicit --no-runtime argument.
        var env = userEnvironment
        let path = env["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? Self.systemPath
        env["PATH"] = bin.path + ":" + path
        env["PWD"] = folder.path
        if !npm {
            env = env.filter { $0.key.lowercased() != "pnpm_config_runtime" }
            env["pnpm_config_runtime"] = "false"
        }
        let managerArguments = npm ? [selection.managerEntry.path] : Self.pnpmSelectionArguments

        let arguments: [String]
        let outputCommand: String?
        switch workload {
        case .script(let script):
            arguments = managerArguments + ["run", "--", script]
            let displayScript = script.allSatisfy { $0.isLetter || $0.isNumber || "-_.:".contains($0) }
                ? script : script.debugDescription
            outputCommand = "\(pin.tool.rawValue) run \(displayScript)"
        case .install(let command):
            guard command.selection == selection, command.executable == executable else { throw ManagedStoreError.stale }
            arguments = command.arguments
            outputCommand = nil
        }
        guard mkdir(launch.path, 0o700) == 0 else { throw Attention.workloadBlocked }
        do {
            guard mkdir(bin.path, 0o700) == 0 else { throw Attention.workloadBlocked }
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("node"),
                                                       withDestinationURL: selection.nodeExecutable)
            // Pin npm to the selected Node and CLI, and pnpm to its standalone entry.
            // Only fixed paths and controls are quoted here. Forward script arguments literally.
            let manager = ([executable.path] + managerArguments).map(Self.quoted).joined(separator: " ")
            try Self.writeWrapper(bin.appendingPathComponent(pin.tool.rawValue), body: "exec \(manager) \"$@\"")
            // Leave manager-configured shells alone unless a local bin would
            // shadow a selected tool after the manager prepends project bins.
            if Self.hasToolShadow(in: folder, manager: pin.tool.rawValue) {
                let keys = npm ? ["npm_config_script_shell"] : ["pnpm_config_script_shell", "npm_config_script_shell"]
                let delegate = keys.compactMap { key in
                    env.first { $0.key.lowercased() == key && !$0.value.isEmpty }?.value
                }.first ?? "/bin/sh"
                env = env.filter { !keys.contains($0.key.lowercased()) }
                for key in keys { env[key] = shell.path }
                let body = "PATH=\(Self.quoted(bin.path))${PATH:+:$PATH}\nexport PATH\nexec \(Self.quoted(delegate)) \"$@\""
                try Self.writeWrapper(shell, body: body)
            }
        } catch {
            try? FileManager.default.removeItem(at: launch)
            throw error
        }
        prepared = .init(invocation: .init(executable: executable, arguments: arguments, folder: folder, environment: env),
                         launchDirectory: launch, outputCommand: outputCommand)
    }

    private static func hasToolShadow(in folder: URL, manager: String) -> Bool {
        var directory = folder.resolvingSymlinksInPath()
        while directory.path != "/" && !directory.path.isEmpty {
            let bin = directory.appendingPathComponent("node_modules/.bin")
            if ["node", manager].contains(where: { access(bin.appendingPathComponent($0).path, X_OK) == 0 }) {
                return true
            }
            directory.deleteLastPathComponent()
        }
        return false
    }

    private static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func writeWrapper(_ url: URL, body: String) throws {
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url, options: .withoutOverwriting)
        guard chmod(url.path, 0o500) == 0 else { throw Attention.workloadBlocked }
    }

    /// Inventory checks precede selection and need no launch directory.
    static func managerProbe(_ pin: Pin?, entry: URL, node: URL?, context: Context) throws -> StructuredInvocation {
        var env = try managerEnvironment(pin, context: context)
        if let node {
            let nodeBin = node.deletingLastPathComponent().path
            guard !nodeBin.contains(":") else { throw Attention.workloadBlocked }
            env["PATH"] = nodeBin + ":" + systemPath
        }
        let executable: URL
        if pin?.tool == .pnpm { executable = entry }
        else if let node { executable = node }
        else { throw Attention.workloadBlocked }
        return .init(executable: executable, arguments: try managerArguments(pin, entry: entry) + ["--version"],
                     folder: context.cwd, environment: env)
    }

    private static func managerArguments(_ pin: Pin?, entry: URL) throws -> [String] {
        guard let pin, pin.tool == .pnpm else { return [entry.path, "--offline", "--workspaces=false"] }
        switch pin.majorVersion {
        case 11:
            // The CLI override, unlike the environment, also prevents cached
            // config dependencies from being installed before the script runs.
            return ["--pm-on-fail=ignore", "--config.config-dependencies=false"]
        case 12:
            return ["--pm-on-fail=ignore", "--runtime-on-fail=ignore", "--ignore-pnpmfile", "--offline",
                    "--config.verify-deps-before-run=false", "--config.shell-emulator=false"]
        default: throw Attention.unsupported(pin.name)
        }
    }

    private static func managerEnvironment(_ pin: Pin?, context: Context) throws -> [String: String] {
        var env = context.environment
        env["npm_config_offline"] = "true"
        env["npm_config_update_notifier"] = "false"
        // npm requires separate paths for its user and global config sources.
        env["npm_config_userconfig"] = try emptyManagerConfig("npm-user.conf", in: context.cwd)
        env["npm_config_globalconfig"] = try emptyManagerConfig("npm-global.conf", in: context.cwd)
        if let pin, pin.tool == .pnpm {
            guard pin.supported else { throw Attention.unsupported(pin.name) }
            env["pnpm_config_verify_deps_before_run"] = "false"
            env["pnpm_config_offline"] = "true"
            env["pnpm_config_pm_on_fail"] = "ignore"
            env["pnpm_config_runtime_on_fail"] = "ignore"
            env["pnpm_config_ignore_pnpmfile"] = "true"
            env["pnpm_config_runtime"] = "false"
            env["pnpm_config_shell_emulator"] = "false"
        }
        return env
    }

    private static func emptyManagerConfig(_ name: String, in directory: URL) throws -> String {
        let path = directory.appendingPathComponent(name).path
        // Initialize on first use, including for existing stores; never truncate existing files.
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        if fd >= 0 {
            close(fd)
        } else if errno != EEXIST {
            throw Attention.unverified(path)
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
              info.st_nlink == 1, info.st_size == 0 else {
            throw Attention.unverified(path)
        }
        return path
    }
}
