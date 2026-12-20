import Foundation

extension ProvisioningModel {
    enum LoginState: Equatable {
        case entry(error: Bool)
        case preflight
        case waiting(code: String?, url: URL?)
        case verifying
        case blocked(String)
        case success(login: String)
        case error(String)
        case cancelled
        case verifiedAfterAttempt(login: String, source: GitHubCredentialSource, reason: String)

        /// Postflight credentials and the command's exit are separate facts.
        /// A cancelled or failed command can still leave a verified login.
        static func completed(status: GitHubAuthStatus, host: GitHubHostname,
                              result: GitHubAuthOperationResult, cancelled: Bool) -> Self {
            let reason = failureReason(result, cancelled: cancelled)
            if status.host == host.value, case let .authenticated(login, source) = status.outcome {
                if let reason {
                    return .verifiedAfterAttempt(login: login, source: source, reason: reason)
                }
                if case .environment = source {
                    return .verifiedAfterAttempt(login: login, source: source,
                                                 reason: "The GitHub CLI sign-in command exited successfully.")
                }
                return .success(login: login)
            }
            if cancelled { return .cancelled }
            return .error([reason, "Authentication was not verified."].compactMap { $0 }.joined(separator: " "))
        }

        private static func failureReason(_ result: GitHubAuthOperationResult, cancelled: Bool) -> String? {
            if cancelled { return GitHubLoginFailure.cancelled.localizedDescription }
            switch result.completion {
            case let .failed(failure): return failure.localizedDescription
            case .exited(0): return nil
            case .exited: return GitHubLoginFailure.processFailed.localizedDescription
            case .cleanupUnconfirmed: return GitHubLoginCoordinator.cleanupMessage
            case .cancelled: return GitHubLoginFailure.cancelled.localizedDescription
            }
        }
    }
}
