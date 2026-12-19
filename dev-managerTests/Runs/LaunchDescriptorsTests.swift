import Darwin
import Testing
@testable import dev_manager

struct LaunchDescriptorsTests {
    // Simulate stdio reuse rather than closing descriptors in the test host.
    @Test(arguments: [STDIN_FILENO, STDOUT_FILENO])
    func failedDuplicationClosesOnlyOwnedDescriptors(failing: Int32) {
        var released: [Int32] = []
        let descriptors = LaunchDescriptors(pipeFailure: ProcessLauncherError.pipeFailed, duplicate: { fd in
            if fd == failing {
                errno = EMFILE
                return -1
            }
            return fd + 10
        }, release: { released.append($0) })

        #expect(throws: ProcessLauncherError.self) {
            _ = try descriptors.takePair(STDIN_FILENO, STDOUT_FILENO)
        }
        #expect(released == (failing == STDIN_FILENO ? [0, 1] : [0, 10, 1]))
    }

    @Test func successfulPairTransfersBothEndsToTheCaller() throws {
        var released: [Int32] = []
        let descriptors = LaunchDescriptors(pipeFailure: ProcessLauncherError.pipeFailed,
                                            duplicate: { $0 + 10 }, release: { released.append($0) })
        let (first, second) = try descriptors.takePair(STDERR_FILENO, 9)
        #expect(first == 12)
        #expect(second == 9)
        #expect(released == [STDERR_FILENO])
    }

    @Test func failureLeavesSingleDescriptorOwnedByCaller() {
        var released: [Int32] = []
        let descriptors = LaunchDescriptors(pipeFailure: ProcessLauncherError.pipeFailed,
                                            duplicate: { _ in -1 }, release: { released.append($0) })
        var fd = STDIN_FILENO
        #expect(throws: ProcessLauncherError.self) { try descriptors.protect(&fd) }
        #expect(fd == STDIN_FILENO)
        #expect(released.isEmpty)
    }
}
