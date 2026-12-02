import Foundation

/// A directory's stable video order and its lazily built inverted index for fuzzy matching.
package final class FollowerTokenIndex<Video: Sendable>: @unchecked Sendable {
    package let videos: [Video]
    private let lock = NSLock()
    private var postings: [String: [Int]]?

    package init(_ videos: [Video]) {
        self.videos = videos
    }

    package func candidates(sharing tokens: Set<String>, indexedBy key: KeyPath<Video, Set<String>>) -> IndexSet {
        let index = lock.withLock {
            if let postings { return postings }
            var index: [String: [Int]] = [:]
            for (i, video) in videos.enumerated() {
                for token in video[keyPath: key] { index[token, default: []].append(i) }
            }
            postings = index
            return index
        }
        var offsets = IndexSet()
        for token in tokens {
            for offset in index[token] ?? [] { offsets.insert(offset) }
        }
        return offsets
    }
}

package func followerYearsConflict(_ lhs: Int?, _ rhs: Int?) -> Bool {
    guard let lhs, let rhs, lhs != rhs else { return false }
    return min(lhs, rhs) + 1 < max(lhs, rhs)
}
