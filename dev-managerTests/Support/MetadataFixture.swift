import Foundation

struct MetadataFixture {
    let root: URL

    init() throws {
        root = try makeTestTemporaryDirectory()
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    func directory(_ relative: String) throws -> URL {
        let path = url(relative)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    func write(_ content: String, _ relative: String) throws {
        let path = url(relative)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: path)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
