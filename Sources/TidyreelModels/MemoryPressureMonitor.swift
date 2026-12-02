import Dispatch

/// Owned by the cache. Install a weak-owner handler once after initialization.
package final class MemoryPressureMonitor: Sendable {
    private let source: any DispatchSourceMemoryPressure

    package init() {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.activate()
    }

    package func start(_ handler: @escaping @Sendable () -> Void) {
        source.setEventHandler(handler: handler)
    }

    deinit { source.cancel() }
}
