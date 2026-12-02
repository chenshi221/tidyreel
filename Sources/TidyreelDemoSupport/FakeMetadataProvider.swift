import Foundation
import TidyreelModels

public struct FakeMetadataProvider: MetadataProvider, ExternalIdLookup, Sendable {
    public var showsById: [Int: ShowDetail]
    public var moviesById: [Int: MovieDetail]
    public var seasonsByShow: [Int: [Int: [Episode]]]
    public var groupsByShow: [Int: [EpisodeGroup]]

    public init(
        showsById: [Int: ShowDetail] = [:],
        moviesById: [Int: MovieDetail] = [:],
        seasonsByShow: [Int: [Int: [Episode]]] = [:],
        groupsByShow: [Int: [EpisodeGroup]] = [:]
    ) {
        self.showsById = showsById
        self.moviesById = moviesById
        self.seasonsByShow = seasonsByShow
        self.groupsByShow = groupsByShow
    }

    public static func demo() -> FakeMetadataProvider {
        let doro = Candidate(
            tmdbId: 95479,
            kind: .episode,
            title: "异兽魔都",
            englishTitle: "Dorohedoro",
            originalTitle: "ドロヘドロ",
            year: 2020,
            originCountry: "JP",
            voteAverage: 8.2,
            overview: "在魔法师横行的洞穴里寻找记忆的蜥蜴头男子开曼。"
        )
        let inception = Candidate(
            tmdbId: 27205,
            kind: .movie,
            title: "盗梦空间",
            englishTitle: "Inception",
            originalTitle: "Inception",
            year: 2010,
            originCountry: "US",
            voteAverage: 8.4,
            overview: "潜入梦境深处植入想法的盗梦团队。"
        )
        let friends = Candidate(
            tmdbId: 1668,
            kind: .episode,
            title: "老友记",
            englishTitle: "Friends",
            originalTitle: "Friends",
            year: 1994,
            originCountry: "US",
            voteAverage: 8.6
        )
        return FakeMetadataProvider(
            showsById: [
                95479: ShowDetail(info: doro, seasons: [SeasonInfo(number: 1, episodeCount: 12, name: "第 1 季")]),
                1668: ShowDetail(info: friends, seasons: [
                    SeasonInfo(number: 1, episodeCount: 24, name: "第 1 季"),
                    SeasonInfo(number: 2, episodeCount: 24, name: "第 2 季"),
                ]),
            ],
            moviesById: [
                27205: MovieDetail(info: inception),
            ],
            seasonsByShow: [
                95479: [1: (1...12).map { Episode(season: 1, number: $0, title: "第\($0)话") }],
                1668: [2: (1...24).map { Episode(season: 2, number: $0, title: "Episode \($0)") }],
            ]
        )
    }

    public func search(_ query: String, kind: MediaKind?, year: Int?) async throws -> [Candidate] {
        let nq = normTitle(query)
        var all: [Candidate] = []
        if kind == nil || kind == .episode || kind == .special {
            all.append(contentsOf: showsById.values.map(\.info))
        }
        if kind == nil || kind == .movie {
            all.append(contentsOf: moviesById.values.map(\.info))
        }
        return all.filter { c in
            let names = [c.title, c.englishTitle, c.originalTitle].compactMap { $0 } + c.aliases
            return names.contains { titleSimilarity($0, nq) >= 0.4 || normTitle($0).contains(nq) || nq.contains(normTitle($0)) }
        }
    }

    public func show(_ tmdbId: Int) async throws -> ShowDetail {
        guard let s = showsById[tmdbId] else {
            throw TmdbError(statusCode: 404, message: "Show \(tmdbId) not found")
        }
        return s
    }

    public func season(_ tmdbId: Int, season: Int) async throws -> [Episode] {
        seasonsByShow[tmdbId]?[season] ?? []
    }

    public func episodeGroups(_ tmdbId: Int) async throws -> [EpisodeGroup] {
        groupsByShow[tmdbId] ?? []
    }

    public func movie(_ tmdbId: Int) async throws -> MovieDetail {
        guard let m = moviesById[tmdbId] else {
            throw TmdbError(statusCode: 404, message: "Movie \(tmdbId) not found")
        }
        return m
    }

    public func findByExternalId(source: String, id: String, kind: MediaKind?) async throws -> Candidate? {
        if source.lowercased() == "tmdb", let num = Int(id) {
            if let m = moviesById[num]?.info, kind == nil || kind == .movie { return m }
            if let s = showsById[num]?.info, kind == nil || kind == .episode || kind == .special { return s }
        }
        return nil
    }
}
