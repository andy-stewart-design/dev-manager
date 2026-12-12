import Combine
import Darwin
import Foundation

@MainActor
final class ProjectStore: ObservableObject {
    static let schemaVersion = 4
    // Keep the old picker on schema 3 until it can save both choices.
    private(set) var usesToolSelections = false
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

    func addProject(folderURL: URL, guidedScript: String, guidedVersions: GuidedVersions? = nil) throws -> Project {
        guard !isReadOnly else { throw ProjectStoreError.readOnly }
        guard !usesToolSelections, guidedVersions?.fitsLegacySchema != false else {
            throw ProjectStoreError.invalidFormat
        }
        try Project.validate(folderURL: folderURL)
        let folder = folderURL.standardizedFileURL
        let resolution = ProjectResolution.resolve(ProjectMetadataReader.inspect(folder), using: .init(),
                                                   preferences: guidedVersions, policy: .exactOnly)
        guard resolution.command(for: guidedScript) != nil else { throw ProjectStoreError.invalidFormat }
        let project = Project(id: UUID(), folderPath: folder.path, guidedScript: guidedScript, guidedVersions: guidedVersions)
        try save(projects + [project])
        return project
    }

    /// Register the script and both choices in a single write, before setup.
    func addProject(folderURL: URL, guidedScript: String, selection: GuidedVersions) throws -> Project {
        guard !isReadOnly else { throw ProjectStoreError.readOnly }
        try Project.validate(folderURL: folderURL)
        let folder = folderURL.standardizedFileURL
        guard selection.hasBothChoices, ProjectMetadataReader.inspect(folder).scripts.contains(guidedScript) else {
            throw ProjectStoreError.invalidFormat
        }
        let project = Project(id: UUID(), folderPath: folder.path, guidedScript: guidedScript, guidedVersions: selection)
        try save(projects + [project], confirmingSelection: true)
        return project
    }

    func selectGuidedScript(_ script: String, for projectID: UUID, guidedVersions: GuidedVersions? = nil) throws {
        try updateGuidedProject(projectID, script: script, versions: guidedVersions)
    }

    /// Update only the choices, preserving the selected script.
    func updateGuidedVersions(_ versions: GuidedVersions, for projectID: UUID) throws {
        try updateGuidedProject(projectID, script: nil, versions: versions)
    }

    /// Explicit confirmation is the migration point, never load or refresh.
    func saveSelection(_ selection: GuidedVersions, script: String, for projectID: UUID) throws {
        guard selection.hasBothChoices else { throw ProjectStoreError.invalidFormat }
        try updateGuidedProject(projectID, script: script, versions: selection, confirmingSelection: true)
    }

    private func updateGuidedProject(_ projectID: UUID, script: String?, versions: GuidedVersions?,
                                     confirmingSelection: Bool = false) throws {
        guard !isReadOnly else { throw ProjectStoreError.readOnly }
        guard confirmingSelection || (!usesToolSelections && versions?.fitsLegacySchema != false) else {
            throw ProjectStoreError.invalidFormat
        }
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else {
            throw ProjectStoreError.projectNotFound
        }
        guard let previousScript = projects[index].guidedScript else { throw ProjectStoreError.invalidFormat }
        let script = script ?? previousScript
        guard ManagedToolchain.supportsScriptName(script) else { throw ProjectStoreError.invalidFormat }
        var updated = projects
        updated[index].guidedScript = script
        if let versions { updated[index].guidedVersions = versions }
        try save(updated, confirmingSelection: confirmingSelection)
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
            let settings = try JSONDecoder().decode(Settings.self, from: data)
            guard (1...Self.schemaVersion).contains(settings.schemaVersion) else {
                throw ProjectStoreError.unsupportedSchema(settings.schemaVersion)
            }
            try ProjectMetadataReader.rejectDuplicateKeys(in: data, source: settingsURL.path)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == ["schemaVersion", "projects"],
                  let rows = object["projects"] as? [[String: Any]],
                  Set(settings.projects.map(\.id)).count == rows.count else { throw ProjectStoreError.invalidFormat }
            for (row, project) in zip(rows, settings.projects) {
                var keys: Set<String> = ["id", "folderPath"]
                if settings.schemaVersion <= 2 {
                    guard let command = row["command"] as? String, !command.contains("\0"),
                          !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ProjectStoreError.invalidFormat
                    }
                    keys.insert("command")
                }
                if let script = project.guidedScript {
                    guard settings.schemaVersion >= 2,
                          ManagedToolchain.supportsScriptName(script) else { throw ProjectStoreError.invalidFormat }
                    keys.insert("guidedScript")
                }
                if let versions = project.guidedVersions {
                    guard project.guidedScript != nil,
                          versions.fitsLegacySchema || (settings.schemaVersion >= 4 && versions.hasBothChoices) else {
                        throw ProjectStoreError.invalidFormat
                    }
                    keys.insert("guidedVersions")
                }
                guard Set(row.keys) == keys, project.folderPath.hasPrefix("/"),
                      !project.folderPath.contains("\0") else {
                    throw ProjectStoreError.invalidFormat
                }
            }
            loadedBytes = data
            usesToolSelections = settings.schemaVersion >= 4
            projects = settings.projects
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

    private func save(_ projects: [Project], confirmingSelection: Bool = false) throws {
        do {
            let version = usesToolSelections || confirmingSelection ? Self.schemaVersion : 3
            let settings = Settings(schemaVersion: version, projects: projects)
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
            usesToolSelections = version >= 4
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
