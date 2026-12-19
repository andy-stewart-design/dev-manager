import Darwin
import Foundation

nonisolated struct ProcessExit: Sendable {
    let status: Int32
    var exitCode: Int32? {
        if (status & 0x7f) == 0 { return (status >> 8) & 0xff }
        return nil
    }
    var signal: Int32? {
        let value = status & 0x7f
        return value == 0 ? nil : value
    }

    /// Observe without reaping: the leader must reserve its process group ID
    /// until the owner has finished cleaning up the rest of the group.
    static func observed(processID: Int32) throws(POSIXError) -> Bool {
        while true {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(processID), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 { return info.si_pid != 0 }
            let code = errno
            if code == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
