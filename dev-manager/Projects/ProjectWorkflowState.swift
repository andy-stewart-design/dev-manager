import Foundation

extension ProjectWorkflow {
    /// Observations are useful even when the selected tools aren't ready to run.
    struct Summary {
        let versions: GuidedVersions
        let observations: [Tools.Pin: Tools.Observation]
        var missing: Set<Tools.Pin> { Set(observations.filter { $0.value == .missing }.keys) }
    }

    enum State {
        case unchecked(Summary?)
        case inspecting(Summary?)
        case discovering(Summary)
        case developmentSetup(Summary)
        case deferred(Summary)
        case approval(id: UUID, summary: Summary)
        case missing(Summary)
        case waiting(Summary)
        case working(Summary)
        case reinspecting(Summary)
        case ready(Summary, VerifiedProject)
        case attention(String, Summary? = nil)
        case failed(String, Summary? = nil)
        case cancelled(Summary?)
        case unresolved(String, Summary?)

        var summary: Summary? {
            switch self {
            case .unchecked(let summary), .inspecting(let summary), .cancelled(let summary),
                 .attention(_, let summary), .failed(_, let summary), .unresolved(_, let summary):
                summary
            case .discovering(let summary), .developmentSetup(let summary), .deferred(let summary),
                 .approval(_, let summary), .missing(let summary), .waiting(let summary),
                 .working(let summary), .reinspecting(let summary), .ready(let summary, _):
                summary
            }
        }

        var readyProject: VerifiedProject? {
            guard case .ready(_, let project) = self else { return nil }
            return project
        }
    }

    struct DependencyDisclosure {
        let id: UUID
        let command: Tools.DependencyInstallCommand
        let folder: URL
        let scope: WorkspaceScope
    }

    enum DependencyState {
        case reviewing
        case approval(DependencyDisclosure)
        case preparing
        case installing(ProvisioningTerminalInput)
        case cancelling
        case cancelledBeforeStart
        case notStarted(String)
        case completed(DependencyInstall.Result, message: String)
        case unresolved(String, scope: WorkspaceScope)

        static func finished(_ outcome: DependencyInstall.Outcome) -> Self {
            if outcome.requiresRetainedClaim { return .unresolved(outcome.message, scope: outcome.scope) }
            guard outcome.process.didStart else {
                return outcome.cancelled ? .cancelledBeforeStart : .notStarted(outcome.message)
            }
            if outcome.cancelled { return .completed(.cancelled, message: outcome.message) }
            return .completed(outcome.succeeded ? .succeeded : .failed, message: outcome.message)
        }

        var requiresRetainedClaim: Bool {
            if case .unresolved = self { return true }
            return false
        }

        var terminalInput: ProvisioningTerminalInput? {
            guard case .installing(let input) = self else { return nil }
            return input
        }

        /// Only a process that actually started and finished cleanup belongs in history.
        var completedResult: DependencyInstall.Result? {
            guard case .completed(let result, _) = self else { return nil }
            return result
        }
    }
}
