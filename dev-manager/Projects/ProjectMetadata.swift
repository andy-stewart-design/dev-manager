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
    var workspace: Scope?
    let membershipSources: [String]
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

    static func inspect(_ folder: URL, forInstall: Bool = false) -> ProjectMetadata {
        var diagnostics: [ProjectMetadata.Diagnostic] = []
        var package: ProjectMetadata.Scope?
        var repository: ProjectMetadata.Scope?
        var reservationRoot: String?
        var inherited: (scope: ProjectMetadata.Scope, sources: [String])?
        var names: [String] = []
        var bodies: [String: String] = [:]
        var uncertainWorkspace: String?
        do {
            let (paths, components) = try directories(for: folder)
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
            if forInstall {
                inherited = try workspace(in: paths, components: components)
            } else if let root, root.path != selected.path {
                repository = scope(root, manifest: (try? root.manifest()) ?? [:], fallbackFor: local,
                                   diagnostics: &diagnostics)
            }
        } catch {
            if package != nil { uncertainWorkspace = "/" }
            diagnostics.append(error as? ProjectMetadata.Diagnostic ?? problem("Project metadata is unavailable."))
        }
        return .init(registeredFolder: folder, recognized: package != nil, package: package, repository: repository,
                     reservationRoot: reservationRoot, workspace: inherited?.scope, membershipSources: inherited?.sources ?? [], scripts: names,
                     scriptBodies: bodies, uncertainWorkspace: uncertainWorkspace, diagnostics: diagnostics)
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

    private static func directories(for folder: URL) throws -> ([Directory], [String]) {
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
        return (Array(chain.reversed()), components)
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

    private static func workspace(in paths: [Directory], components: [String]) throws -> (scope: ProjectMetadata.Scope, sources: [String])? {
        let selected = paths[0]
        if try selected.entry(".git", directoryAllowed: true) != nil { return nil }
        for (index, directory) in paths.dropFirst().enumerated() {
            guard index < ancestorLimit else { throw problem("Workspace inspection reached the \(ancestorLimit)-ancestor limit.") }
            let boundary = try directory.entry(".git", directoryAllowed: true) != nil
            let manifest = try directory.manifest() ?? [:]
            // Each descriptor step corresponds to one canonical path component.
            let segments = components.suffix(index + 1)
            var answers: [(matches: Bool, source: String)] = []
            if let raw = manifest["workspaces"] {
                // npm array form only; object form (e.g. Yarn) needs explicit interpretation.
                guard let patterns = raw as? [String] else {
                    throw problem("Unsupported workspaces declaration in \(directory.path)/package.json; expected an array.")
                }
                let source = directory.path + "/package.json (workspaces)"
                answers.append((try matches(patterns, segments: segments, source: source), source))
            }
            if let yaml = try directory.bytes("pnpm-workspace.yaml") {
                let source = directory.path + "/pnpm-workspace.yaml"
                answers.append((try matches(pnpmWorkspace(yaml, source: source).patterns, segments: segments, source: source), source))
            }
            if answers.contains(where: \.matches) {
                guard answers.allSatisfy(\.matches) else { throw problem("Workspace declarations disagree on membership in \(directory.path).") }
                var warnings: [ProjectMetadata.Diagnostic] = []
                return (scope(directory, manifest: manifest, diagnostics: &warnings), answers.map(\.source))
            }
            if boundary { return nil }
        }
        return nil
    }

    // Read membership, not pnpm settings. Other values are opaque, including
    // nested maps and lists. Require a simple top-level block mapping so a
    // merge, alias, escaped key or second document cannot hide membership.
    private static func pnpmWorkspace(_ data: Data, source: String) throws -> (patterns: [String], keys: Set<String>) {
        let unsupported = problem("Unsupported workspace membership in \(source): expected simple top-level keys and a simple packages list.")
        guard let text = String(data: data, encoding: .utf8), !data.contains(0) else { throw unsupported }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let horizontal = CharacterSet(charactersIn: " \t")
        func uncomment(_ line: String) -> String {
            // Only used for membership values, where paths cannot contain # or spaces.
            var separated = true
            for index in line.indices {
                let character = line[index]
                if character == "#", separated { return line[..<index].trimmingCharacters(in: horizontal) }
                separated = character == " " || character == "\t"
            }
            return line.trimmingCharacters(in: horizontal)
        }
        func pattern(_ token: String) throws -> String {
            guard token.utf8.count <= tokenLimit + 2 else { throw unsupported }
            let quoted = token.first == "'" || token.first == "\""
            if quoted {
                guard token.count >= 2, token.last == token.first else { throw unsupported }
            } else {
                // Avoid interpreting aliases, tags and YAML implicit scalars as paths.
                let scalars = ["null", "true", "false", "yes", "no", "on", "off", "y", "n", ".inf", "-.inf", ".nan", "-"]
                guard token.first != "*", token.first != "@", !scalars.contains(token.lowercased()),
                      token.range(of: #"\A-?\.?[0-9]"#, options: .regularExpression) == nil else { throw unsupported }
            }
            let value = quoted ? String(token.dropFirst().dropLast()) : token
            guard value.range(of: #"\A[A-Za-z0-9_./@*-]+\z"#, options: .regularExpression) != nil else { throw unsupported }
            return value
        }

        var keys: Set<String> = []
        var active: String?
        var patterns: [String] = []
        var blockPackages = false
        var indentation: Int?
        var emptyMapping = false
        for raw in lines {
            let line = raw.trimmingCharacters(in: horizontal)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard !emptyMapping else { throw unsupported }
            let sequenceItem = line == "-" || line.hasPrefix("- ") || line.hasPrefix("-\t")
            if raw.first == " " || raw.first == "\t" || sequenceItem {
                guard let active else { throw unsupported }
                if active == "packages" {
                    let spaces = raw.prefix(while: { $0 == " " }).count
                    guard blockPackages, sequenceItem, raw.dropFirst(spaces).first == "-",
                          indentation == nil || indentation == spaces, patterns.count < declarationLimit else { throw unsupported }
                    indentation = spaces
                    patterns.append(try pattern(uncomment(String(line.dropFirst()))))
                }
                continue
            }
            guard active != "packages" || !blockPackages || !patterns.isEmpty else { throw unsupported }
            if keys.isEmpty, line.hasPrefix("{"), uncomment(line) == "{}" {
                emptyMapping = true
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { throw unsupported }
            let spelling = line[..<colon].trimmingCharacters(in: horizontal)
            let quoted = spelling.first == "'" || spelling.first == "\""
            if quoted {
                guard spelling.count >= 2, spelling.last == spelling.first else { throw unsupported }
            }
            let key = quoted ? String(spelling.dropFirst().dropLast()) : spelling
            let value = line[line.index(after: colon)...]
            guard key.range(of: #"\A[A-Za-z_$][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil,
                  quoted || value.isEmpty || value.first == " " || value.first == "\t" else { throw unsupported }
            let inserted = keys.insert(key).inserted
            active = key
            guard key == "packages" else { continue }
            guard inserted else { throw unsupported }
            let list = uncomment(String(value))
            blockPackages = list.isEmpty
            if blockPackages { continue }
            guard list.first == "[", list.last == "]" else { throw unsupported }
            let items = list.dropFirst().dropLast().trimmingCharacters(in: horizontal)
            if !items.isEmpty {
                let content = items.hasSuffix(",") ? items.dropLast() : items[...]
                let tokens = content.split(separator: ",", maxSplits: declarationLimit, omittingEmptySubsequences: false)
                guard !tokens.isEmpty, tokens.count <= declarationLimit else { throw unsupported }
                patterns = try tokens.map { try pattern($0.trimmingCharacters(in: horizontal)) }
            }
        }
        guard active != "packages" || !blockPackages || !patterns.isEmpty else { throw unsupported }
        // pnpm adds the root itself. Missing packages defaults to root only;
        // an explicit [] likewise selects no descendants.
        return (patterns, keys)
    }

    private static func workspacePatterns(_ patterns: [String], source: String) throws -> [[String]] {
        guard patterns.count <= declarationLimit else { throw problem("Too many workspace declarations in \(source).") }
        return try patterns.map { pattern in
            guard pattern.utf8.count <= tokenLimit else { throw problem("Workspace pattern too long in \(source).") }
            var parts = pathComponents(pattern, omittingEmpty: false)[...]
            if parts.first == ".", parts.count > 1 { parts = parts.dropFirst() }
            guard parts.count <= 16, parts.allSatisfy({ part in
                part != "." && part != ".." && !part.contains("**") &&
                part.range(of: #"\A[A-Za-z0-9_.@*-]+\z"#, options: .regularExpression) != nil
            }) else {
                throw problem("Unsupported workspace pattern \(String(reflecting: pattern)) in \(source); only relative literals and * within a segment are supported (no exclusions or **).")
            }
            return Array(parts)
        }
    }

    private static func matches(_ patterns: [String], segments: ArraySlice<String>, source: String) throws -> Bool {
        try workspacePatterns(patterns, source: source).contains { parts in
            parts.count == segments.count && zip(parts, segments).allSatisfy { matchesSegment($0, $1) }
        }
    }

    private static func matchesSegment(_ pattern: String, _ segment: String) -> Bool {
        if !pattern.contains("*") { return pattern.utf8.elementsEqual(segment.utf8) }
        if segment.utf8.first == 0x2E, !pattern.hasPrefix(".") { return false }
        // A segment wildcard can never cross a slash. Retry only at the last star,
        // avoiding regex backtracking across a series of repository-controlled stars.
        let glob = Array(pattern.utf8)
        let name = Array(segment.utf8)
        var g = 0
        var n = 0
        var star: Int?
        var consumedByStar = 0
        while n < name.count {
            if g < glob.count, glob[g] == 42 {
                star = g
                consumedByStar = n
                g += 1
            } else if g < glob.count, glob[g] == name[n] {
                g += 1
                n += 1
            } else if let star {
                consumedByStar += 1
                n = consumedByStar
                g = star + 1
            } else {
                return false
            }
        }
        return glob[g...].allSatisfy { $0 == 42 }
    }

}

extension ProjectMetadataReader {
    private static func dependencyMembers(_ patterns: [[String]], root: Directory) throws -> [String: DependencyFileStamp] {
        // Charge each enumerated entry once, even when several declarations match.
        // Keep one stamp pair per member.
        var remainingEntries = 4096
        let memberLimit = 256
        var members: [String: DependencyFileStamp] = [:]

        func walk(_ directory: Directory, _ patterns: [ArraySlice<String>]) throws {
            guard !patterns.isEmpty else { return }
            let groups = Dictionary(grouping: patterns, by: { $0.first! })
            let heads = groups.map { pattern, matches in
                (pattern: pattern, folded: pattern.lowercased(), suffixes: matches.map { $0.dropFirst() })
            }
            let fd = openat(directory.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw problem("Cannot enumerate workspace directory \(directory.path).") }
            guard let stream = fdopendir(fd) else {
                close(fd)
                throw problem("Cannot enumerate workspace directory \(directory.path).")
            }
            defer { closedir(stream) }
            var before = stat()
            guard fstat(fd, &before) == 0 else { throw problem("Cannot inspect workspace directory \(directory.path).") }
            while true {
                errno = 0
                guard let item = readdir(stream) else {
                    guard errno == 0 else { throw problem("Cannot enumerate workspace directory \(directory.path).") }
                    break
                }
                remainingEntries -= 1
                guard remainingEntries >= 0 else { throw problem("Dependency approval reached the 4096-entry workspace limit.") }
                let length = Int(item.pointee.d_namlen)
                guard let name = withUnsafeBytes(of: &item.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }) else {
                    throw problem("Unsupported workspace path in \(directory.path).")
                }
                if name == "." || name == ".." { continue }
                // Do not infer a manager's case/normalization rules from this filesystem.
                let folded = name.precomposedStringWithCanonicalMapping.lowercased()
                var suffixes: [ArraySlice<String>] = []
                for head in heads {
                    if matchesSegment(head.pattern, name) {
                        suffixes.append(contentsOf: head.suffixes)
                    } else if matchesSegment(head.folded, folded) {
                        throw problem("Ambiguous workspace path \(directory.path)/\(name).")
                    }
                }
                guard !suffixes.isEmpty else { continue }
                let path = directory.path + "/" + name
                guard let entry = try directory.entry(name, directoryAllowed: true) else {
                    throw problem("Changed workspace path \(path).")
                }
                if entry.st_mode & S_IFMT == S_IFREG { continue }
                guard name.range(of: #"\A[A-Za-z0-9_.@-]+\z"#, options: .regularExpression) != nil else {
                    throw problem("Unsupported workspace path \(path).")
                }
                let child = try Directory(parent: directory.fd, name: name, path: path)
                var opened = stat()
                guard fstat(child.fd, &opened) == 0, opened.st_dev == entry.st_dev, opened.st_ino == entry.st_ino else {
                    throw problem("Workspace directory changed: \(path).")
                }
                if suffixes.contains(where: \.isEmpty), let manifest = try child.entry("package.json") {
                    guard manifest.st_nlink == 1 else { throw problem("Unsafe hard-linked workspace manifest at \(path).") }
                    members[path] = .init(opened, identityOnly: true)
                    members[path + "/package.json"] = .init(manifest)
                    guard members.count <= 2 * memberLimit else { throw problem("Dependency approval reached the \(memberLimit)-member workspace limit.") }
                }
                try walk(child, suffixes.filter { !$0.isEmpty })
                guard let current = try directory.entry(name, directoryAllowed: true),
                      current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else {
                    throw problem("Workspace directory changed: \(path).")
                }
            }
            var after = stat()
            guard fstat(fd, &after) == 0, DependencyFileStamp(after) == DependencyFileStamp(before) else {
                throw problem("Workspace directory changed during inspection: \(directory.path).")
            }
        }

        try walk(root, patterns.map { $0[...] })
        return members
    }

    // These settings can change the lock reviewed, the workspace affected, or
    // load other tooling before the approved install. Leave ordinary settings
    // (including dependency build policy) to pnpm, as well as its diagnostics.
    private static let pnpmInstallOverrides: [(key: String, kebab: String)] = [
        ("configDependencies", "config-dependencies"),
        ("lockfileDir", "lockfile-dir"), ("sharedWorkspaceLockfile", "shared-workspace-lockfile"),
        ("lockfile", "lockfile"), ("packageLock", "package-lock"),
        ("gitBranchLockfile", "git-branch-lockfile"), ("mergeGitBranchLockfiles", "merge-git-branch-lockfiles"),
        ("mergeGitBranchLockfilesBranchPattern", "merge-git-branch-lockfiles-branch-pattern"),
        ("workspacePackagePatterns", "workspace-package-patterns"), ("global", "global"),
        ("modulesDir", "modules-dir")
    ]

    private static func rejectPnpmInstallOverrides(_ keys: Set<String>, source: String) throws {
        if let setting = pnpmInstallOverrides.first(where: { keys.contains($0.key) || keys.contains($0.kebab) }) {
            throw problem("Cannot review dependency installation with \(setting.key) in \(source).")
        }
    }

    /// Bounded install-only policy. Never open a lockfile or .npmrc. Only the
    /// selected package or a proven, manager-specific root can supply a lock.
    /// Other workspace declarations may change manager discovery.
    static func dependencyInputs(_ metadata: ProjectMetadata, tool: ManagedToolchain.Tool) throws -> DependencyInputs {
        guard let package = metadata.package, metadata.uncertainWorkspace == nil else {
            throw problem("Cannot establish the dependency install workspace.")
        }
        let root = metadata.workspace?.folder ?? package.folder
        let (paths, _) = try directories(for: metadata.registeredFolder)
        guard paths.first?.path == package.folder, paths.last?.path == "/", paths.contains(where: { $0.path == root }) else {
            throw problem("Cannot verify all dependency configuration locations.")
        }
        var manifests: [String: Data] = [:]
        var stamps: [String: DependencyFileStamp] = [:]
        var locks: [String: DependencyFileStamp] = [:]
        var members: [String: DependencyFileStamp] = [:]
        let lockNames = tool == .npm ? ["npm-shrinkwrap.json", "package-lock.json"] : ["pnpm-lock.yaml"]
        for directory in paths {
            let selected = directory.path == package.folder
            let isRoot = directory.path == root
            // Both managers load project .npmrc at their effective root, not
            // throughout the ancestor chain. User/global config is private.
            if isRoot, try directory.entry(".npmrc") != nil {
                throw problem("Dependency installation does not support repository configuration at \(directory.path)/.npmrc.")
            }
            // Keep the install safeguards, but don't bind consent to version hints.
            let stampNames = ["pnpm-workspace.yaml", ".git"] + (selected || isRoot ? [] : ["package.json"])
            for name in stampNames {
                if let entry = try directory.entry(name, directoryAllowed: name == ".git") {
                    // Changes to the contents of a .git directory aren't install inputs.
                    stamps[directory.path + "/" + name] = .init(entry, identityOnly: name == ".git")
                }
            }
            let packageJSON = try directory.manifest()
            if selected && packageJSON == nil { throw problem("Missing project manifest.") }
            let manifest = packageJSON ?? [:]
            if (selected || isRoot), var relevant = packageJSON {
                relevant.removeValue(forKey: "engines")
                relevant.removeValue(forKey: "packageManager")
                manifests[directory.path + "/package.json"] = try JSONSerialization.data(withJSONObject: relevant, options: .sortedKeys)
            }
            if tool == .npm && isRoot && manifest["devEngines"] != nil {
                throw problem("Dependency installation cannot verify manager configuration in \(directory.path)/package.json.")
            }
            if tool == .pnpm && (selected || isRoot) {
                let source = directory.path + "/package.json"
                if manifest["configDependencies"] != nil {
                    try rejectPnpmInstallOverrides(["configDependencies"], source: source)
                }
                if let settings = manifest["pnpm"] as? [String: Any] {
                    try rejectPnpmInstallOverrides(Set(settings.keys), source: source + " (pnpm)")
                }
            }
            if let workspaces = manifest["workspaces"] {
                guard isRoot, tool == .npm, let patterns = workspaces as? [String] else {
                    throw problem("Cannot verify npm workspace effects at \(directory.path).")
                }
                members = try dependencyMembers(workspacePatterns(patterns, source: directory.path + "/package.json"), root: directory)
            } else if isRoot && !selected && tool == .npm {
                throw problem("No proven npm workspace root.")
            }
            if let yaml = try directory.bytes("pnpm-workspace.yaml") {
                guard isRoot, tool == .pnpm else { throw problem("Cannot verify pnpm workspace effects at \(directory.path).") }
                let source = directory.path + "/pnpm-workspace.yaml"
                let workspace = try pnpmWorkspace(yaml, source: source)
                try rejectPnpmInstallOverrides(workspace.keys, source: source)
                members = try dependencyMembers(workspacePatterns(workspace.patterns, source: source), root: directory)
            } else if isRoot && !selected && tool == .pnpm {
                throw problem("No proven pnpm workspace root.")
            }
            // Do not even inspect locks at unrelated ancestors.
            if selected || isRoot {
                for name in lockNames {
                    guard let entry = try directory.entry(name) else { continue }
                    guard isRoot, entry.st_nlink == 1 else {
                        throw problem("Ambiguous or unsafe dependency lockfile at \(directory.path)/\(name).")
                    }
                    locks[directory.path + "/" + name] = .init(entry)
                }
            }
        }
        // The selected package may also appear in the member inventory.
        for path in manifests.keys { members.removeValue(forKey: path) }
        return .init(root: root, manifests: manifests, stamps: stamps, members: members, locks: locks, lockfile: lockNames.map { root + "/" + $0 }.first { locks[$0] != nil })
    }
}

nonisolated struct DependencyInputs: Equatable, Sendable {
    let root: String
    let manifests: [String: Data]
    let stamps: [String: DependencyFileStamp]
    let members: [String: DependencyFileStamp]
    var locks: [String: DependencyFileStamp]
    var lockfile: String?
}

/// Cheap identity + change stamp, not a lockfile parser or adversarial filesystem snapshot.
nonisolated struct DependencyFileStamp: Equatable, Sendable {
    let identity: WorkspaceScope.Directory.Identity
    let size: Int64
    let times: [Int]

    init(_ info: stat, identityOnly: Bool = false) {
        identity = .init(device: info.st_dev, inode: info.st_ino)
        size = identityOnly ? 0 : info.st_size
        times = identityOnly ? [] : [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec,
                                     info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }

    static func executables(_ selection: ManagedToolchain.Selection) throws -> [Self] {
        try [selection.nodeExecutable, selection.managerEntry].map { path in
            var info = stat()
            guard path.path.hasPrefix("/"), lstat(path.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, access(path.path, X_OK) == 0 else { throw ManagedStoreError.stale }
            return Self(info)
        }
    }
}
