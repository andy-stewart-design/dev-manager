import Foundation

struct Project: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let folderPath: String
    var guidedScript: String?
    var guidedVersions: GuidedVersions?

    static let legacySetupMessage = "This project uses the old setup. Remove it and add its folder again to set it up."

    var isGuided: Bool { guidedVersions != nil }
    var commandSummary: String { guidedScript ?? (isGuided ? "No Start script" : "Needs attention") }

    init(id: UUID, folderPath: String, guidedScript: String? = nil, guidedVersions: GuidedVersions? = nil) {
        self.id = id
        self.folderPath = folderPath
        self.guidedScript = guidedScript
        self.guidedVersions = guidedVersions
    }

    nonisolated var folderURL: URL {
        URL(fileURLWithPath: folderPath, isDirectory: true)
    }

    var name: String {
        let lastComponent = folderURL.lastPathComponent
        return lastComponent.isEmpty ? folderPath : lastComponent
    }

    @concurrent
    func folderError() async -> ProjectValidationError? {
        do {
            try Self.validate(folderURL: folderURL)
            return nil
        } catch let error as ProjectValidationError {
            return error
        } catch {
            return .directoryUnavailable(folderPath)
        }
    }

    nonisolated static func validate(folderURL: URL) throws {
        guard folderURL.isFileURL, !folderURL.path.contains("\0") else {
            throw ProjectValidationError.directoryUnavailable(folderURL.path)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory) else {
            throw ProjectValidationError.directoryMissing(folderURL.path)
        }
        guard isDirectory.boolValue else {
            throw ProjectValidationError.notDirectory(folderURL.path)
        }
    }
}

/// An explicit request may be pending, but neither tool can be unspecified.
nonisolated struct GuidedVersions: Codable, Equatable, Sendable {
    typealias Pin = ManagedToolchain.Pin

    enum Node: Equatable, Sendable {
        case exact(Pin)
        case lts
        case release(major: UInt64, minor: UInt64? = nil)

        var value: String {
            switch self {
            case .lts: "lts"
            case .exact(let pin): pin.version
            case let .release(major, minor): minor.map { "\(major).\($0)" } ?? String(major)
            }
        }
    }

    enum Manager: Equatable, Sendable {
        case bundledNpm
        case exact(Pin)
        case latestPnpm

        var tool: ManagedToolchain.Tool {
            switch self {
            case .bundledNpm: .npm
            case .latestPnpm: .pnpm
            case .exact(let pin): pin.tool
            }
        }

        var value: String {
            switch self {
            case .bundledNpm: "bundled"
            case .latestPnpm: "latest"
            case .exact(let pin): pin.version
            }
        }
    }

    let nodeChoice: Node
    let managerChoice: Manager

    init(nodeChoice: Node, managerChoice: Manager) throws {
        if case .exact(let pin) = nodeChoice, pin.tool != .node {
            throw ProjectStoreError.invalidFormat
        }
        if case .exact(let pin) = managerChoice, pin.tool == .node || !pin.supported {
            throw ProjectStoreError.invalidFormat
        }
        self.nodeChoice = nodeChoice
        self.managerChoice = managerChoice
    }

    var node: Pin? {
        if case .exact(let pin) = nodeChoice { return pin }
        return nil
    }

    var manager: ManagedToolchain.Manager? {
        switch managerChoice {
        case .bundledNpm: .bundledNpm
        case .exact(let pin): .exact(pin)
        case .latestPnpm: nil
        }
    }

    var label: String {
        let nodeLabel = nodeChoice == .lts ? "Latest LTS" : nodeChoice.value
        let managerLabel = managerChoice == .bundledNpm ? "Bundled npm" :
            managerChoice.tool.rawValue + " " + (managerChoice == .latestPnpm ? "Latest supported" : managerChoice.value)
        return "Node \(nodeLabel) · \(managerLabel)"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: String].self)
        guard fields.count == 2, let node = fields["node"] else { throw ProjectStoreError.invalidFormat }
        let manager: Manager
        if let npm = fields["npm"] {
            manager = npm == "bundled" ? .bundledNpm : .exact(try Self.pin(.npm, npm))
        } else if let pnpm = fields["pnpm"] {
            manager = pnpm == "latest" ? .latestPnpm : .exact(try Self.pin(.pnpm, pnpm))
        } else {
            throw ProjectStoreError.invalidFormat
        }
        try self.init(nodeChoice: Self.decodeNode(node), managerChoice: manager)
    }

    private static func pin(_ tool: ManagedToolchain.Tool, _ version: String) throws -> Pin {
        guard let pin = Pin(tool: tool, version: version) else { throw ProjectStoreError.invalidFormat }
        return pin
    }

    static func decodeNode(_ value: String) throws -> Node {
        if value == "lts" { return .lts }
        if let pin = Pin(tool: .node, version: value) { return .exact(pin) }
        guard value.utf8.count <= 41 else { throw ProjectStoreError.invalidFormat }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
              parts.allSatisfy({ UInt64($0).map(String.init) == String($0) }),
              let major = UInt64(parts[0]) else { throw ProjectStoreError.invalidFormat }
        return .release(major: major, minor: parts.count == 2 ? UInt64(parts[1]) : nil)
    }

    func encode(to encoder: Encoder) throws {
        let fields = ["node": nodeChoice.value, managerChoice.tool.rawValue: managerChoice.value]
        var container = encoder.singleValueContainer()
        try container.encode(fields)
    }
}

enum ProjectValidationError: LocalizedError, Equatable, Sendable {
    case directoryMissing(String)
    case notDirectory(String)
    case directoryUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .directoryMissing(path):
            return "The project folder does not exist: \(path)"
        case let .notDirectory(path):
            return "The selected path is not a directory: \(path)"
        case let .directoryUnavailable(path):
            return "The project folder is not currently available: \(path)"
        }
    }
}
