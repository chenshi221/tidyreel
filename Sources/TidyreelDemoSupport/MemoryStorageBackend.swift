import Foundation
import TidyreelModels

public actor MemoryStorageBackend: RangeReadableBackend {
    private var files: [String: Data] = [:]
    private var dirs: Set<String> = ["/"]
    private var fileIDs: [String: String] = [:]
    private var modDates: [String: Date] = [:]

    public init(initialSizes: [String: Int] = [:], initialFiles: [String: Data] = [:]) {
        var initFiles: [String: Data] = [:]
        var initDirs: Set<String> = ["/"]
        func addParents(_ path: String) {
            var cur = dirOf(path)
            while true {
                initDirs.insert(cur)
                if cur == "/" { break }
                cur = dirOf(cur)
            }
        }
        for (rawPath, size) in initialSizes {
            let p = normalizeDir(rawPath)
            initFiles[p] = Data(count: max(0, size))
            addParents(p)
        }
        for (rawPath, data) in initialFiles {
            let p = normalizeDir(rawPath)
            initFiles[p] = data
            addParents(p)
        }
        self.fileIDs = Dictionary(uniqueKeysWithValues: initFiles.keys.map { ($0, "seed:" + $0) })
        self.files = initFiles
        self.dirs = initDirs
    }

    private func registerParents(of path: String) {
        var cur = dirOf(path)
        while true {
            dirs.insert(cur)
            if cur == "/" { break }
            cur = dirOf(cur)
        }
    }

    public func list(_ dir: String, refresh: Bool = false) async throws -> [RemoteEntry] {
        let norm = normalizeDir(dir)
        guard dirs.contains(norm) else {
            throw StorageError(.notFound, "目录不存在：\(norm)")
        }
        var out: [RemoteEntry] = []
        var seenDirs: Set<String> = []
        for d in dirs where d != norm && dirOf(d) == norm {
            if seenDirs.insert(d).inserted {
                out.append(RemoteEntry(path: d, name: baseOf(d), isDir: true, size: 0, modified: modDates[d]))
            }
        }
        for (f, data) in files where dirOf(f) == norm {
            out.append(RemoteEntry(path: f, name: baseOf(f), isDir: false, size: Int64(data.count), modified: modDates[f], deleteIdentity: fileIDs[f]))
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func mkdirs(_ dir: String) async throws {
        let norm = normalizeDir(dir)
        if files[norm] != nil {
            throw StorageError(.alreadyExists, "同名文件已存在：\(norm)")
        }
        dirs.insert(norm)
        registerParents(of: norm)
    }

    public func rename(_ path: String, newName: String) async throws {
        let norm = normalizeDir(path)
        let dst = joinPath(dirOf(norm), newName)
        if norm == dst { return }
        if files[dst] != nil || dirs.contains(dst) {
            throw StorageError(.alreadyExists, "目标已存在：\(dst)")
        }
        if let data = files.removeValue(forKey: norm) {
            files[dst] = data
            fileIDs[dst] = fileIDs.removeValue(forKey: norm)
            modDates[dst] = Date()
            return
        }
        if dirs.contains(norm) {
            let prefix = norm + "/"
            let subDirs = dirs.filter { $0 == norm || $0.hasPrefix(prefix) }
            for d in subDirs {
                dirs.remove(d)
                let moved = dst + String(d.dropFirst(norm.count))
                dirs.insert(moved)
            }
            let subFiles = files.keys.filter { $0.hasPrefix(prefix) }
            for f in subFiles {
                if let val = files.removeValue(forKey: f) {
                    let moved = dst + String(f.dropFirst(norm.count))
                    files[moved] = val
                    fileIDs[moved] = fileIDs.removeValue(forKey: f)
                }
            }
            return
        }
        throw StorageError(.notFound, "路径不存在：\(norm)")
    }

    public func renameMany(_ dir: String, names: [String: String]) async throws {
        let norm = normalizeDir(dir)
        for (old, new) in names {
            try await rename(joinPath(norm, old), newName: new)
        }
    }

    public func move(srcDir: String, dstDir: String, names: [String]) async throws {
        let sNorm = normalizeDir(srcDir)
        let dNorm = normalizeDir(dstDir)
        try await mkdirs(dNorm)
        for name in names {
            let src = joinPath(sNorm, name)
            let dst = joinPath(dNorm, name)
            if src == dst { continue }
            if files[dst] != nil || dirs.contains(dst) {
                throw StorageError(.alreadyExists, "目标已存在：\(dst)")
            }
            if let data = files.removeValue(forKey: src) {
                files[dst] = data
                fileIDs[dst] = fileIDs.removeValue(forKey: src)
            } else if dirs.contains(src) {
                let prefix = src + "/"
                for d in dirs.filter({ $0 == src || $0.hasPrefix(prefix) }) {
                    dirs.remove(d)
                    dirs.insert(dst + String(d.dropFirst(src.count)))
                }
                for f in files.keys.filter({ $0.hasPrefix(prefix) }) {
                    if let val = files.removeValue(forKey: f) {
                        let moved = dst + String(f.dropFirst(src.count))
                        files[moved] = val
                        fileIDs[moved] = fileIDs.removeValue(forKey: f)
                    }
                }
            } else {
                throw StorageError(.notFound, "源路径不存在：\(src)")
            }
        }
    }

    public func removeScannedFile(_ path: String, identity: String?) async throws {
        let norm = normalizeDir(path)
        guard let identity else { throw StorageError(.other, "缺少文件标识：\(path)") }
        if !dirs.contains(norm) && files[norm] == nil { return }
        guard files[norm] != nil, fileIDs[norm] == identity else { throw StorageError(.other, "文件已变更：\(path)") }
        files.removeValue(forKey: norm)
        fileIDs.removeValue(forKey: norm)
    }

    public func removeDirectoryIfEmpty(_ dir: String, removingSystemFiles: Bool) async throws -> Bool {
        let norm = normalizeDir(dir)
        guard norm != "/", dirs.contains(norm) else { return false }
        guard !dirs.contains(where: { dirOf($0) == norm && $0 != norm }) else { return false }
        let children = files.keys.filter { dirOf($0) == norm }
        guard children.allSatisfy({ removingSystemFiles && ignorableEmptyDirFiles.contains(baseOf($0).lowercased()) }) else {
            return false
        }
        for path in children {
            files.removeValue(forKey: path)
            fileIDs.removeValue(forKey: path)
        }
        dirs.remove(norm)
        return true
    }

    public func remove(dir: String, names: [String]) async throws {
        let norm = normalizeDir(dir)
        for name in names {
            let target = joinPath(norm, name)
            if files.removeValue(forKey: target) != nil {
                fileIDs.removeValue(forKey: target)
                continue
            }
            if dirs.contains(target) {
                let prefix = target + "/"
                dirs = dirs.filter { $0 != target && !$0.hasPrefix(prefix) }
                for k in files.keys.filter({ $0.hasPrefix(prefix) }) {
                    files.removeValue(forKey: k)
                    fileIDs.removeValue(forKey: k)
                }
            }
        }
    }

    public func exists(_ path: String) async throws -> Bool {
        let norm = normalizeDir(path)
        return files[norm] != nil || dirs.contains(norm)
    }

    public func read(_ path: String) async throws -> Data {
        let norm = normalizeDir(path)
        guard let data = files[norm] else {
            throw StorageError(.notFound, "文件不存在：\(norm)")
        }
        return data
    }

    public func write(_ path: String, bytes: Data) async throws {
        let norm = normalizeDir(path)
        if files[norm] != nil || dirs.contains(norm) {
            throw StorageError(.alreadyExists, "目标已存在：\(norm)")
        }
        registerParents(of: norm)
        fileIDs[norm] = UUID().uuidString
        files[norm] = bytes
        modDates[norm] = Date()
    }

    public func readRange(path: String, start: Int64, length: Int) async throws -> Data {
        let data = try await read(path)
        guard start >= 0, length > 0, Int(start) < data.count else { return Data() }
        let s = Int(start)
        let e = min(data.count, s + length)
        return data.subdata(in: s..<e)
    }

    public func ping() async throws {}
    public func close() async {}
}
