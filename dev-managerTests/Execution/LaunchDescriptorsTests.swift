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

    @Test(arguments: [true, false])
    func outputReadersTransferOnlyAfterSuccessfulHandoff(accepted: Bool) throws {
        enum HandoffError: Error { case rejected }
        var released: [Int32] = []
        // Record releases without recycling numbers during the test.
        let descriptors = LaunchDescriptors(pipeFailure: ProcessLauncherError.pipeFailed,
                                            release: { released.append($0) })
        var readers: Set<Int32> = []
        var sources: Set<Int32> = []
        defer { for fd in Set(released).union(readers).union(sources) { close(fd) } }

        do {
            try descriptors.withOutputPipes(nullFailure: ProcessLauncherError.pipeFailed) { pipes in
                readers = [pipes.stdout.read, pipes.stderr.read]
                sources = [pipes.stdin, pipes.stdout.write, pipes.stderr.write]
                #expect(sources.union(readers).count == 5)
                #expect(sources.union(readers).allSatisfy { $0 > STDERR_FILENO })
                if !accepted { throw HandoffError.rejected }
            }
            #expect(accepted)
        } catch HandoffError.rejected {
            #expect(!accepted)
        }
        let closed = released.filter { $0 > STDERR_FILENO }
        #expect(Set(closed) == (accepted ? sources : sources.union(readers)))
        #expect(closed.count == Set(closed).count)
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
