import Darwin
import Foundation

/// Declarative inspection only. The selected URL is never replaced by a physical or workspace path.
nonisolated struct ProjectMetadata: Equatable, Sendable {
    struct Diagnostic: LocalizedError, Equatable, Sendable {
        enum Level: Equatable, Sendable { case warning, attention }
        let level: Level
        let message: String
        var errorDescription: String? { message }
    }

    struct Declaration: Equatable, Sendable {
        let value: String
        let source: String
    }

    struct Scope: Equatable, Sendable {
        let folder: String
        let selectors: [Declaration]
        let engines: [ManagedToolchain.Tool: Declaration]
        let manager: Declaration?
        var managerEvidence: [Declaration]
    }

    let registeredFolder: URL
    let recognized: Bool
    var package: Scope?
    var repository: Scope?
    var reservationRoot: String?
    let scripts: [String]
    let scriptBodies: [String: String]
    let uncertainWorkspace: String?
    let diagnostics: [Diagnostic]
}

nonisolated enum ProjectMetadataReader {
    private static let byteLimit = 1_048_576
    private static let ancestorLimit = 32
    private static let declarationLimit = 128
    private static let tokenLimit = 256

    static func inspect(_ folder: URL) -> ProjectMetadata {
        var diagnostics: [ProjectMetadata.Diagnostic] = []
        var package: ProjectMetadata.Scope?
        var repository: ProjectMetadata.Scope?
        var reservationRoot: String?
        var names: [String] = []
        var bodies: [String: String] = [:]
        var uncertainWorkspace: String?
        do {
            let paths = try directories(for: folder)
            let selected = paths[0]
            // Reserve a shared physical ancestor without interpreting workspace patterns.
            // A non-Git ancestor marker is never a source of version suggestions.
            var root: Directory?
            do {
                root = try checkout(in: paths)
                if root?.path != selected.path {
                    for ancestor in paths.dropFirst() {
                        if try ancestor.entry("package.json") != nil || ancestor.entry("pnpm-workspace.yaml") != nil {
                            reservationRoot = ancestor.path
                        }
                        if ancestor.path == root?.path { break }
                    }
                }
            } catch {
                uncertainWorkspace = "/"
                diagnostics.append(.init(level: .warning, message: error.localizedDescription))
            }
            guard let manifest = try selected.manifest() else {
                throw problem("No package.json in the selected folder.")
            }
            names = try scripts(in: manifest, source: selected.path + "/package.json", diagnostics: &diagnostics)
            bodies = (manifest["scripts"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            let local = scope(selected, manifest: manifest, diagnostics: &diagnostics)
            package = local
            if let root, root.path != selected.path {
                repository = scope(root, manifest: (try? root.manifest()) ?? [:], fallbackFor: local,
                                   diagnostics: &diagnostics)
            }
        } catch {
            diagnostics.append(error as? ProjectMetadata.Diagnostic ?? problem("Project metadata is unavailable."))
        }
        return .init(registeredFolder: folder, recognized: package != nil, package: package, repository: repository,
                     reservationRoot: reservationRoot, scripts: names,
                     scriptBodies: bodies, uncertainWorkspace: uncertainWorkspace, diagnostics: diagnostics)
    }

    /// Find the nearest checkout without requiring a package.json or reading Git configuration.
    static func checkoutRoot(for folder: URL) throws -> URL? {
        try checkout(in: directories(for: folder)).map { URL(filePath: $0.path, directoryHint: .isDirectory) }
    }

    private static func checkout(in paths: [Directory]) throws -> Directory? {
        for (index, directory) in paths.enumerated() {
            guard index <= ancestorLimit else { throw problem("Checkout search reached the ancestor limit.") }
            if try directory.entry(".git", directoryAllowed: true) != nil { return directory }
        }
        return nil
    }

    private static func problem(_ message: String) -> ProjectMetadata.Diagnostic { .init(level: .attention, message: message) }

    // A slash followed by a combining mark need not be its own Swift Character.
    private static func pathComponents(_ path: String, omittingEmpty: Bool = true) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: omittingEmpty)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private static func directories(for folder: URL) throws -> [Directory] {
        guard folder.isFileURL, folder.path.utf8.first == 0x2F, !folder.path.contains("\0"),
              let resolved = realpath(folder.path, nil) else { throw problem("Cannot access the selected folder.") }
        defer { free(resolved) }
        guard let physical = String(validatingCString: resolved) else { throw problem("Unsupported selected folder path.") }
        // Hold directory descriptors so no subsequent metadata read follows a swapped directory alias.
        // Keep only the selected directory and its bounded ancestor chain (plus one limit sentinel).
        var chain = [try Directory(parent: AT_FDCWD, name: "/", path: "/")]
        let components = pathComponents(physical)
        for name in components {
            let parent = chain.last!
            let path = parent.path == "/" ? "/" + name : parent.path + "/" + name
            chain.append(try Directory(parent: parent.fd, name: name, path: path))
            if chain.count > ancestorLimit + 2 { chain.removeFirst() }
        }
        return Array(chain.reversed())
    }

    private final class Directory {
        let fd: Int32
        let path: String

        init(parent: Int32, name: String, path: String) throws {
            let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw problem("Cannot access directory: \(path)") }
            fd = descriptor
            self.path = path
        }

        deinit { close(fd) }

        func entry(_ name: String, directoryAllowed: Bool = false) throws -> stat? {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw problem("Cannot inspect \(path)/\(name).")
            }
            let kind = info.st_mode & S_IFMT
            // Reject even contained metadata symlinks: this avoids guessing the scope of an
            // aliased declaration before workspace membership is known. Never open their targets.
            guard kind == S_IFREG || (directoryAllowed && kind == S_IFDIR) else {
                throw problem("Unsafe \(path)/\(name): expected a normal file\(directoryAllowed ? " or directory" : ""); metadata symlinks are not supported.")
            }
            return info
        }

        func bytes(_ name: String) throws -> Data? {
            guard let original = try entry(name) else { return nil }
            let source = "\(path)/\(name)"
            let oversized = problem("\(source) exceeds the 1 MiB metadata limit.")
            guard original.st_nlink == 1 else { throw problem("Unsafe \(source): hard-linked metadata is not supported.") }
            guard original.st_size <= byteLimit else { throw oversized }
            let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw problem("Cannot safely open \(source).") }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_dev == original.st_dev, info.st_ino == original.st_ino, info.st_nlink == 1 else {
                throw problem("\(source) changed before it could be read safely.")
            }
            guard info.st_size <= byteLimit else { throw oversized }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            var reads = 0
            while data.count < byteLimit {
                // Bound even unusually short reads. Recheck size, not an extra byte, at the cap.
                reads += 1
                guard reads <= 256 else { throw problem("Cannot read \(source) within the metadata read limit.") }
                let count = read(file, &buffer, min(buffer.count, byteLimit - data.count))
                guard count >= 0 else { throw problem("Cannot read \(source).") }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            var after = stat()
            guard fstat(file, &after) == 0 else { throw problem("Cannot recheck \(source).") }
            guard after.st_size <= byteLimit else { throw oversized }
            guard after.st_size == info.st_size, after.st_size == data.count, after.st_nlink == 1,
                  after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
                throw problem("\(source) changed while being read.")
            }
            return data
        }

        func manifest() throws -> [String: Any]? {
            guard let data = try bytes("package.json") else { return nil }
            let source = "\(path)/package.json"
            // JSONSerialization also accepts UTF-16/32. Require UTF-8 so the lexical
            // check and Foundation see the same syntax; raw NUL is never valid JSON.
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
                throw problem("Invalid or unsupported encoding in \(source): expected UTF-8 JSON.")
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw problem("Malformed \(source): expected a JSON object.")
            }
            try rejectDuplicateKeys(in: data, source: source)
            return object
        }
    }

    // Foundation validates syntax first. Scan the size-limited bytes once, tracking
    // keys per open object. Only string tokens followed by a colon can be keys.
    static func rejectDuplicateKeys(in data: Data, source: String) throws {
        let bytes = Array(data)
        var objects: [Set<String>] = []
        var i = 0
        while i < bytes.count {
            switch bytes[i] {
            case 0x7B: objects.append([]) // {
            case 0x7D: // }
                guard objects.popLast() != nil else { throw problem("Malformed object in \(source).") }
            case 0x22: // "
                let start = i
                i += 1
                while i < bytes.count, bytes[i] != 0x22 {
                    i += bytes[i] == 0x5C ? 2 : 1 // Skip escaped bytes, including quotes.
                }
                guard i < bytes.count else { throw problem("Malformed string in \(source).") }
                let end = i + 1
                i = end
                while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
                if i < bytes.count, bytes[i] == 0x3A {
                    guard !objects.isEmpty,
                          let key = try? JSONSerialization.jsonObject(with: Data(bytes[start..<end]), options: .fragmentsAllowed) as? String else {
                        throw problem("Malformed object key in \(source).")
                    }
                    guard objects[objects.count - 1].insert(key).inserted else {
                        throw problem("Duplicate JSON key \(String(reflecting: key)) in \(source).")
                    }
                }
                continue
            default: break
            }
            i += 1
        }
    }

    private static func scope(_ directory: Directory, manifest: [String: Any],
                              fallbackFor local: ProjectMetadata.Scope? = nil, diagnostics: inout [ProjectMetadata.Diagnostic]) -> ProjectMetadata.Scope {
        let source = directory.path + "/package.json"
        func declaration(_ raw: Any?, source: String) -> ProjectMetadata.Declaration? {
            guard let raw else { return nil }
            guard let value = raw as? String, !value.isEmpty, !value.contains("\0"), value.utf8.count <= tokenLimit else {
                diagnostics.append(.init(level: .warning, message: "Ignored invalid hint in \(source)."))
                return nil
            }
            return .init(value: value, source: source)
        }

        let needsManager = local?.manager == nil && local?.managerEvidence.isEmpty != false
        let manager = needsManager ? declaration(manifest["packageManager"], source: source + " (packageManager)") : nil
        var engines: [ManagedToolchain.Tool: ProjectMetadata.Declaration] = [:]
        if let map = manifest["engines"] as? [String: Any] {
            for tool in [ManagedToolchain.Tool.node, .npm, .pnpm] where local?.engines[tool] == nil {
                engines[tool] = declaration(map[tool.rawValue], source: source + " (engines.\(tool.rawValue))")
            }
        }
        var selectors: [ProjectMetadata.Declaration] = []
        for name in [".nvmrc", ".node-version"] where local?.selectors.isEmpty != false {
            do {
                guard let data = try directory.bytes(name) else { continue }
                let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard data.count <= tokenLimit, let value, let hint = declaration(value, source: directory.path + "/" + name)
                else { continue }
                selectors.append(hint)
            } catch {
                diagnostics.append(.init(level: .warning, message: error.localizedDescription))
            }
        }
        let markers = [("package-lock.json", "npm"), ("npm-shrinkwrap.json", "npm"),
                       ("pnpm-lock.yaml", "pnpm"), ("pnpm-workspace.yaml", "pnpm"),
                       ("yarn.lock", "yarn"), (".yarnrc.yml", "yarn"), (".yarnrc", "yarn"),
                       ("bun.lock", "bun"), ("bun.lockb", "bun"), ("bunfig.toml", "bun")]
        let evidence = (needsManager ? markers : []).compactMap { name, manager -> ProjectMetadata.Declaration? in
            do {
                guard try directory.entry(name) != nil else { return nil }
                return .init(value: manager, source: directory.path + "/" + name)
            } catch {
                diagnostics.append(.init(level: .warning, message: error.localizedDescription))
                return nil
            }
        }
        return .init(folder: directory.path, selectors: selectors, engines: engines, manager: manager, managerEvidence: evidence)
    }

    private static func scripts(in manifest: [String: Any], source: String,
                                diagnostics: inout [ProjectMetadata.Diagnostic]) throws -> [String] {
        guard let raw = manifest["scripts"] else { return [] }
        guard let map = raw as? [String: Any], map.count <= declarationLimit else {
            throw problem("Unsupported scripts object in \(source).")
        }
        let names = map.keys.sorted().filter {
            guard let body = map[$0] as? String, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ManagedToolchain.supportsScriptName($0) else { return false }
            return true
        }
        if names.count != map.count {
            diagnostics.append(.init(level: .warning, message: "Some scripts in \(source) have unsupported names or empty or invalid values."))
        }
        return names
    }

    /// Inspect possible configuration locations, never workspace members. Managers
    /// can discover a workspace above a nested checkout, so continue to /.
    static func dependencyInputs(_ folder: URL, tool: ManagedToolchain.Tool) throws -> DependencyInputs {
        let paths = try directories(for: folder)
        guard paths.last?.path == "/" else { throw problem("Cannot check all enclosing install locations.") }
        let selected = paths[0]
        let root = try checkout(in: paths) ?? selected
        var outside = false
        var exclusive = false
        var configuration: [String: Data] = [:]
        for directory in paths {
            let path = directory.path
            let local = directory === selected
            let yaml = tool == .pnpm ? try directory.bytes("pnpm-workspace.yaml") : nil
            let manifest = (local || tool == .npm || yaml != nil) ? try directory.manifest() : nil
            guard !local || manifest != nil else { throw problem("Missing package.json in the selected folder.") }
            let workspace = tool == .npm ? manifest?["workspaces"] != nil : yaml != nil
            if workspace {
                guard !outside else {
                    throw problem("An enclosing workspace at \(path) is outside the install folder or checkout. Review it before installing outside Dev Manager.")
                }
                // Even a simple pattern can include a symlink into another checkout.
                exclusive = true
            }
            if directory === root { outside = true }
            guard local || workspace else { continue }
            try checkInstallPaths(directory, tool: tool)
            if let npmrc = try directory.bytes(".npmrc") {
                // Some workspace templates ship a blank .npmrc. No settings to interpret.
                let source = path + "/.npmrc"
                guard npmrc.allSatisfy({ $0 == 0x20 || (0x09...0x0D).contains($0) }) else {
                    throw problem("Dev Manager can only install dependencies with a blank .npmrc. Check \(source).")
                }
                configuration[source] = npmrc
            }
            if let yaml {
                let source = path + "/pnpm-workspace.yaml"
                try checkPnpmConfiguration(yaml, source: source)
                configuration[source] = yaml
            }
            if var manifest {
                let source = path + "/package.json"
                if tool == .pnpm {
                    let settings = manifest["pnpm"] as? [String: Any] ?? [:]
                    if manifest["configDependencies"] != nil || settings.keys.contains(where: isPnpmOverride) {
                        throw problem("Cannot review dependency installation with a path or startup override in \(source).")
                    }
                }
                // Managers enforce project policy (including npm's devEngines).
                // Keep it in the approval snapshot without evaluating compatibility.
                // Only advisory tool hints are excluded.
                manifest.removeValue(forKey: "engines")
                manifest.removeValue(forKey: "packageManager")
                configuration[source] = try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys)
            }
        }
        let scope = try WorkspaceScope(folder: folder, reservationRoot: root.path, exclusive: exclusive)
        return .init(scope: scope, configuration: configuration)
    }

    private static func checkInstallPaths(_ directory: Directory, tool: ManagedToolchain.Tool) throws {
        if let modules = try directory.entry("node_modules", directoryAllowed: true),
           modules.st_mode & S_IFMT != S_IFDIR {
            throw problem("Expected a normal directory at \(directory.path)/node_modules.")
        }
        // Reject aliases without reading, selecting or recording a lockfile.
        let names = tool == .npm ? ["npm-shrinkwrap.json", "package-lock.json"] : ["pnpm-lock.yaml"]
        for name in names {
            if let info = try directory.entry(name), info.st_nlink != 1 {
                throw problem("Unsafe hard-linked file at \(directory.path)/\(name).")
            }
        }
    }

    private static func isPnpmOverride(_ token: String) -> Bool {
        switch token.lowercased().replacingOccurrences(of: "-", with: "") {
        case "configdependencies", "lockfiledir", "modulesdir", "virtualstoredir", "storedir",
             "global", "globaldir", "globalbindir": true
        default: false
        }
    }

    // A conservative safety screen, not a YAML parser. Don't interpret patterns,
    // aliases, build settings or lockfile policy. Escapes can disguise a setting.
    private static func checkPnpmConfiguration(_ data: Data, source: String) throws {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0"), !text.contains("\\") else {
            throw problem("Cannot check escaped or non-UTF-8 settings in \(source) before installation.")
        }
        for word in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }) {
            if isPnpmOverride(String(word)) {
                throw problem("Cannot review dependency installation with \(word) in \(source).")
            }
        }
    }
}

nonisolated struct DependencyInputs: Equatable, Sendable {
    let scope: WorkspaceScope
    let configuration: [String: Data]
}
