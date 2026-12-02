import Foundation
import SQLite3
import TidyreelModels

/// Pure-Swift `HistoryStore` backed by `SQLiteDatabase`, 100% compatible with Drift's
/// `batches` and `history_records` tables (`drift_history_store.dart`).
public final class SQLiteHistoryStore: HistoryStore, @unchecked Sendable {
    /// Maximum SQLite bound path placeholders per `areOrganized` chunked query (<= 400).
    private static let maxPlaceholdersPerQuery = 400

    private struct FolderMove: Sendable {
        let src: String
        let dst: String
    }

    private struct FolderMoveIndex: Sendable {
        var moves: [String: [FolderMove]] = [:]
        // Destination -> batch -> move offsets in journal order.
        var offsets: [String: [String: [Int]]] = [:]

        mutating func append(_ move: FolderMove, batch: String) {
            let index = moves[batch]?.count ?? 0
            moves[batch, default: []].append(move)
            offsets[move.dst, default: [:]][batch, default: []].append(index)
        }

        func reverseMappings(for path: String) -> [String: String] {
            guard !offsets.isEmpty else { return [:] }
            var latest: [String: Int] = [:]
            forEachDestination(in: path) { batches in
                for (batch, indices) in batches {
                    if let last = indices.last { latest[batch] = max(latest[batch] ?? -1, last) }
                }
            }

            var result: [String: String] = [:]
            for (batch, start) in latest {
                guard let journal = moves[batch] else { continue }
                var current = path
                var index: Int? = start
                while let i = index {
                    let move = journal[i]
                    current = move.src + current.dropFirst(move.dst.count)
                    index = nil
                    // Only earlier records may undo this path's next enclosing rename.
                    forEachDestination(in: current) { batches in
                        guard let indices = batches[batch] else { return }
                        var lo = 0
                        var hi = indices.count
                        while lo < hi {
                            let mid = lo + (hi - lo) / 2
                            if indices[mid] < i { lo = mid + 1 } else { hi = mid }
                        }
                        if lo > 0 { index = max(index ?? -1, indices[lo - 1]) }
                    }
                }
                if current != path { result[batch] = current }
            }
            return result
        }

        private func forEachDestination(in path: String, _ visit: ([String: [Int]]) -> Void) {
            if let exact = offsets[path] { visit(exact) }
            for i in path.indices where path[i] == "/" {
                if let enclosing = offsets[String(path[..<i])] { visit(enclosing) }
            }
        }
    }

    private struct MarkUpdate: Sendable {
        let op: OpId
        let status: OpStatus
        let error: String?
    }

    private struct FolderMovesCacheState {
        var generation: UInt64 = 0
        var byConnection: [ConnectionId: FolderMoveIndex] = [:]
        var batchMeta: [BatchId: (connection: ConnectionId, hasFolderMoves: Bool)] = [:]
    }

    private let db: SQLiteDatabase
    private let cacheLock = NSLock()
    private var folderMovesState = FolderMovesCacheState()

    public init(db: SQLiteDatabase) {
        self.db = db
    }

    public func setCyclePhase(_ phase: RelocationCyclePhase, batch: BatchId, ops: [OpId]) async throws {
        guard !ops.isEmpty else { return }
        try await db.withConnection { conn in
            try conn.withTransaction {
                let stmt = try conn.prepareCached("UPDATE history_records SET cycle_phase = ? WHERE batch_id = ? AND op_id = ?")
                for op in ops {
                    stmt.reset()
                    try stmt.bindInt(1, phase.rawValue)
                    try stmt.bindText(2, batch.value)
                    try stmt.bindText(3, op.value)
                    try stmt.step()
                    guard conn.changes() == 1 else {
                        throw SQLiteError(code: SQLITE_NOTFOUND, message: "Missing cycle journal row for \(op.value)")
                    }
                }
            }
        }
    }

    public func saveWrittenDigest(_ digest: String, batch: BatchId, op: OpId) async throws {
        try await db.withConnection { conn in
            let stmt = try conn.prepareCached("UPDATE history_records SET written_digest = ? WHERE batch_id = ? AND op_id = ?")
            try stmt.bindText(1, digest)
            try stmt.bindText(2, batch.value)
            try stmt.bindText(3, op.value)
            try stmt.step()
        }
    }

