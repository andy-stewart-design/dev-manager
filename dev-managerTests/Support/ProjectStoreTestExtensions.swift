import Foundation
@testable import dev_manager

extension ProjectStore {
    func addProject(folderURL: URL, guidedScript: String?, selection: GuidedVersions) throws -> Project {
        return try addProject(inspection: ProjectInspection(folderURL.standardizedFileURL),
                              guidedScript: guidedScript, selection: selection)
    }
}

extension ProjectSnapshot {
    init(_ project: Project) throws {
        try self.init(project: project, inspection: ProjectInspection(project.folderURL))
    }
}
