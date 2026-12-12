import Darwin
import Foundation

/// Builds the offline check and the exact workload that will follow it. The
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

    let probe: StructuredInvocation
    let prepared: PreparedScript

    init(selection: ManagedToolchain.Selection, workload: Workload, folder: URL, context: Context) throws {
        let pin = selection.manager
        let npm = pin.tool == .npm
        let executable = npm ? selection.nodeExecutable : selection.managerEntry
        let launch = context.cwd.appendingPathComponent(UUID().uuidString)
        let bin = launch.appendingPathComponent("bin")
        let shell = launch.appendingPathComponent("script-shell")
        guard !bin.path.contains(":") else { throw Attention.workloadBlocked }

        var env = try Self.managerEnvironment(pin, context: context)
        env["PATH"] = bin.path + ":" + Self.systemPath
        env["npm_config_script_shell"] = shell.path
        if !npm { env["pnpm_config_script_shell"] = shell.path }
        let shellFlag = "--script-shell=" + shell.path
        var controls = try Self.managerArguments(pin, entry: selection.managerEntry)
        if npm { controls.append(shellFlag) }

        let arguments: [String]
        let outputCommand: String?
        let nestedArguments: [String]
        let offline: [String: String]
        switch workload {
        case .script(let script):
            if pin.tool == .pnpm, pin.majorVersion == 12 {
                // pnpm 12 resolves config dependencies before applying CLI config
                // overrides. Isolate both metadata (can write a lock) and packages
                // (can install from a lock), without disabling workspace scripts.
                env["pnpm_config_cache_dir"] = launch.appendingPathComponent("cache").path
                controls.append("--store-dir=" + launch.appendingPathComponent("store").path)
            }
            offline = env
            arguments = controls + [npm ? "run-script" : "run", "--", script]
            // Nested npm scripts may explicitly target a workspace.
            nestedArguments = npm ? [selection.managerEntry.path, "--offline", shellFlag] : controls
            let displayScript = script.allSatisfy { $0.isLetter || $0.isNumber || "-_.:".contains($0) }
                ? script : script.debugDescription
            outputCommand = "\(pin.tool.rawValue) run \(displayScript)"
        case .install(let command):
            // Never probe in the mutable checkout or change the approved argv.
            guard command.selection == selection, command.executable == executable else { throw ManagedStoreError.stale }
            arguments = command.arguments
            nestedArguments = npm ? [selection.managerEntry.path, shellFlag] : ["--pm-on-fail=ignore"]
            outputCommand = nil
            offline = env
            env["npm_config_offline"] = "false"
            if !npm { env["pnpm_config_offline"] = "false" }
        }

        // Even --version can install cached pnpm config dependencies in a checkout.
        probe = .init(executable: executable, arguments: controls + ["--version"], folder: context.cwd, environment: offline)
        prepared = .init(invocation: .init(executable: executable, arguments: arguments, folder: folder, environment: env),
                         launchDirectory: launch, outputCommand: outputCommand)

        guard mkdir(launch.path, 0o700) == 0 else { throw Attention.workloadBlocked }
        do {
            guard mkdir(bin.path, 0o700) == 0 else { throw Attention.workloadBlocked }
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("node"),
                                                       withDestinationURL: selection.nodeExecutable)
            // Pin npm to the selected Node and CLI, and pnpm to its standalone entry.
            // Only fixed paths and controls are quoted here. Forward script arguments literally.
            let manager = ([executable.path] + nestedArguments).map(Self.quoted).joined(separator: " ")
            // Some pnpm 11 releases ignore config overrides for --version.
            // Run plain version queries outside the checkout, even from a nested script.
            let versionCheck = npm ? "" : """
            if [ "$#" -eq 1 ]; then
              case "$1" in -v|--version) cd \(Self.quoted(context.cwd.path)) || exit 1 ;; esac
            fi
            """
            try Self.writeWrapper(bin.appendingPathComponent(pin.tool.rawValue), body: versionCheck + "\nexec \(manager) \"$@\"")
            // Both managers put project bins first before entering the lifecycle shell.
            // Restore the selected pair without hiding other project executables.
            try Self.writeWrapper(shell, body: "PATH=\(Self.quoted(bin.path))${PATH:+:$PATH}\nexport PATH\nexec /bin/sh \"$@\"")
        } catch {
            try? prepared.removeLaunchDirectory()
            throw error
        }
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
