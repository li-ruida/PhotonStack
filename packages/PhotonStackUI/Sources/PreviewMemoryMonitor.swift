#if os(macOS)
import Dispatch
import Foundation

/// The dispatch source is immutable and owns its serialized event handler.
/// The weak capture allows the last preview owner to cancel it on teardown.
final class PreviewMemoryMonitor: @unchecked Sendable {
    private let source: DispatchSourceMemoryPressure

    init(handler: @escaping @Sendable (Bool) -> Void) {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            handler(!source.data.intersection([.warning, .critical]).isEmpty)
        }
        source.activate()
    }

    deinit { source.cancel() }
}
#endif
