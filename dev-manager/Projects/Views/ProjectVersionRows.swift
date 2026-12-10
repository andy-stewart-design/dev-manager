import SwiftUI

/// These rows only edit the selection in the supplied offline preview.
struct ProjectVersionRows: View {
    typealias Pin = ManagedToolchain.Pin
    let resolution: ProjectResolution
    let versions: GuidedVersions
    let onChoose: (Pin?, Pin?) -> Void

    var body: some View {
        if let choice = resolution.nodeVersionChoice {
            row("Node version", choice: choice, selected: versions.node, prefix: "") {
                onChoose($0, versions.pnpm)
            }
        }
        if let choice = resolution.managerVersionChoice {
            row("Package manager", choice: choice, selected: versions.pnpm,
                prefix: (resolution.managerRequirement?.tool.rawValue ?? "pnpm") + " · ") {
                onChoose(versions.node, $0)
            }
        }
    }

    @ViewBuilder
    private func row(_ title: String, choice: ProjectResolution.VersionChoice, selected: Pin?,
                     prefix: String, onSelect: @escaping (Pin) -> Void) -> some View {
        switch choice {
        case .fixed(let pin):
            LabeledContent(title, value: prefix + pin.version)
                .help("Required by this project.")
        case .bundledNpm:
            LabeledContent(title, value: "npm · " + (resolution.bundledNpmVersion.map { "\($0.version), bundled with Node" } ?? "bundled with Node"))
        case .flexible(let installed, let policy):
            let missing = selected.flatMap { installed.contains($0) ? nil : $0 }
            if installed.count > 1 {
                Picker(title, selection: Binding(get: { selected }, set: { if let pin = $0 { onSelect(pin) } })) {
                    if selected == nil {
                        Text(policyTitle(policy)).tag(nil as Pin?)
                    } else if let missing {
                        Text(prefix + missing.version + " (not installed)").tag(Optional(missing))
                    }
                    ForEach(installed, id: \.self) { Text(prefix + $0.version).tag(Optional($0)) }
                }
                .pickerStyle(.menu)
            } else if let missing {
                LabeledContent(title, value: prefix + missing.version + " (not installed)")
                if let pin = installed.first {
                    Button("Use \(prefix + pin.version)") { onSelect(pin) }
                }
            } else if selected == nil {
                LabeledContent(title, value: prefix + policyTitle(policy))
                if let pin = installed.first {
                    Button("Use \(prefix + pin.version)") { onSelect(pin) }
                }
            } else if let selected {
                LabeledContent(title, value: prefix + selected.version)
            }
        }
    }

    private func policyTitle(_ policy: ProjectResolution.DeferredPolicy) -> String {
        switch policy {
        case .latestLTS: "Latest LTS"
        case .latestCompatible: "Latest compatible"
        case .latestSupported: "Latest supported"
        }
    }
}

struct CompactProjectNotice: View {
    let resolution: ProjectResolution

    var body: some View {
        if let attention = resolution.diagnostics.first(where: { $0.level == .attention }) {
            Text(attention.message == "No package.json in the selected folder; use Custom if this is not a Node package."
                 ? "No package.json in the selected folder." : attention.message)
                .font(.caption).foregroundStyle(.secondary)
        } else if resolution.scripts.isEmpty {
            Text("No usable package scripts were found.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(resolution.diagnostics.filter {
                $0.level == .warning && ($0.message.contains("conflicting lockfiles") ||
                                         $0.message.hasPrefix("Known Node pairings"))
            }, id: \.message) { warning in
                Text(warning.message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