    public func beginBatch(
        task: TaskId,
        connection: ConnectionId,
        ops: [RenameOp]
    ) async throws -> BatchId {
        let hasFolderMoves = ops.contains { $0.phase == .folders && $0.kind == .relocate }
        let batchId = try await db.withConnection { conn in
            let now = Date()
            let micros = Int64((now.timeIntervalSince1970 * 1_000_000).rounded())
            let rand = Int.random(in: 0..<(1 << 20))
            let batchId = BatchId("B\(String(micros, radix: 36))\(String(rand, radix: 36))")

            try conn.withTransaction {
                let batchStmt = try conn.prepareCached("""
                    INSERT INTO batches (id, task_id, connection_id, created_at)
                    VALUES (?, ?, ?, ?)
                    """)
                try batchStmt.bindText(1, batchId.value)
                try batchStmt.bindText(2, task.value)
                try batchStmt.bindText(3, connection.value)
                try batchStmt.bindDateSeconds(4, now)
                try batchStmt.step()

                if !ops.isEmpty {
                    let recStmt = try conn.prepareCached("""
                        INSERT INTO history_records (
                            batch_id, op_id, seq, kind, phase, src, dst,
                            group_id, selected, warning, overwrite, status, error, updated_at, delete_identity, cycle_phase
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?)
                        """)
                    for (seq, op) in ops.enumerated() {
                        recStmt.reset()
                        try recStmt.bindText(1, batchId.value)
                        try recStmt.bindText(2, op.id.value)
                        try recStmt.bindInt(3, seq)
                        try recStmt.bindText(4, op.kind.rawValue)
                        try recStmt.bindText(5, op.phase.rawValue)
                        try recStmt.bindText(6, op.src)
                        try recStmt.bindText(7, op.dst)
                        try recStmt.bindText(8, op.group?.value)
                        try recStmt.bindBool(9, op.selected)
                        try recStmt.bindText(10, op.warning)
                        try recStmt.bindBool(11, op.overwrite)
                        try recStmt.bindText(12, OpStatus.pending.rawValue)
                        try recStmt.bindDateSeconds(13, now)
                        try recStmt.bindText(14, op.deleteIdentity)
                        try recStmt.bindInt(15, RelocationCyclePhase.planned.rawValue)
                        try recStmt.step()
                    }
                }
            }
            return batchId
        }

        cacheLock.withLock {
            folderMovesState.generation &+= 1
            folderMovesState.batchMeta[batchId] = (connection: connection, hasFolderMoves: hasFolderMoves)
            folderMovesState.byConnection.removeValue(forKey: connection)
        }

        return batchId
    }

    public func mark(
        batch: BatchId,
        op: OpId,
        status: OpStatus,
        error: String? = nil
    ) async throws {
        try await db.withConnection { conn in
            let stmt = try conn.prepareCached("""
                UPDATE history_records
                SET status = ?, error = ?, updated_at = ?
                WHERE batch_id = ? AND op_id = ?
                """)
            try stmt.bindText(1, status.rawValue)
            try stmt.bindText(2, error)
            try stmt.bindDateSeconds(3, Date())
            try stmt.bindText(4, batch.value)
            try stmt.bindText(5, op.value)
            try stmt.step()
        }
        invalidateFolderMoves(forBatch: batch)
    }

    /// Updates multiple operation statuses in a single SQLite transaction using a cached statement.
    public func markBatch(
        batch: BatchId,
        updates: [(op: OpId, status: OpStatus, error: String?)]
    ) async throws {
        guard !updates.isEmpty else { return }
        let items = updates.map { MarkUpdate(op: $0.op, status: $0.status, error: $0.error) }
        try await db.withConnection { conn in
            let now = Date()
            try conn.withTransaction {
                let stmt = try conn.prepareCached("""
                    UPDATE history_records
                    SET status = ?, error = ?, updated_at = ?
                    WHERE batch_id = ? AND op_id = ?
                    """)
                for item in items {
                    stmt.reset()
                    try stmt.bindText(1, item.status.rawValue)
                    try stmt.bindText(2, item.error)
                    try stmt.bindDateSeconds(3, now)
                    try stmt.bindText(4, batch.value)
                    try stmt.bindText(5, item.op.value)
                    try stmt.step()
                }
            }
        }
        invalidateFolderMoves(forBatch: batch)
    }

