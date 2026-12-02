import Foundation
import TidyreelModels

public struct ScanPreviewSummary: Equatable, Sendable {
    public var dirs: Int = 0
    public var videos: Int = 0
    public var subtitles: Int = 0
    public var others: Int = 0
    public var bytes: Int64 = 0
    public var truncated: Bool = false
    public var topDirCount: Int = 0
    /// Lexicographically first 100 paths for display and organized-status lookup.
    public var topDirs: [String] = []

    public init() {}
}

public enum ScanPreviewService {
    public static func preview(
        backend: any StorageBackend,
        paths: [String],
        maxDepth: Int = 3,
        maxDirs: Int = 200,
        fileSizes: [String: Int64] = [:],
        isCancelled: (@Sendable () -> Bool)? = nil
    ) async -> ScanPreviewSummary {
        actor Collector {
            var summary = ScanPreviewSummary()
            var depthByDir: [String: Int] = [:]
            func schedule(_ path: String, depth: Int, limit: Int) -> Bool {
                guard depthByDir[path] == nil else { return false }
                guard depthByDir.count < limit else {
                    summary.truncated = true
                    return false
                }
                depthByDir[path] = depth
                return true
            }

            var selectedFiles: Set<String> = []
            var unknownSizes: Set<String> = []

            func recordTopDir(_ path: String) {
                summary.topDirCount += 1
                if summary.topDirs.count == 100 {
                    guard let last = summary.topDirs.last, path < last else { return }
                    summary.topDirs.removeLast()
                }
                let index = summary.topDirs.firstIndex { path < $0 } ?? summary.topDirs.endIndex
                summary.topDirs.insert(path, at: index)
            }

            func prepare(paths: [String], sizes: [String: Int64], maxDirs: Int, stop: (@Sendable () -> Bool)?) -> [String] {
                var roots: [String] = []
                for path in paths {
                    if Task.isCancelled || stop?() == true { break }
                    let name = baseOf(path)
                    let ext = extOf(name).lowercased()
                    if sizes[path] != nil || videoExtensions.contains(ext) || subtitleExtensions.contains(ext) {
                        if selectedFiles.insert(path).inserted {
                            countFile(name: name, size: sizes[path] ?? 0)
                            if sizes[path] == nil { unknownSizes.insert(path) }
                        }
                    } else if schedule(path, depth: 0, limit: maxDirs) {
                        roots.append(path)
                    }
                }
                return roots
            }

            func countFile(name: String, size: Int64) {
                let ext = extOf(name).lowercased()
                if videoExtensions.contains(ext) {
                    summary.videos += 1
                } else if subtitleExtensions.contains(ext) {
                    summary.subtitles += 1
                } else {
                    summary.others += 1
                }
                summary.bytes += size
            }

            func nextBatch(dir: String, entries: [RemoteEntry], maxDepth: Int, maxDirs: Int) -> [String] {
                let d = depthByDir[dir] ?? 0
                var subs: [String] = []
                for e in entries {
                    if e.isDir {
                        summary.dirs += 1
                        if d == 0 { recordTopDir(e.path) }
                        if d + 1 < maxDepth {
                            if schedule(e.path, depth: d + 1, limit: maxDirs) { subs.append(e.path) }
                        } else {
                            summary.truncated = true
                        }
                    } else if selectedFiles.contains(e.path) {
                        if unknownSizes.remove(e.path) != nil { summary.bytes += e.size }
                    } else {
                        countFile(name: e.name, size: e.size)
                    }
                }
                return subs
            }

            func finalize() -> ScanPreviewSummary {
                summary
            }
        }

        let collector = Collector()
        let initialDirs = await collector.prepare(paths: paths, sizes: fileSizes, maxDirs: maxDirs, stop: isCancelled)
        if !initialDirs.isEmpty {
            try? await walkDirs(roots: initialDirs, parallel: 4, stop: isCancelled) { dir in
                guard let entries = try? await backend.list(dir, refresh: false) else { return [] }
                return await collector.nextBatch(dir: dir, entries: entries, maxDepth: maxDepth, maxDirs: maxDirs)
            }
        }
        return await collector.finalize()
    }

    public static func warnings(
        paths: [String],
        preview r: ScanPreviewSummary,
        organizedCount: Int = 0,
        l10n: AppL10n = .zh
    ) -> [String] {
        var out: [String] = []
        if paths.contains(where: { $0.split(separator: "/").count <= 1 }) {
            out.append(l10n.tr(
                "选中的是根目录或一级目录，里面可能混着很多不相关的内容",
                "Root or top-level folder selected; it may contain unrelated files"
            ))
        }
        if r.videos >= 300 {
            out.append(l10n.tr(
                "视频\(r.truncated ? "至少" : "")有 \(r.videos) 个，识别和确认会比较久",
                "\(r.truncated ? "At least " : "")\(r.videos) videos found; matching and review may take a while"
            ))
        }
        if r.topDirCount > 30 {
            out.append(l10n.tr(
                "包含 \(r.topDirCount) 个文件夹，可能是很多部作品",
                "Contains \(r.topDirCount) folders, which may span many titles"
            ))
        }
        if organizedCount > 0 {
            out.append(l10n.tr(
                "其中 \(organizedCount) 个文件夹已经整理过",
                "\(l10n.plural(organizedCount, "folder")) already organized"
            ))
        }
        if r.videos == 0 && !r.truncated {
            out.append(l10n.tr("没有找到视频文件", "No video files found"))
        }
        return out
    }
}
