import Foundation

/// Advisory only. No proposed value can participate in a launch until saved.
nonisolated struct ProjectSuggestions {
    typealias Tool = ManagedToolchain.Tool
    typealias Pin = ManagedToolchain.Pin
    let node: GuidedVersions.Node?
    let manager: GuidedVersions.Manager?
    let nodeNote: String
    let managerNote: String
    let engines: String

    init(_ metadata: ProjectMetadata) {
        let local = metadata.package
        let root = metadata.repository
        let localNodes = local?.selectors ?? []
        let hints = localNodes.isEmpty ? root?.selectors ?? [] : localNodes
        let nodeSource = localNodes.isEmpty ? "Repository" : "Project"
        let candidates = hints.compactMap { hint -> GuidedVersions.Node? in
            var value = hint.value
            if value == "lts/*" { return .lts }
            if value.first == "v", value.dropFirst().first?.isNumber == true { value.removeFirst() }
            return try? GuidedVersions.decodeNode(value)
        }
        if hints.isEmpty {
            node = .lts
            nodeNote = "App default: Latest LTS"
        } else {
            let values = hints.map { "\(Self.filename($0)): \($0.value)" }.joined(separator: " · ")
            let agreed = candidates.first.flatMap { first in candidates.allSatisfy { $0 == first } ? first : nil }
            node = agreed
            nodeNote = "\(nodeSource) · \(values)" + (agreed == nil ? " · Choose a Node version." : "")
        }

        let hasLocal = local?.manager != nil || local?.managerEvidence.isEmpty == false
        let scope = hasLocal ? local : root
        let markers = scope?.managerEvidence ?? []
        let families = Set(markers.map(\.value))
        let prefix = hasLocal ? "Project" : "Repository"
        var sources = markers.map(Self.filename)
        if let declaration = scope?.manager {
            sources.insert("packageManager: " + declaration.value, at: 0)
            let parts = declaration.value.split(separator: "@", omittingEmptySubsequences: false)
            if parts.count == 2, let tool = Tool(rawValue: String(parts[0])), tool != .node,
               let pin = Pin(tool: tool, version: String(parts[1])), pin.supported {
                manager = .exact(pin)
            } else {
                manager = nil
            }
        } else if families.isEmpty || families == ["npm"] {
            manager = .bundledNpm
        } else if families == ["pnpm"] {
            manager = .latestPnpm
        } else {
            manager = nil
        }
        let details = sources.joined(separator: " · ")
        if manager == nil {
            managerNote = "\(prefix) · \(details) · Conflicting or unsupported hints. Choose npm or pnpm."
        } else {
            managerNote = sources.isEmpty ? "App default: Bundled npm" : "\(prefix) · \(details)"
        }
        engines = [Tool.node, .npm, .pnpm].compactMap { tool in
            if let hint = local?.engines[tool] { return "engines.\(tool.rawValue): \(hint.value)" }
            if let hint = root?.engines[tool] { return "Repository engines.\(tool.rawValue): \(hint.value)" }
            return nil
        }.joined(separator: " · ")
    }

    private static func filename(_ hint: ProjectMetadata.Declaration) -> String {
        URL(fileURLWithPath: hint.source).lastPathComponent
    }
}
