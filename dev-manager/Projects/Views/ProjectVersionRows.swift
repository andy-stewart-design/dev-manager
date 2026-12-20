import SwiftUI

/// The same editable choices for Add and Settings, including missing releases.
struct ProjectVersionRows: View {
    @Binding var draft: ProjectWorkflow.Draft
    @Binding var script: String?
    @State private var customNode = false
    @State private var customManager = false
    @FocusState private var focusedTool: ManagedToolchain.Tool?

    var body: some View {
        if draft.inspection.metadata.recognized || draft.original != nil {
            if !draft.scripts.isEmpty {
                Picker("Start script", selection: $script) {
                    Text("None").tag(nil as String?)
                    ForEach(draft.scripts, id: \.self) { Text($0).tag(Optional($0)) }
                }
            }
            if draft.scripts.isEmpty && draft.inspection.metadata.recognized {
                note("No Start scripts are available in this folder. You can still set up tools and install dependencies.")
            } else if !draft.scripts.isEmpty && script == nil {
                note("A script is only required for Start, not for setup or dependency installation.")
            }

            version(.node, value: $draft.nodeVersion, custom: $customNode)
            if draft.nodeVersion.isEmpty && !customNode { note(draft.suggestions.nodeNote) }

            Picker("Package manager", selection: Binding(get: { draft.managerTool }, set: { tool in
                guard let tool, tool != draft.managerTool else { return }
                customManager = false
                draft.managerTool = tool
                if let hint = draft.suggestions.manager, hint.tool == tool {
                    draft.managerVersion = hint.value
                } else {
                    draft.managerVersion = tool == .npm ? "bundled" : "latest"
                }
            })) {
                if draft.managerTool == nil { Text("Choose a manager").tag(nil as ManagedToolchain.Tool?) }
                Text("npm").tag(Optional(ManagedToolchain.Tool.npm))
                Text("pnpm").tag(Optional(ManagedToolchain.Tool.pnpm))
            }
            .help(draft.suggestions.managerNote)
            if let tool = draft.managerTool {
                version(tool, value: $draft.managerVersion, custom: $customManager)
            } else {
                note(draft.suggestions.managerNote)
            }
            if !draft.nodeVersion.isEmpty, !draft.managerVersion.isEmpty, let message = draft.versionError {
                note(message)
            }
        }
        ForEach(draft.inspection.metadata.diagnostics.indices, id: \.self) { index in
            note(draft.inspection.metadata.diagnostics[index].message)
        }
    }

    private var bundledTitle: String {
        guard let node = draft.selection?.node, let npm = draft.inventory.bundledNpmVersions[node] else {
            return "Bundled with Node"
        }
        return "Bundled with Node (npm \(npm.version))"
    }

    @ViewBuilder
    private func version(_ tool: ManagedToolchain.Tool, value: Binding<String>, custom: Binding<Bool>) -> some View {
        let (name, option, title, example) = switch tool {
        case .node: ("Node", "lts", "Latest LTS", "22.24.0")
        case .npm: ("npm", "bundled", bundledTitle, "11.19.0")
        case .pnpm: ("pnpm", "latest", "Latest supported pnpm", "12.6.0")
        }
        let installed = draft.inventory.installedVersions(for: tool).map(\.version)
        let source = tool == .node ? draft.suggestions.nodeNote : draft.suggestions.managerNote
        // Keep the picker on Custom even when the typed version matches an installed one.
        let choice = Binding<String?>(get: { custom.wrappedValue ? nil : value.wrappedValue }, set: { selection in
            custom.wrappedValue = selection == nil
            value.wrappedValue = selection ?? ""
        })
        Picker("\(name) version", selection: choice) {
            if value.wrappedValue.isEmpty && !custom.wrappedValue {
                Text("Choose a version").tag(Optional(""))
            }
            Text(title).tag(Optional(option))
            ForEach(otherVersions(for: tool, excluding: installed + [option]), id: \.self) {
                Text($0).tag(Optional($0))
            }
            if !installed.isEmpty {
                Section("Installed") {
                    ForEach(installed, id: \.self) { Text($0).tag(Optional($0)) }
                }
            }
            Divider()
            Text("Custom version").tag(nil as String?)
        }
        .help([source, draft.suggestions.engines].filter { !$0.isEmpty }.joined(separator: "\n"))

        if custom.wrappedValue {
            TextField("Custom \(name) version", text: value, prompt: Text("e.g. \(example)"))
                .multilineTextAlignment(.trailing)
                .focused($focusedTool, equals: tool)
                .onAppear { focusedTool = tool }
        }
    }

    /// Keep saved and suggested releases selectable even when they aren't installed yet.
    private func otherVersions(for tool: ManagedToolchain.Tool, excluding listed: [String]) -> [String] {
        let saved = draft.original?.guidedVersions
        let versions: [String]
        if tool == .node {
            versions = [saved?.nodeChoice.value, draft.suggestions.node?.value].compactMap { $0 }
        } else {
            versions = [saved?.managerChoice, draft.suggestions.manager].compactMap { $0?.tool == tool ? $0?.value : nil }
        }
        var seen = Set(listed)
        return versions.filter { seen.insert($0).inserted }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
    }
}
