import Darwin
import Foundation
import Testing

nonisolated func makeTestTemporaryDirectory(resolvingRealPath: Bool = false) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    guard resolvingRealPath else { return folder }
    do {
        let physical = try #require(realpath(folder.path, nil))
        defer { free(physical) }
        return URL(fileURLWithPath: String(cString: physical), isDirectory: true)
    } catch {
        try? FileManager.default.removeItem(at: folder)
        throw error
    }
}