    /// Resets all `failed` and `skipped` records in `batch` back to `pending` with `error = NULL`
    /// in a single indexed SQL UPDATE.
    public func resetFailedToPending(batch: BatchId) async throws {
        try await db.withConnection { conn in
            let stmt = try conn.prepareCached("""
                UPDATE history_records
                SET status = ?, error = NULL, updated_at = ?
                WHERE batch_id = ? AND status IN (?, ?)
                """)
            try stmt.bindText(1, OpStatus.pending.rawValue)
            try stmt.bindDateSeconds(2, Date())
            try stmt.bindText(3, batch.value)
            try stmt.bindText(4, OpStatus.failed.rawValue)
            try stmt.bindText(5, OpStatus.skipped.rawValue)
            try stmt.step()
        }
        invalidateFolderMoves(forBatch: batch)
    }

    /// Fetches only the latest `BatchSummary` for `task` using `idx_batches_task_created`
    /// and `idx_history_batch_status`, avoiding a full `batches()` scan.
    public func latestBatch(task: TaskId) async throws -> BatchSummary? {
        try await db.withConnection { conn in
            let batchStmt = try conn.prepareCached("""
                SELECT id, task_id, connection_id, created_at
                FROM batches
                WHERE task_id = ?
                ORDER BY created_at DESC, rowid DESC
                LIMIT 1
                """)
            try batchStmt.bindText(1, task.value)
            guard try batchStmt.step() else {
                batchStmt.reset()
                return nil
            }
            let batchId = batchStmt.columnText(0)
            let taskId = batchStmt.columnText(1)
            let connectionId = batchStmt.columnText(2)
            let createdAt = batchStmt.columnDateSeconds(3)
            batchStmt.reset()

            let countStmt = try conn.prepareCached("""
                SELECT status, COUNT(*)
                FROM history_records
                WHERE batch_id = ?
                GROUP BY status
                """)
            try countStmt.bindText(1, batchId)
            var counts: [String: Int] = [:]
            while try countStmt.step() {
                counts[countStmt.columnText(0)] = countStmt.columnInt(1)
            }
            countStmt.reset()

            let total = counts.values.reduce(0, +)
            let done = counts[OpStatus.done.rawValue] ?? 0
            let failed = counts[OpStatus.failed.rawValue] ?? 0
            let undoneCount = counts[OpStatus.undone.rawValue] ?? 0
            let undone = (done == 0 && undoneCount > 0)
            return BatchSummary(
                id: BatchId(batchId),
                task: TaskId(taskId),
                connection: ConnectionId(connectionId),
                createdAt: createdAt,
                total: total,
                done: done,
                failed: failed,
                undone: undone
            )
        }
    }

    private static let recordColumns = """
        batch_id, op_id, kind, phase, src, dst, group_id, selected, warning, overwrite,
        status, error, updated_at, written_digest, delete_identity, cycle_phase
        """

    private static func decodeRecord(_ stmt: SQLiteStatement) -> HistoryRecord {
        let batchId = BatchId(stmt.columnText(0))
        let opId = OpId(stmt.columnText(1))
        let kind = OpKind(rawValue: stmt.columnText(2)) ?? .relocate
        let phase = ExecPhase(rawValue: stmt.columnText(3)) ?? .files
        let src = stmt.columnText(4)
        let dst = stmt.columnText(5)
        let group = stmt.columnOptionalText(6).map { GroupId($0) }
        let selected = stmt.columnBool(7)
        let warning = stmt.columnOptionalText(8)
        let overwrite = stmt.columnBool(9)
        let status = OpStatus(rawValue: stmt.columnText(10)) ?? .pending
        let error = stmt.columnOptionalText(11)
        let updatedAt = stmt.columnDateSeconds(12)

        return HistoryRecord(
            batch: batchId,
            op: RenameOp(
                id: opId,
                kind: kind,
                phase: phase,
                src: src,
                dst: dst,
                group: group,
                selected: selected,
                warning: warning,
                overwrite: overwrite,
                deleteIdentity: stmt.columnOptionalText(14)
            ),
            status: status,
            cyclePhase: RelocationCyclePhase(rawValue: stmt.columnInt(15)),
            writtenDigest: stmt.columnOptionalText(13),
            error: error,
            updatedAt: updatedAt
        )
    }

