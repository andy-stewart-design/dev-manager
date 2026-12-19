import Darwin

/// Keep spawn sources above stdio, even when the parent started with 0, 1 or 2 closed.
nonisolated struct LaunchDescriptors {
    let pipeFailure: (String) -> Error
    var duplicate: (Int32) -> Int32 = { fcntl($0, F_DUPFD_CLOEXEC, STDERR_FILENO + 1) }
    var release: (Int32) -> Void = { close($0) }

    func makePipe() throws -> (read: Int32, write: Int32) {
        var ends = [Int32](repeating: -1, count: 2)
        guard pipe(&ends) == 0 else { throw pipeFailure(String(cString: strerror(errno))) }
        return try takePair(ends[0], ends[1])
    }

    /// Takes ownership of both ends. On error, close only the numbers still owned.
    func takePair(_ first: Int32, _ second: Int32) throws -> (Int32, Int32) {
        var a = first
        var b = second
        do {
            try protect(&a)
            try protect(&b)
            return (a, b)
        } catch {
            release(a)
            release(b)
            throw error
        }
    }

    /// The caller owns the descriptor in this slot on both success and failure.
    func protect(_ descriptor: inout Int32) throws {
        guard descriptor <= STDERR_FILENO else { return }
        let replacement = duplicate(descriptor)
        guard replacement >= 0 else {
            throw pipeFailure("could not protect file descriptor: \(String(cString: strerror(errno)))")
        }
        release(descriptor)
        descriptor = replacement
    }
}
