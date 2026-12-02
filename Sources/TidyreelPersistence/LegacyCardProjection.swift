import Foundation
import TidyreelModels

/// The legacy JSON must be inflated and indexed, but group files, seasons, credits and
/// per-file decision overrides are never materialized as Swift objects.
enum LegacyCardProjection {
    private enum Key: String, CodingKey {
        case connection, groups, unassigned, id, anchorTitle, rootDir, match, path, name
        case tmdbId, title, kind, year, posterPath
    }

    private struct Match: Decodable {
        let candidate: Candidate?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            guard let id = try? fields.decode(Int.self, forKey: .tmdbId),
                  let title = try? fields.decode(String.self, forKey: .title) else {
                candidate = nil
                return
            }
            let kind = try? fields.decode(String.self, forKey: .kind)
            candidate = Candidate(
                tmdbId: id, kind: kind.flatMap(MediaKind.init(rawValue:)) ?? .unknown,
                title: title, year: try? fields.decode(Int.self, forKey: .year),
                posterPath: try? fields.decode(String.self, forKey: .posterPath)
            )
        }
    }

    private struct Decision: Decodable {
        let match: Candidate?

        init(from decoder: Decoder) throws {
            let fields = try? decoder.container(keyedBy: Key.self)
            match = try? fields?.decode(Match.self, forKey: .match).candidate
        }
    }

    private struct Scan: Decodable {
        var groups: [(String, Candidate?)] = []
        var unassignedCount = 0

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            _ = try fields.decode(String.self, forKey: .connection)
            if var groupsJSON = try? fields.nestedUnkeyedContainer(forKey: .groups) {
                while !groupsJSON.isAtEnd {
                    let item = try groupsJSON.superDecoder()
                    guard let group = try? item.container(keyedBy: Key.self),
                          let id = try? group.decode(String.self, forKey: .id),
                          (try? group.decode(String.self, forKey: .anchorTitle)) != nil,
                          (try? group.decode(String.self, forKey: .rootDir)) != nil else { continue }
                    groups.append((id, try? group.decode(Match.self, forKey: .match).candidate))
                }
            }
            if var files = try? fields.nestedUnkeyedContainer(forKey: .unassigned) {
                while !files.isAtEnd {
                    let item = try files.superDecoder()
                    if let file = try? item.container(keyedBy: Key.self),
                       (try? file.decode(String.self, forKey: .path)) != nil,
                       (try? file.decode(String.self, forKey: .name)) != nil {
                        unassignedCount += 1
                    }
                }
            }
        }
    }

    static func read(scan: Data, decisions: Data?) -> TaskCardMeta? {
        let decoder = JSONDecoder()
        guard let scan = try? decoder.decode(Scan.self, from: scan) else { return nil }
        let overrides = decisions.flatMap { try? decoder.decode([String: Decision].self, from: $0) } ?? [:]
        var seen = Set<Int>()
        let works = scan.groups.compactMap { id, fallback -> Candidate? in
            guard let match = overrides[id]?.match ?? fallback, seen.insert(match.tmdbId).inserted else { return nil }
            return match
        }
        return TaskCardMeta(works: works, unassignedCount: scan.unassignedCount)
    }
}
