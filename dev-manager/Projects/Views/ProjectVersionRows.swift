import SwiftUI

/// The same editable choices for Add and Settings, including missing releases.
struct ProjectVersionRows: View {
    @Binding var draft: ProjectWorkflow.Draft
    @Binding var script: String?

    var body: some View {
        if draft.scripts.isEmpty && draft.inspection.metadata.recognized {
            note("No usable scripts in the selected package.json.")
        } else if !draft.scripts.isEmpty {
            Picker("Primary script", selection: $script) {
                if script == nil { Text("Choose a script").tag(nil as String?) }
                ForEach(draft.scripts, id: \.self) { Text($0).tag(Optional($0)) }
            }

            version("Node version", tool: .node, value: $draft.nodeVersion, option: "lts", title: "Latest LTS")
            note(draft.suggestions.nodeNote)
            Picker("Package manager", selection: Binding(get: { draft.managerTool }, set: { tool in
                guard let tool, tool != draft.managerTool else { return }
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
            if let tool = draft.managerTool {
                version("\(tool.rawValue) version", tool: tool, value: $draft.managerVersion,
                        option: tool == .npm ? "bundled" : "latest",
                        title: tool == .npm ? bundledTitle : "Latest supported pnpm")
            }
            note(draft.suggestions.managerNote)
            if !draft.suggestions.engines.isEmpty { note(draft.suggestions.engines) }
            if let message = draft.versionError { note(message) }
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

    private func version(_ name: String, tool: ManagedToolchain.Tool, value: Binding<String>,
                         option: String, title: String) -> some View {
        LabeledContent(name) {
            if value.wrappedValue == option {
                Text(title)
            } else {
                TextField("Enter \(name)", text: value)
                    .labelsHidden().accessibilityLabel(name).frame(width: 135)
            }
            Menu {
                Button(title) { value.wrappedValue = option }
                let installed = draft.inventory.installedVersions(for: tool)
                if !installed.isEmpty {
                    Section("Installed") {
                        ForEach(installed, id: \.self) { pin in
                            Button(pin.version) { value.wrappedValue = pin.version }
                        }
                    }
                }
                Button("Enter \(name)…") { value.wrappedValue = "" }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Choose \(name)")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
    }
}