    public func records(batch: BatchId) async throws -> [HistoryRecord] {
        try await db.withConnection { conn in
            let stmt = try conn.prepareCached("""
                SELECT \(Self.recordColumns) FROM history_records WHERE batch_id = ? ORDER BY seq
                """)
            try stmt.bindText(1, batch.value)
            var records: [HistoryRecord] = []
            while try stmt.step() { records.append(Self.decodeRecord(stmt)) }
            return records
        }
    }

    public func record(batch: BatchId, op: OpId) async throws -> HistoryRecord? {
        try await db.withConnection { conn in
            var row: HistoryRecord?
            try Self.forSelectedRows(conn, batch: batch, ids: [op], columns: Self.recordColumns) { stmt in
                row = Self.decodeRecord(stmt)
            }
            return row
        }
    }

    /// Binds selected IDs in chunks against the (batch_id, op_id) primary key.
    private static func forSelectedRows(
        _ conn: SQLiteConnection, batch: BatchId, ids: Set<OpId>, columns: String,
        read: (SQLiteStatement) -> Void
    ) throws {
        let ids = Array(ids)
        for start in stride(from: 0, to: ids.count, by: maxPlaceholdersPerQuery) {
            let chunk = ids[start..<min(start + maxPlaceholdersPerQuery, ids.count)]
            let slots = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let stmt = try conn.prepareCached("""
                SELECT \(columns) FROM history_records WHERE batch_id = ? AND op_id IN (\(slots))
                """)
            try stmt.bindText(1, batch.value)
            for (offset, op) in chunk.enumerated() {
                try stmt.bindText(Int32(offset + 2), op.value)
            }
            while try stmt.step() { read(stmt) }
        }
    }

    public func undoSnapshot(batch: BatchId, only: Set<OpId>?) async throws -> UndoSnapshot {
        try await db.withConnection { conn in
            try conn.withTransaction(deferred: true) {
                guard let only else {
                    let stmt = try conn.prepareCached("""
                        SELECT \(Self.recordColumns) FROM history_records WHERE batch_id = ? AND status = 'done' ORDER BY seq
                        """)
                    try stmt.bindText(1, batch.value)
                    var selected: [HistoryRecord] = []
                    var folders: [RenameOp] = []
                    while try stmt.step() {
                        let row = Self.decodeRecord(stmt)
                        selected.append(row)
                        if row.op.phase == .folders && row.op.kind == .relocate { folders.append(row.op) }
                    }
                    return UndoSnapshot(selected: selected, folderMoves: folders)
                }

                var selected: [(seq: Int, row: HistoryRecord)] = []
                try Self.forSelectedRows(conn, batch: batch, ids: only, columns: Self.recordColumns + ", seq") { stmt in
                    if stmt.columnText(10) == OpStatus.done.rawValue {
                        selected.append((stmt.columnInt(16), Self.decodeRecord(stmt)))
                    }
                }
                var folders: [RenameOp] = []
                if !selected.isEmpty {
                    let stmt = try conn.prepareCached("""
                        SELECT op_id, src, dst FROM history_records INDEXED BY idx_history_batch_phase
                        WHERE batch_id = ? AND phase = 'folders' AND kind = 'relocate' AND status = 'done'
                        ORDER BY seq
                        """)
                    try stmt.bindText(1, batch.value)
                    while try stmt.step() {
                        folders.append(RenameOp(
                            id: OpId(stmt.columnText(0)), kind: .relocate, phase: .folders,
                            src: stmt.columnText(1), dst: stmt.columnText(2)
                        ))
                    }
                }
                selected.sort { $0.seq < $1.seq }
                return UndoSnapshot(selected: selected.map(\.row), folderMoves: folders)
            }
        }
    }

