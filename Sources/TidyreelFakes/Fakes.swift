import Foundation
import TidyreelDemoSupport
import TidyreelModels

public typealias FakeMetadataProvider = TidyreelDemoSupport.FakeMetadataProvider
public typealias MemoryStorageBackend = TidyreelDemoSupport.MemoryStorageBackend

public actor MemoryTaskStore: TaskStore {
    private var summaries: [TaskId: TaskSummary] = [:]
    private var reviews: [TaskId: StoredTaskReview] = [:]

    public init() {}

    public func saveSummary(_ summary: TaskSummary) async throws {
        summaries[summary.id] = summary
    }

    public func saveReview(
        id: TaskId,
        scan: ScanResult,
        decisions: [GroupId: GroupDecision],
        unassignedDeletes: [String: Bool] = [:]
    ) async throws {
        reviews[id] = StoredTaskReview(scan: scan, decisions: decisions, unassignedDeletes: unassignedDeletes)
    }

    public func clearReview(id: TaskId) async throws {
        reviews.removeValue(forKey: id)
    }

    public func loadSummaries() async throws -> [TaskSummary] {
        Array(summaries.values)
    }

    public func loadReview(id: TaskId) async throws -> StoredTaskReview? {
        reviews[id]
    }

    public func loadAll() async throws -> [StoredTask] {
        summaries.values.map { s in
            let r = reviews[s.id]
            return StoredTask(
                summary: s,
                scan: r?.scan,
                decisions: r?.decisions ?? [:],
                unassignedDeletes: r?.unassignedDeletes ?? [:]
            )
        }
    }

    public func delete(id: TaskId) async throws {
        summaries.removeValue(forKey: id)
        reviews.removeValue(forKey: id)
    }
}

public actor MemoryHistoryStore: HistoryStore {
    private struct BatchEntry {
        var id: BatchId
        var task: TaskId
        var connection: ConnectionId
        var createdAt: Date
        var records: [HistoryRecord]
    }

    private var store: [BatchId: BatchEntry] = [:]
    private var order: [BatchId] = []
    private var seq = 0

    public init() {}

    public func setCyclePhase(_ phase: RelocationCyclePhase, batch: BatchId, ops: [OpId]) async throws {
        guard var entry = store[batch] else { throw StorageError(.notFound, batch.value) }
        let ids = Set(ops)
        for index in entry.records.indices where ids.contains(entry.records[index].op.id) {
            entry.records[index].cyclePhase = phase
        }
        store[batch] = entry
    }

    public func saveWrittenDigest(_ digest: String, batch: BatchId, op: OpId) async throws {
        guard let i = store[batch]?.records.firstIndex(where: { $0.op.id == op }) else { return }
        store[batch]?.records[i].writtenDigest = digest
    }

    public func beginBatch(task: TaskId, connection: ConnectionId, ops: [RenameOp]) async throws -> BatchId {
        seq += 1
        let id = BatchId("B\(seq)")
        let now = Date()
        let recs = ops.map { HistoryRecord(batch: id, op: $0, status: .pending, cyclePhase: .planned, updatedAt: now) }
        store[id] = BatchEntry(id: id, task: task, connection: connection, createdAt: now, records: recs)
        order.append(id)
        return id
    }

    public func mark(batch: BatchId, op: OpId, status: OpStatus, error: String? = nil) async throws {
        guard var entry = store[batch] else { return }
        if let idx = entry.records.firstIndex(where: { $0.op.id == op }) {
            entry.records[idx].status = status
            entry.records[idx].error = error
            entry.records[idx].updatedAt = Date()
            store[batch] = entry
        }
    }

    public func records(batch: BatchId) async throws -> [HistoryRecord] {
        store[batch]?.records ?? []
    }

    public func batches() async throws -> [BatchSummary] {
        order.reversed().compactMap { id in
            guard let e = store[id] else { return nil }
            let done = e.records.filter { $0.status == .done }.count
            let failed = e.records.filter { $0.status == .failed }.count
            let undone = !e.records.isEmpty && e.records.allSatisfy { $0.status == .undone || $0.status == .skipped }
            return BatchSummary(
                id: e.id,
                task: e.task,
                connection: e.connection,
                createdAt: e.createdAt,
                total: e.records.count,
                done: done,
                failed: failed,
                undone: undone
            )
        }
    }

    public func isOrganized(connection: ConnectionId, path: String) async throws -> Bool {
        let set = try await areOrganized(connection: connection, paths: [path])
        return set.contains(path)
    }

    public func areOrganized(connection: ConnectionId, paths: [String]) async throws -> Set<String> {
        let targets = Set(paths)
        var organized: Set<String> = []
        for entry in store.values where entry.connection == connection {
            for r in entry.records where r.status == .done && targets.contains(r.op.dst) {
                organized.insert(r.op.dst)
            }
        }
        return organized
    }

    public func deleteTask(_ task: TaskId) async throws {
        let ids = store.values.filter { $0.task == task }.map(\.id)
        for id in ids {
            store.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
    }
}
