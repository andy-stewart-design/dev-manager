import Combine
import Darwin
import Foundation

@MainActor
final class ProjectStore: ObservableObject {
    static let schemaVersion = 4
    private var loadedBytes: Data?
    private static let settingsByteLimit = 1024 * 1024

    @Published private(set) var projects: [Project] = []
    @Published private(set) var errorMessage: String?

    let settingsURL: URL
    private(set) var isReadOnly = false

    private struct Settings: Codable {
        let schemaVersion: Int
        let projects: [Project]
    }

    init(settingsURL: URL? = nil) {
        self.settingsURL = settingsURL ?? Self.defaultSettingsURL()
        load()
    }

    static func defaultSettingsURL(fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return applicationSupport
            .appendingPathComponent("Dev Manager", isDirectory: true)
            .appendingPathComponent("projects.json", isDirectory: false)
    }

    /// Register the optional Start script and both tool choices in a single write, before setup.
    func addProject(folderURL: URL, guidedScript: String?, selection: GuidedVersions) throws -> Project {
        guard !isReadOnly else { throw ProjectStoreError.readOnly }
        try Project.validate(folderURL: folderURL)
        let folder = folderURL.standardizedFileURL
        let metadata = ProjectMetadataReader.inspect(folder)
        guard metadata.recognized, guidedScript.map(metadata.scripts.contains) ?? true else {
            throw ProjectStoreError.invalidFormat
        }
        let project = Project(id: UUID(), folderPath: folder.path, guidedScript: guidedScript, guidedVersions: selection)
        try save(projects + [project])
        return project
    }

    func saveSelection(_ selection: GuidedVersions, script: String?, for projectID: UUID) throws {
        guard !isReadOnly else { throw ProjectStoreError.readOnly }
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else {
            throw ProjectStoreError.projectNotFound
        }
        guard projects[index].isGuided, script.map(ManagedToolchain.supportsScriptName) ?? true else {
            throw ProjectStoreError.invalidFormat
        }
        var updated = projects
        updated[index].guidedScript = script
        updated[index].guidedVersions = selection
        try save(updated)
    }

    func removeProject(id projectID: UUID) throws {
        guard !isReadOnly else {
            throw ProjectStoreError.readOnly
        }
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else {
            throw ProjectStoreError.projectNotFound
        }

        var updatedProjects = projects
        updatedProjects.remove(at: index)
        try save(updatedProjects)
    }

    func currentProjectForLaunch(_ id: UUID) -> Project? {
        guard !isReadOnly else { return nil }
        do {
            guard try settingsBytes() == loadedBytes else { return nil }
            return projects.first { $0.id == id }
        } catch {
            return nil
        }
    }

    func report(error: Error) {
        errorMessage = error.localizedDescription
    }

    func clearError() {
        errorMessage = nil
    }

