import Darwin
import Foundation

/// Declarative inspection only. The selected URL is never replaced by a physical or workspace path.
nonisolated struct ProjectMetadata: Equatable, Sendable {
    struct Diagnostic: Error, Equatable, Sendable {
        enum Level: Equatable, Sendable { case warning, attention }
        let level: Level
        let message: String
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
        let managerEvidence: [Declaration]
    }

    let registeredFolder: URL
    let recognized: Bool
    let package: Scope?
    let workspace: Scope?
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

    static func inspect(_ folder: URL) -> ProjectMetadata {
        var diagnostics: [ProjectMetadata.Diagnostic] = []
        var recognized = false
        var package: ProjectMetadata.Scope?
        var inherited: (scope: ProjectMetadata.Scope, sources: [String])?
        var names: [String] = []
        var bodies: [String: String] = [:]
        var uncertainWorkspace: String? = "/"
        do {
            let (paths, components) = try directories(for: folder)
            do {
                inherited = try workspace(in: paths, components: components)
                uncertainWorkspace = nil
            } catch {
                // A broken nearer declaration doesn't rule out a common higher
                // workspace. Take the whole nearest established repo boundary.
                uncertainWorkspace = paths.first { directory in
                    (try? directory.entry(".git", directoryAllowed: true)) != nil
                }?.path ?? "/"
                diagnostics.append(error as? ProjectMetadata.Diagnostic ?? problem("Workspace scope is unavailable."))
            }
            let selected = paths[0]
            guard let manifest = try selected.manifest() else {
                throw problem("No package.json in the selected folder; use Custom if this is not a Node package.")
            }
            recognized = true
            names = try scripts(in: manifest, source: selected.path + "/package.json", diagnostics: &diagnostics)
            bodies = (manifest["scripts"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            package = try scope(selected, manifest: manifest)
        } catch {
            diagnostics.append(error as? ProjectMetadata.Diagnostic ?? problem("Project metadata is unavailable."))
        }
        return .init(registeredFolder: folder, recognized: recognized, package: package, workspace: inherited?.scope,
                     membershipSources: inherited?.sources ?? [], scripts: names, scriptBodies: bodies, uncertainWorkspace: uncertainWorkspace, diagnostics: diagnostics)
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

    private static func scope(_ directory: Directory, manifest: [String: Any]) throws -> ProjectMetadata.Scope {
        let source = directory.path + "/package.json"
        func declaration(_ raw: Any?, source: String) throws -> ProjectMetadata.Declaration? {
            guard let raw else { return nil }
            guard let value = raw as? String, !value.isEmpty, value.utf8.count <= tokenLimit else {
                throw problem("Unsupported declaration in \(source): expected a bounded, nonempty string.")
            }
            return .init(value: value, source: source)
        }

        let manager = try declaration(manifest["packageManager"], source: source + " (packageManager)")
        var engines: [ManagedToolchain.Tool: ProjectMetadata.Declaration] = [:]
        if let raw = manifest["engines"] {
            guard let map = raw as? [String: Any], map.count <= declarationLimit else {
                throw problem("Unsupported engines object in \(source).")
            }
            for tool in [ManagedToolchain.Tool.node, .npm, .pnpm] {
                engines[tool] = try declaration(map[tool.rawValue], source: source + " (engines.\(tool.rawValue))")
            }
        }
        let selectors = try [".nvmrc", ".node-version"].compactMap { name -> ProjectMetadata.Declaration? in
            guard let data = try directory.bytes(name) else { return nil }
            let source = directory.path + "/" + name
            guard data.count <= tokenLimit, let text = String(data: data, encoding: .utf8) else {
                throw problem("Unsupported Node selector in \(source).")
            }
            return try declaration(text.trimmingCharacters(in: .whitespacesAndNewlines), source: source)
        }
        let markers = [("package-lock.json", "npm"), ("npm-shrinkwrap.json", "npm"), ("pnpm-lock.yaml", "pnpm"),
                       ("yarn.lock", "yarn"), (".yarnrc.yml", "yarn"), (".yarnrc", "yarn"),
                       ("bun.lock", "bun"), ("bun.lockb", "bun"), ("bunfig.toml", "bun")]
        let evidence = try markers.compactMap { name, manager -> ProjectMetadata.Declaration? in
            guard try directory.entry(name) != nil else { return nil }
            return .init(value: manager, source: directory.path + "/" + name)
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
                answers.append((try matches(pnpmPatterns(yaml, source: source), segments: segments, source: source), source))
            }
            if answers.contains(where: \.matches) {
                guard answers.allSatisfy(\.matches) else { throw problem("Workspace declarations disagree on membership in \(directory.path).") }
                return (try scope(directory, manifest: manifest), answers.map(\.source))
            }
            if boundary { return nil }
        }
        return nil
    }

    private static func pnpmPatterns(_ data: Data, source: String) throws -> [String] {
        let unsupported = problem("Unsupported \(source): expected a packages: block with simple dash-list entries.")
        guard let text = String(data: data, encoding: .utf8),
              text.utf8.allSatisfy({ $0 == 9 || $0 == 10 || $0 == 13 || (32...126).contains($0) }) else { throw unsupported }
        var header = false
        var empty = false
        var indentation: Int?
        var patterns: [String] = []
        let lines = text.split(maxSplits: 1024, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count <= 1024 else { throw unsupported }
        for raw in lines {
            guard raw.utf8.count <= 1024 else { throw unsupported }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let content = line.replacingOccurrences(of: #"[ \t]+#.*$"#, with: "", options: .regularExpression)
            if !header, raw.first != " ", raw.first != "\t", content == "packages:" || content == "packages: []" {
                header = true
                empty = content == "packages: []"
                continue
            }
            let spaces = raw.prefix(while: { $0 == " " }).count
            guard header, !empty, indentation == nil || spaces == indentation,
                  raw.dropFirst(spaces).hasPrefix("- "), content.hasPrefix("- "),
                  patterns.count < declarationLimit else { throw unsupported }
            indentation = spaces
            var pattern = content.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if let quote = pattern.first, quote == "'" || quote == "\"" {
                guard pattern.count >= 2, pattern.last == quote else { throw unsupported }
                pattern = String(pattern.dropFirst().dropLast())
            } else {
                // Alias, tag, and implicit scalar-looking inputs must be quoted as literals.
                let scalars = ["null", "true", "false", "yes", "no", "on", "off", "y", "n", ".inf", "-.inf", ".nan"]
                guard pattern.first != "*", pattern.first != "@", pattern.first != "!",
                      !scalars.contains(pattern.lowercased()),
                      pattern.range(of: #"\A-?[0-9]"#, options: .regularExpression) == nil else { throw unsupported }
            }
            patterns.append(pattern)
        }
        guard header, empty || !patterns.isEmpty else { throw unsupported }
        return patterns
    }

    private static func matches(_ patterns: [String], segments: ArraySlice<String>, source: String) throws -> Bool {
        guard patterns.count <= declarationLimit else { throw problem("Too many workspace declarations in \(source).") }
        var matched = false
        for pattern in patterns {
            guard pattern.utf8.count <= tokenLimit else { throw problem("Workspace pattern too long in \(source).") }
            var parts = pathComponents(pattern, omittingEmpty: false)[...]
            if parts.first == ".", parts.count > 1 { parts = parts.dropFirst() }
            guard parts.count <= 16, parts.allSatisfy({ part in
                part != "." && part != ".." && !part.contains("**") &&
                part.range(of: #"\A[A-Za-z0-9_.@*-]+\z"#, options: .regularExpression) != nil
            }) else {
                throw problem("Unsupported workspace pattern \(String(reflecting: pattern)) in \(source); only relative literals and * within a segment are supported (no exclusions or **).")
            }
            if parts.count == segments.count, zip(parts, segments).allSatisfy({ pattern, segment in
                matchesSegment(pattern, segment)
            }) { matched = true }
        }
        return matched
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
