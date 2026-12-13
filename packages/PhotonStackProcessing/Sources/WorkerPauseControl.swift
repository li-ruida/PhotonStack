import Foundation
#if os(macOS)
import Darwin
#endif

/// One owner per foreground workflow. Only coordinator checkpoints can wait,
/// so a pause never suspends a thread inside a Metal command or file write.
public final class WorkerPauseControl: @unchecked Sendable {
    @TaskLocal public static var current: WorkerPauseControl?
    private let lock = NSLock()
    private var paused = false
    #if os(macOS)
    private var sender: FileHandle?
    #endif

    public init() {}

    @discardableResult
    public func requestPause(_ value: Bool) -> Bool {
        lock.withLock {
            if value == paused { return true }
            #if os(macOS)
            if let sender {
                var byte: UInt8 = value ? 80 : 82
                var result: Int
                repeat {
                    result = Darwin.send(sender.fileDescriptor, &byte, 1, MSG_DONTWAIT)
                } while result < 0 && errno == EINTR
                if result != 1 {
                    // Disconnecting releases a paused worker at EOF.
                    try? sender.close()
                    self.sender = nil
                    paused = false
                    return false
                }
            }
            #endif
            paused = value
            return true
        }
    }

    #if os(macOS)
    func connect() throws -> FileHandle {
        try lock.withLock {
            var descriptors = [Int32](repeating: -1, count: 2)
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw POSIXError(.ENFILE)
            }
            let input = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
            let output = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
            var enabled: Int32 = 1
            guard fcntl(descriptors[0], F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(descriptors[1], SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                             socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if paused { try output.write(contentsOf: Data([80])) }
            sender = output
            return input
        }
    }

    func disconnect() {
        lock.withLock { sender = nil }
    }
    #endif
}
