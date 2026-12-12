import Foundation

struct Project: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let folderPath: String
    var guidedScript: String?
    var guidedVersions: GuidedVersions?

    static let legacySetupMessage = "This project uses the old setup. Remove it and add its folder again to set it up."

    var commandSummary: String { guidedScript ?? "Needs attention" }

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

    var validationError: ProjectValidationError? {
        do {
            try Self.validate(folderURL: folderURL)
            return nil
        } catch let error as ProjectValidationError {
            return error
        } catch {
            return .directoryUnavailable(folderPath)
        }
    }

    static func validate(folderURL: URL) throws {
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

/// Saved intent, not an inventory observation. Unconfirmed fields come from
/// older registrations; only explicit requests may trigger a release lookup.
nonisolated struct GuidedVersions: Codable, Equatable, Sendable {
    typealias Pin = ManagedToolchain.Pin

    enum Node: Equatable, Sendable {
        case unconfirmed
        case exact(Pin)
        case lts
        case release(major: UInt64, minor: UInt64? = nil)
    }

    enum Manager: Equatable, Sendable {
        case unconfirmed
        case bundledNpm
        case exact(Pin)
        case latestPnpm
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

    /// Both choices can be saved even if one still needs a release lookup.
    var hasBothChoices: Bool { nodeChoice != .unconfirmed && managerChoice != .unconfirmed }

    // The pre-selection workflow knows only these two optional pins.
    init(node: Pin? = nil, pnpm: Pin? = nil) throws {
        guard pnpm == nil || pnpm?.tool == .pnpm else { throw ProjectStoreError.invalidFormat }
        try self.init(nodeChoice: node.map(Node.exact) ?? .unconfirmed,
                      managerChoice: pnpm.map(Manager.exact) ?? .unconfirmed)
    }

    var node: Pin? {
        if case .exact(let pin) = nodeChoice { return pin }
        return nil
    }

    var pnpm: Pin? {
        if case .exact(let pin) = managerChoice, pin.tool == .pnpm { return pin }
        return nil
    }

    var fitsLegacySchema: Bool {
        (nodeChoice == .unconfirmed || node != nil) && (managerChoice == .unconfirmed || pnpm != nil)
    }

    // Keep the old flat pin format. A missing key is not an instruction
    // to use LTS, bundled npm or the latest pnpm.
    init(from decoder: Decoder) throws {
        var fields = try decoder.singleValueContainer().decode([String: String].self)
        let node = try Self.decodeNode(fields.removeValue(forKey: "node"))
        let manager: Manager
        if let npm = fields.removeValue(forKey: "npm") {
            manager = npm == "bundled" ? .bundledNpm : .exact(try Self.pin(.npm, npm))
        } else if let pnpm = fields.removeValue(forKey: "pnpm") {
            manager = pnpm == "latest" ? .latestPnpm : .exact(try Self.pin(.pnpm, pnpm))
        } else {
            manager = .unconfirmed
        }
        guard fields.isEmpty else { throw ProjectStoreError.invalidFormat }
        try self.init(nodeChoice: node, managerChoice: manager)
    }

    private static func pin(_ tool: ManagedToolchain.Tool, _ version: String) throws -> Pin {
        guard let pin = Pin(tool: tool, version: version) else { throw ProjectStoreError.invalidFormat }
        return pin
    }

    private static func decodeNode(_ value: String?) throws -> Node {
        guard let value else { return .unconfirmed }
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
        var fields: [String: String] = [:]
        switch nodeChoice {
        case .unconfirmed: break
        case .exact(let pin): fields["node"] = pin.version
        case .lts: fields["node"] = "lts"
        case let .release(major, minor):
            fields["node"] = minor.map { "\(major).\($0)" } ?? String(major)
        }
        switch managerChoice {
        case .unconfirmed: break
        case .bundledNpm: fields["npm"] = "bundled"
        case .exact(let pin): fields[pin.tool.rawValue] = pin.version
        case .latestPnpm: fields["pnpm"] = "latest"
        }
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
