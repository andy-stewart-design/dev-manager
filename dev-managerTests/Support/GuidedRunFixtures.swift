import Foundation
@testable import dev_manager

func testVersions(_ version: String = "24.2.0") throws -> GuidedVersions {
    try .init(nodeChoice: .exact(.init(tool: .node, version: version)!), managerChoice: .bundledNpm)
}

@MainActor
func verifiedRunFixture(_ project: Project, node: URL = URL(fileURLWithPath: "/bin/echo")) throws -> VerifiedProject {
    let pairing = ManagedToolchain.Selection(node: .init(tool: .node, version: "24.2.0")!,
        nodeExecutable: node, manager: .init(tool: .npm, version: "11.0.0")!,
        managerEntry: URL(fileURLWithPath: "/bin/sh"), bundledNpm: true)
    return try VerifiedProject(snapshot: ProjectSnapshot(project), pairing: pairing)
}
