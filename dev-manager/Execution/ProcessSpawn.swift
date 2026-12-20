import Darwin
import Foundation

/// Starts a direct child in its own process group. The caller owns the streams
/// and is responsible for supervising and eventually reaping the returned PID.
nonisolated struct ProcessSpawn {
    enum Inheritance {
        case preserve
        case resetIDsAndSignals
    }

    enum Streams {
        case pipes(LaunchDescriptors.OutputPipes)
        case terminal(master: Int32, slave: Int32)
    }

    let descriptors: LaunchDescriptors
    let failure: (String) -> Error

    func start(executable: URL, arguments: [String], environment: [String: String],
               workingDirectory: URL?, target: WorkspaceScope.Directory.Identity?,
               streams: Streams, inheritance: Inheritance) throws -> pid_t {
        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw failure("could not initialize file actions")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw failure("could not initialize spawn attributes")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        try configure(&attributes, inheritance: inheritance)
        try redirect(streams, actions: &actions)

        var argv = ([executable.path] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else {
            throw failure("could not allocate launch arguments")
        }
        argv.append(nil)
        envp.append(nil)

        // File actions run in the child. Keep the checked directory open until
        // spawn returns so a path replacement cannot redirect the command.
        var folderFD: Int32 = -1
        defer { if folderFD >= 0 { close(folderFD) } }
        if let target {
            guard let workingDirectory else { throw WorkspaceLeaseError.changed }
            folderFD = open(workingDirectory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard folderFD >= 0 else { throw WorkspaceLeaseError.changed }
            try descriptors.protect(&folderFD)
            var info = stat()
            guard fstat(folderFD, &info) == 0, info.st_dev == target.device, info.st_ino == target.inode else {
                throw WorkspaceLeaseError.changed
            }
            let status: Int32
            if #available(macOS 26, *) {
                status = posix_spawn_file_actions_addfchdir(&actions, folderFD)
            } else {
                status = posix_spawn_file_actions_addfchdir_np(&actions, folderFD)
            }
            guard status == 0 else { throw WorkspaceLeaseError.changed }
            guard posix_spawn_file_actions_addclose(&actions, folderFD) == 0 else {
                throw failure("could not close the working directory descriptor")
            }
        } else if let workingDirectory, posix_spawn_file_actions_addchdir_np(&actions, workingDirectory.path) != 0 {
            throw failure("could not set the working directory")
        }

        var child: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(&child, executable.path, &actions, &attributes, argvBuffer.baseAddress, envBuffer.baseAddress)
            }
        }
        guard result == 0 else { throw failure(String(cString: strerror(result))) }
        return child
    }

    private func configure(_ attributes: inout posix_spawnattr_t?, inheritance: Inheritance) throws {
        var flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        if inheritance == .resetIDsAndSignals {
            flags |= Int16(POSIX_SPAWN_RESETIDS | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
            var defaults = sigset_t()
            sigfillset(&defaults)
            var mask = sigset_t()
            sigemptyset(&mask)
            guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
                  posix_spawnattr_setsigmask(&attributes, &mask) == 0 else {
                throw failure("could not reset inherited signal state")
            }
        }
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw failure("could not configure process-group ownership")
        }
    }

    private func redirect(_ streams: Streams, actions: inout posix_spawn_file_actions_t?) throws {
        let stdin: Int32, stdout: Int32, stderr: Int32
        let sources: [Int32]
        switch streams {
        case .pipes(let pipes):
            (stdin, stdout, stderr) = (pipes.stdin, pipes.stdout.write, pipes.stderr.write)
            sources = [stdin, stdout, stderr, pipes.stdout.read, pipes.stderr.read]
        case .terminal(let master, let slave):
            (stdin, stdout, stderr) = (slave, slave, slave)
            sources = [master, slave]
        }
        guard posix_spawn_file_actions_adddup2(&actions, stdin, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO) == 0 else {
            throw failure("could not configure command streams")
        }
        for fd in sources {
            guard posix_spawn_file_actions_addclose(&actions, fd) == 0 else {
                throw failure("could not close a private launch descriptor")
            }
        }
    }
}
