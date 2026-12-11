import Foundation

/// Best-effort dashboard history, separate from project settings and operation ownership.
struct DependencyInstallHistory {
    struct Record: Codable, Equatable {
        enum Result: String, Codable { case succeeded, failed, cancelled }

        let result: Result
        let finishedAt: Date
    }

    private let url: URL
    private var records: [String: Record] = [:]

    static func fileURL(settingsURL: URL) -> URL {
        settingsURL.appendingPathExtension("dependency-install-history.json")
    }

    init(settingsURL: URL) {
        url = Self.fileURL(settingsURL: settingsURL)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = try? Data(contentsOf: url),
              let loaded = try? JSONDecoder().decode([String: Record].self, from: data) else { return }
        records = loaded
    }

    subscript(projectID: UUID) -> Record? { records[projectID.uuidString] }

    mutating func record(_ result: Record.Result, for projectID: UUID) {
        records[projectID.uuidString] = Record(result: result, finishedAt: Date())
        save()
    }

    mutating func remove(_ projectID: UUID) {
        if records.removeValue(forKey: projectID.uuidString) != nil { save() }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
