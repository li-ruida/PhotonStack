#if os(macOS)
import Darwin
import Foundation
import PhotonStackEngineBridge

/// A single short-lived handoff between two bundled workers. No name remains
/// in the shared-memory namespace. The app never maps the decoded pixels.
final class RawReviewMemory: @unchecked Sendable {
    struct Transfer: Sendable {
        let file: FileHandle
        let publishAt: URL?
    }

    private let lock = NSLock()
    private var pending: Transfer?
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())

    init() {
        pressure.setEventHandler { [weak self] in self?.discard() }
        pressure.resume()
    }

    deinit { pressure.cancel() }

    func discard() {
        lock.withLock { pending = nil }
    }

    // Called only after sequence admission, never from preflight or previews.
    func prepare(_ arguments: [String]) -> Transfer? {
        let previous = lock.withLock {
            defer { pending = nil }
            return pending
        }
        guard arguments.first == "deep-sky" else { return nil }
        var flags = arguments.dropFirst().makeIterator()
        var review = false, cache: URL?, output: URL?
        while let flag = flags.next() {
            if flag == "--analyze-only" { review = true; continue }
            if flag == "--from-master" || flag == "--preflight" { return nil }
            guard let value = flags.next() else { return nil }
            if flag == "--analysis-cache" { cache = URL(fileURLWithPath: value) }
            if flag == "--output-dir" { output = URL(fileURLWithPath: value) }
        }
        if !review {
            guard let cache, let previous,
                  previous.publishAt?.resolvingSymlinksInPath() == cache.resolvingSymlinksInPath() else { return nil }
            return Transfer(file: previous.file, publishAt: nil)
        }
        guard let output else { return nil }
        let fd = photonstack_create_review_memory_v1()
        guard fd >= 0 else { return nil }
        return Transfer(file: FileHandle(fileDescriptor: fd, closeOnDealloc: true),
                        publishAt: output.appendingPathComponent("analysis-cache.bin"))
    }

    func publish(_ transfer: Transfer) {
        var info = stat()
        guard transfer.publishAt != nil, fstat(transfer.file.fileDescriptor, &info) == 0, info.st_size > 0,
              photonstack_optional_memory_bytes_v1() >= 4 << 30 else { return }
        lock.withLock { pending = transfer }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { [weak self, weak file = transfer.file] in
            guard let self, let file else { return }
            self.lock.withLock {
                if self.pending?.file === file { self.pending = nil }
            }
        }
    }
}
#endif
