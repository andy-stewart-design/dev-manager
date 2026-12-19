import Darwin
import Darwin.membership
import Foundation

nonisolated enum ProvisioningAdminEligibility: Sendable {
    case checking, administrator, notAdministrator, unverified

    @concurrent
    static func lookup() async -> Self {
        // Query macOS membership for the app account, not the inherited
        // process groups or the user currently at the console.
        let adminGID: gid_t = 80 // macOS built-in admin group
        var user = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var group = user
        var isMember: Int32 = 0
        guard mbr_uid_to_uuid(geteuid(), &user) == 0,
              mbr_gid_to_uuid(adminGID, &group) == 0,
              mbr_check_membership(&user, &group, &isMember) == 0 else { return .unverified }
        return isMember == 1 ? .administrator : .notAdministrator
    }

    var supportedEnvironmentIssue: String? {
        var issues: [String] = []
        if !Self.isAppleSilicon { issues.append("this is not an Apple Silicon process") }
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15 { issues.append("macOS 15 or later is required") }
        switch self {
        case .checking: issues.append("administrator membership is being checked")
        case .administrator: break
        case .notAdministrator: issues.append("the app’s user account is not an administrator")
        case .unverified: issues.append("administrator membership could not be verified")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }

    private static var isAppleSilicon: Bool {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { bytes in
            String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0")) == "arm64"
        }
    }
}
