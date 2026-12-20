import Darwin
import Foundation

/// The input endpoint for one launch. It borrows the drain's nonblocking PTY
/// descriptor only while attached. Input is never queued, echoed by the app,
/// or included in diagnostics. The child still controls its own terminal modes.
nonisolated final class ProvisioningTerminalInput: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?

    var isAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return descriptor != nil
    }

    /// Returns bytes written. Zero means unavailable or temporarily full. If a
    /// write is partial, retry only the unsent suffix while the launch is active.
    @discardableResult
    func send(_ bytes: Data) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let descriptor, !bytes.isEmpty else { return 0 }
        return bytes.withUnsafeBytes { buffer in
            while true {
                let count = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
                if count >= 0 { return count }
                if errno != EINTR { return 0 }
            }
        }
    }

    /// Terminal Ctrl-D: EOF on an empty canonical line, or byte 0x04 in raw mode.
    /// This does not close the PTY or discard its remaining output.
    @discardableResult
    func sendEOF() -> Bool { send(Data([0x04])) == 1 }

    func attach(_ descriptor: Int32) {
        lock.lock(); defer { lock.unlock() }
        self.descriptor = descriptor
    }

    func detach() {
        lock.lock(); defer { lock.unlock() }
        descriptor = nil
    }
}
