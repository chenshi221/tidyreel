import Foundation

/// A shared request has independently cancellable subscribers. The final subscriber
/// releases the underlying request, including a request suspended in retry backoff.
package final class SharedRead<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
    private var worker: Task<Void, Never>?
    private var abandoned = false

    package init<Owner: Actor>(on owner: Owner, operation: @escaping @Sendable (isolated Owner) async throws -> Value) {
        let task = Task {
            do { finish(.success(try await operation(owner))) }
            catch { finish(.failure(error)) }
        }
        lock.withLock { if result == nil { worker = task } }
    }

    private final class Subscriber: @unchecked Sendable {
        let id = UUID()
        // Accessed under the enclosing request's lock.
        var cancelled = false
    }

    package var isCancelled: Bool { lock.withLock { abandoned } }

    package func value(isolation: isolated (any Actor)? = #isolation) async throws -> Value {
        let subscriber = Subscriber()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completed: Result<Value, Error>? = lock.withLock {
                    if subscriber.cancelled || abandoned { return .failure(CancellationError()) }
                    if let result { return result }
                    waiters[subscriber.id] = continuation
                    return nil
                }
                if let completed { continuation.resume(with: completed) }
            }
        } onCancel: {
            self.cancel(subscriber)
        }
    }

    package func cancel() { cancel(nil) }

    private func cancel(_ subscriber: Subscriber?) {
        var removed: [CheckedContinuation<Value, Error>] = []
        let task = lock.withLock { () -> Task<Void, Never>? in
            if let subscriber {
                subscriber.cancelled = true
                if let waiter = waiters.removeValue(forKey: subscriber.id) { removed.append(waiter) }
            } else {
                removed = Array(waiters.values)
                waiters.removeAll()
            }
            guard waiters.isEmpty, result == nil else { return nil }
            abandoned = true
            return worker
        }
        task?.cancel()
        for waiter in removed { waiter.resume(throwing: CancellationError()) }
    }

    private func finish(_ outcome: Result<Value, Error>) {
        let pending = lock.withLock {
            result = outcome
            worker = nil
            let pending = waiters.values
            waiters.removeAll()
            return pending
        }
        for waiter in pending { waiter.resume(with: outcome) }
    }
}
