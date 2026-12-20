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
}