    private func load() {
        do {
            guard let data = try settingsBytes() else { return }
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw ProjectStoreError.invalidFormat }
            try ProjectMetadataReader.rejectDuplicateKeys(in: data, source: settingsURL.path)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == ["schemaVersion", "projects"],
                  let rows = object["projects"] as? [[String: Any]] else { throw ProjectStoreError.invalidFormat }

            struct Header: Decodable { let schemaVersion: Int }
            let version = try JSONDecoder().decode(Header.self, from: data).schemaVersion
            guard (1...Self.schemaVersion).contains(version) else { throw ProjectStoreError.unsupportedSchema(version) }
            let loaded: [Project]
            if version == Self.schemaVersion {
                loaded = try JSONDecoder().decode(Settings.self, from: data).projects
                for (row, project) in zip(rows, loaded) {
                    var keys: Set<String> = ["id", "folderPath"]
                    if project.isGuided { keys.insert("guidedVersions") }
                    if let script = project.guidedScript {
                        guard ManagedToolchain.supportsScriptName(script), project.isGuided else {
                            throw ProjectStoreError.invalidFormat
                        }
                        keys.insert("guidedScript")
                    }
                    guard Set(row.keys) == keys else { throw ProjectStoreError.invalidFormat }
                }
            } else {
                // Old configurations are never decoded as runnable projects.
                var allowed: Set<String> = ["id", "folderPath"]
                if version < 3 { allowed.insert("command") }
                if version >= 2 { allowed.formUnion(["guidedScript", "guidedVersions"]) }
                loaded = try rows.map { row in
                    guard Set(row.keys).isSubset(of: allowed),
                          let rawID = row["id"] as? String, let id = UUID(uuidString: rawID),
                          let path = row["folderPath"] as? String else { throw ProjectStoreError.invalidFormat }
                    return Project(id: id, folderPath: path)
                }
            }
            guard Set(loaded.map(\.id)).count == rows.count,
                  loaded.allSatisfy({ $0.folderPath.hasPrefix("/") && !$0.folderPath.contains("\0") }) else {
                throw ProjectStoreError.invalidFormat
            }
            loadedBytes = data
            projects = loaded
        } catch {
            isReadOnly = true
            errorMessage = ProjectStoreError.unreadableSettings(underlying: error).localizedDescription
        }
    }

    private func settingsBytes() throws -> Data? {
        let fd = open(settingsURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= Self.settingsByteLimit else { throw ProjectStoreError.invalidFormat }
        let data = try file.read(upToCount: Self.settingsByteLimit + 1) ?? Data()
        guard data.count <= Self.settingsByteLimit else { throw ProjectStoreError.invalidFormat }
        return data
    }

    private func save(_ projects: [Project]) throws {
        do {
            let settings = Settings(schemaVersion: Self.schemaVersion, projects: projects)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(settings)
            guard data.count <= Self.settingsByteLimit else { throw ProjectStoreError.invalidFormat }
            try FileManager.default.createDirectory(
                at: settingsURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard try settingsBytes() == loadedBytes else {
                isReadOnly = true
                throw ProjectStoreError.changedOnDisk
            }
            try data.write(to: settingsURL, options: .atomic)
            loadedBytes = data
            self.projects = projects
            errorMessage = nil
        } catch {
            let storeError = ProjectStoreError.writeFailed(underlying: error)
            errorMessage = storeError.localizedDescription
            throw storeError
        }
    }
}

enum ProjectStoreError: LocalizedError, Equatable, Sendable {
    case invalidFormat
    case changedOnDisk
    case readOnly
    case projectNotFound
    case unsupportedSchema(Int)
    case unreadableSettings(underlying: Error)
    case writeFailed(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .invalidFormat: return "Settings contain an invalid or ambiguous project format."
        case .changedOnDisk: return "Settings changed outside Dev Manager. Relaunch before editing them."
        case .readOnly:
            return "Settings could not be changed because the saved settings are unreadable. The original file was left untouched. Fix or remove it deliberately, then relaunch."
        case .projectNotFound:
            return "That project is no longer available in the saved project list."
        case let .unsupportedSchema(version):
            return "Unsupported settings schema version \(version)."
        case let .unreadableSettings(underlying):
            return "Settings could not be read, so they were not replaced: \(underlying.localizedDescription)"
        case let .writeFailed(underlying):
            return "Settings could not be saved. Existing saved settings were left untouched: \(underlying.localizedDescription)"
        }
    }

    static func == (lhs: ProjectStoreError, rhs: ProjectStoreError) -> Bool {
        switch (lhs, rhs) {
        case (.invalidFormat, .invalidFormat), (.changedOnDisk, .changedOnDisk), (.readOnly, .readOnly), (.projectNotFound, .projectNotFound):
            return true
        case let (.unsupportedSchema(left), .unsupportedSchema(right)):
            return left == right
        case (.unreadableSettings, .unreadableSettings), (.writeFailed, .writeFailed):
            return true
        default:
            return false
        }
    }
}
