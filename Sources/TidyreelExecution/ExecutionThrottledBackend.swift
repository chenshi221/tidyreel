import Foundation
import TidyreelModels

// MARK: - Concurrency Primitives

internal final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

internal final class WorkQueue<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let items: [Element]
    private var index = 0

    init(_ items: [Element]) {
        self.items = items
    }

    func next() -> Element? {
        lock.withLock {
            guard index < items.count else { return nil }
            defer { index += 1 }
            return items[index]
        }
    }
}

internal enum ExecutionOwner: Equatable {
    case task(TaskId)
    case batch(BatchId)
}

internal final class ActiveJobTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: (owner: ExecutionOwner, task: Task<Void, Never>)] = [:]
    private var finishedEarly: Set<UUID> = []

    func register(_ id: UUID, owner: ExecutionOwner, task: Task<Void, Never>) {
        lock.withLock {
            if finishedEarly.remove(id) == nil {
                tasks[id] = (owner, task)
            }
        }
    }

    func unregister(_ id: UUID) {
        lock.withLock {
            if tasks.removeValue(forKey: id) == nil {
                finishedEarly.insert(id)
            }
        }
    }

    func snapshot(owner: ExecutionOwner?) -> [Task<Void, Never>] {
        lock.withLock {
            tasks.values.compactMap { job in
                owner == nil || owner == job.owner ? job.task : nil
            }
        }
    }
}

// MARK: - Throttled & Retrying Backend Wrapper

internal final class ExecutionThrottledBackend: StorageBackend, RangeReadableBackend, @unchecked Sendable {
    let inner: any StorageBackend
    let minIntervalMs: Int
    let backoffMs: [Int]
    let sleepMs: @Sendable (Int) async -> Void

    private let lock = NSLock()
    private var lastSlot: TimeInterval = 0
    private var cooldownUntil: TimeInterval = 0

    init(
        inner: any StorageBackend,
        minIntervalMs: Int,
        backoffMs: [Int],
        sleepMs: @escaping @Sendable (Int) async -> Void
    ) {
        self.inner = inner
        self.minIntervalMs = max(0, minIntervalMs)
        self.backoffMs = backoffMs
        self.sleepMs = sleepMs
    }

    var managesReadRetries: Bool { true }
    var supportsServerBatching: Bool { inner.supportsServerBatching }
    var supportsAtomicRelocate: Bool { inner.supportsAtomicRelocate }

    static func isAlreadyThrottled(_ backend: any StorageBackend) -> Bool {
        if backend is ExecutionThrottledBackend { return true }
        let typeName = String(describing: type(of: backend))
        if typeName == "ThrottledBackend" { return true }
        for child in Mirror(reflecting: backend).children {
            if let wrapped = child.value as? any StorageBackend, isAlreadyThrottled(wrapped) {
                return true
            }
        }
        return false
    }

    private func acquireSlot(afterOwnCooldown ownCooldown: TimeInterval) async {
        let intervalSec = Double(minIntervalMs) / 1000.0
        var observed = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            let scheduled = lock.withLock {
                var earliest = minIntervalMs > 0 ? lastSlot + intervalSec : observed
                if cooldownUntil > ownCooldown { earliest = max(earliest, cooldownUntil) }
                if earliest <= observed, minIntervalMs > 0 { lastSlot = observed }
                return earliest
            }
            if scheduled <= observed { return }
            let delay = ((scheduled - observed) * 1000).rounded(.up)
            await sleepMs(Int(min(delay, Double(Int.max).nextDown)))
            observed = max(scheduled, ProcessInfo.processInfo.systemUptime)
        }
    }

    @discardableResult
    private func advanceCooldown(delayMs: Int) -> TimeInterval {
        lock.withLock {
            let until = ProcessInfo.processInfo.systemUptime + Double(max(0, delayMs)) / 1000.0
            if until > cooldownUntil {
                cooldownUntil = until
            }
            return until
        }
    }

    private func call<T>(allowRetry: Bool = false, _ fn: () async throws -> T) async throws -> T {
        var attempt = 0
        var ownCooldown: TimeInterval = 0
        while true {
            try Task.checkCancellation()
            await acquireSlot(afterOwnCooldown: ownCooldown)
            try Task.checkCancellation()
            do {
                return try await fn()
            } catch let e as StorageError {
                let retryable = e.code == .rateLimited || e.code == .network || e.code == .busy
                if !allowRetry || !retryable || attempt >= backoffMs.count {
                    if e.code == .rateLimited {
                        _ = advanceCooldown(delayMs: backoffMs.last ?? 1000)
                    }
                    throw e
                }
                let delay = backoffMs[attempt]
                if e.code == .rateLimited {
                    ownCooldown = advanceCooldown(delayMs: delay)
                }
                await sleepMs(delay)
                attempt += 1
            }
        }
    }

    func list(_ dir: String, refresh: Bool) async throws -> [RemoteEntry] {
        try await call(allowRetry: !inner.managesReadRetries) { try await inner.list(dir, refresh: refresh) }
    }

    func mkdirs(_ dir: String) async throws {
        try await call { try await inner.mkdirs(dir) }
    }

    func rename(_ path: String, newName: String) async throws {
        try await call { try await inner.rename(path, newName: newName) }
    }

    func atomicRelocate(from src: String, to dst: String) async throws {
        try await call { try await inner.atomicRelocate(from: src, to: dst) }
    }

    func renameMany(_ dir: String, names: [String: String]) async throws {
        if inner.supportsServerBatching {
            try await call { try await inner.renameMany(dir, names: names) }
            return
        }
        for oldName in names.keys.sorted() {
            if let newName = names[oldName] {
                try await rename(joinPath(dir, oldName), newName: newName)
            }
        }
    }

    func move(srcDir: String, dstDir: String, names: [String]) async throws {
        if inner.supportsServerBatching {
            try await call { try await inner.move(srcDir: srcDir, dstDir: dstDir, names: names) }
            return
        }
        for name in names {
            try await call { try await inner.move(srcDir: srcDir, dstDir: dstDir, names: [name]) }
        }
    }

    func removeScannedFile(_ path: String, identity: String?) async throws {
        try await call(allowRetry: false) { try await inner.removeScannedFile(path, identity: identity) }
    }

    func removeDirectoryIfEmpty(_ dir: String, removingSystemFiles: Bool) async throws -> Bool {
        try await call(allowRetry: false) { try await inner.removeDirectoryIfEmpty(dir, removingSystemFiles: removingSystemFiles) }
    }

    func remove(dir: String, names: [String]) async throws {
        if inner.supportsServerBatching {
            try await call { try await inner.remove(dir: dir, names: names) }
            return
        }
        for name in names {
            try await call { try await inner.remove(dir: dir, names: [name]) }
        }
    }

    func exists(_ path: String) async throws -> Bool {
        try await call(allowRetry: !inner.managesReadRetries) { try await inner.exists(path) }
    }

    func read(_ path: String) async throws -> Data {
        try await call(allowRetry: !inner.managesReadRetries) { try await inner.read(path) }
    }

    func readRange(path: String, start: Int64, length: Int) async throws -> Data {
        guard let readable = inner as? any RangeReadableBackend else {
            throw StorageError(.other, "不支持分段读取")
        }
        return try await call(allowRetry: !inner.managesReadRetries) { try await readable.readRange(path: path, start: start, length: length) }
    }

    func write(_ path: String, bytes: Data) async throws {
        try await call { try await inner.write(path, bytes: bytes) }
    }

    func ping() async throws {
        try await call(allowRetry: !inner.managesReadRetries) { try await inner.ping() }
    }

    func close() async {
        await inner.close()
    }
}