    public func undoOutcome(batch: BatchId, attempted: Set<OpId>) async throws -> (remaining: Bool, statuses: [OpId: OpStatus]) {
        try await db.withConnection { conn in
            try conn.withTransaction(deferred: true) {
                var statuses: [OpId: OpStatus] = [:]
                try Self.forSelectedRows(conn, batch: batch, ids: attempted, columns: "op_id, status") { stmt in
                    statuses[OpId(stmt.columnText(0))] = OpStatus(rawValue: stmt.columnText(1)) ?? .pending
                }
                let stmt = try conn.prepareCached("SELECT 1 FROM history_records WHERE batch_id = ? AND status = 'done' LIMIT 1")
                try stmt.bindText(1, batch.value)
                let remaining = try stmt.step()
                stmt.reset()
                return (remaining, statuses)
            }
        }
    }

    public func batches() async throws -> [BatchSummary] {
        try await db.withConnection { conn in
            struct RawBatch {
                let id: String
                let taskId: String
                let connectionId: String
                let createdAt: Date
            }

            let batchStmt = try conn.prepareCached("""
                SELECT id, task_id, connection_id, created_at
                FROM batches
                ORDER BY created_at DESC, rowid DESC
                """)
            var rawBatches: [RawBatch] = []
            while try batchStmt.step() {
                rawBatches.append(
                    RawBatch(
                        id: batchStmt.columnText(0),
                        taskId: batchStmt.columnText(1),
                        connectionId: batchStmt.columnText(2),
                        createdAt: batchStmt.columnDateSeconds(3)
                    )
                )
            }
            batchStmt.reset()
            if rawBatches.isEmpty { return [] }

            let countStmt = try conn.prepareCached("""
                SELECT batch_id, status, COUNT(*)
                FROM history_records
                GROUP BY batch_id, status
                """)
            var counts: [String: [String: Int]] = [:]
            while try countStmt.step() {
                let bId = countStmt.columnText(0)
                let status = countStmt.columnText(1)
                let cnt = countStmt.columnInt(2)
                counts[bId, default: [:]][status] = cnt
            }
            countStmt.reset()

            return rawBatches.map { b in
                let c = counts[b.id] ?? [:]
                let total = c.values.reduce(0, +)
                let done = c[OpStatus.done.rawValue] ?? 0
                let failed = c[OpStatus.failed.rawValue] ?? 0
                let undoneCount = c[OpStatus.undone.rawValue] ?? 0
                let undone = (done == 0 && undoneCount > 0)
                return BatchSummary(
                    id: BatchId(b.id),
                    task: TaskId(b.taskId),
                    connection: ConnectionId(b.connectionId),
                    createdAt: b.createdAt,
                    total: total,
                    done: done,
                    failed: failed,
                    undone: undone
                )
            }
        }
    }

    public func isOrganized(connection: ConnectionId, path: String) async throws -> Bool {
        let found = try await areOrganized(connection: connection, paths: [path])
        return found.contains(path)
    }

    public func areOrganized(connection: ConnectionId, paths: [String]) async throws -> Set<String> {
        let uniquePaths = Array(Set(paths))
        if uniquePaths.isEmpty { return [] }

        let (cachedMoves, startGeneration) = cacheLock.withLock {
            (folderMovesState.byConnection[connection], folderMovesState.generation)
        }

        let folderMoves: FolderMoveIndex
        if let cachedMoves {
            folderMoves = cachedMoves
        } else {
            let loaded = try await db.withConnection { conn in
                try Self.loadFolderMoves(conn: conn, connection: connection)
            }
            cacheLock.withLock {
                if folderMovesState.generation == startGeneration {
                    folderMovesState.byConnection[connection] = loaded
                }
            }
            folderMoves = loaded
        }

        return try await db.withConnection { conn in
            // Candidate pre-folder-rename paths for each batch that renamed folders:
            // preFolderDst -> [(requiredBatchId, originalQueriedPath)]
            var preFolderToOrig: [String: [(String?, String)]] = [:]
            preFolderToOrig.reserveCapacity(uniquePaths.count)

            for path in uniquePaths {
                preFolderToOrig[path, default: []].append((nil, path))
                for (batchId, pre) in folderMoves.reverseMappings(for: path) {
                    preFolderToOrig[pre, default: []].append((batchId, path))
                }
            }

            let queryList = Array(preFolderToOrig.keys)
            var out: Set<String> = []
            let chunkSize = Self.maxPlaceholdersPerQuery

            var index = 0
            while index < queryList.count {
                let end = min(index + chunkSize, queryList.count)
                let chunk = queryList[index..<end]
                index = end

                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let sql = """
                    SELECT history_records.batch_id, history_records.dst
                    FROM history_records
                    INNER JOIN batches ON batches.id = history_records.batch_id
                    WHERE batches.connection_id = ?
                      AND history_records.dst IN (\(placeholders))
                      AND history_records.status = ?
                    """
                let stmt = try conn.prepareCached(sql)
                try stmt.bindText(1, connection.value)
                var bindIdx: Int32 = 2
                for candidatePath in chunk {
                    try stmt.bindText(bindIdx, candidatePath)
                    bindIdx += 1
                }
                try stmt.bindText(bindIdx, OpStatus.done.rawValue)

                while try stmt.step() {
                    let batchId = stmt.columnText(0)
                    let dst = stmt.columnText(1)
                    if let mappings = preFolderToOrig[dst] {
                        for (reqBatch, origPath) in mappings {
                            if reqBatch == nil || reqBatch == batchId {
                                out.insert(origPath)
                            }
                        }
                    }
                }
            }

            return out
        }
    }

    public func deleteTask(_ task: TaskId) async throws {
        try await db.withConnection { conn in
            try conn.withTransaction {
                let delRecords = try conn.prepareCached("""
                    DELETE FROM history_records
                    WHERE batch_id IN (SELECT id FROM batches WHERE task_id = ?)
                    """)
                try delRecords.bindText(1, task.value)
                try delRecords.step()

                let delBatches = try conn.prepareCached("""
                    DELETE FROM batches
                    WHERE task_id = ?
                    """)
                try delBatches.bindText(1, task.value)
                try delBatches.step()
            }
        }
        cacheLock.withLock {
            folderMovesState.generation &+= 1
            folderMovesState.byConnection.removeAll()
            folderMovesState.batchMeta.removeAll()
        }
    }

    // MARK: - Helpers

    private func invalidateFolderMoves(forBatch batch: BatchId) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let meta = folderMovesState.batchMeta[batch] {
            if meta.hasFolderMoves {
                folderMovesState.generation &+= 1
                folderMovesState.byConnection.removeValue(forKey: meta.connection)
            }
        } else {
            folderMovesState.generation &+= 1
            folderMovesState.byConnection.removeAll()
        }
    }

    private static func loadFolderMoves(
        conn: SQLiteConnection,
        connection: ConnectionId
    ) throws -> FolderMoveIndex {
        let stmt = try conn.prepareCached("""
            SELECT history_records.batch_id, history_records.src, history_records.dst
            FROM history_records
            INNER JOIN batches ON batches.id = history_records.batch_id
            WHERE batches.connection_id = ?
              AND history_records.phase = ?
              AND history_records.kind = ?
              AND history_records.status = ?
            ORDER BY history_records.seq ASC
            """)
        try stmt.bindText(1, connection.value)
        try stmt.bindText(2, ExecPhase.folders.rawValue)
        try stmt.bindText(3, OpKind.relocate.rawValue)
        try stmt.bindText(4, OpStatus.done.rawValue)

        var index = FolderMoveIndex()
        while try stmt.step() {
            let batchId = stmt.columnText(0)
            let src = stmt.columnText(1)
            let dst = stmt.columnText(2)
            index.append(FolderMove(src: src, dst: dst), batch: batchId)
        }
        stmt.reset()
        return index
    }
}
