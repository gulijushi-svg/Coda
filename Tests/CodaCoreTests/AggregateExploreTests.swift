import Foundation
import Testing
@testable import CodaCore

@MainActor @Suite struct AggregateExploreTests {
    private func playlist(_ id: Int) throws -> PlaylistSummary {
        try JSONDecoder().decode(PlaylistSummary.self, from: Data(#"{"id":\#(id),"name":"歌单"}"#.utf8))
    }

    private let category = ExploreCategory(title: "测试", sources: [
        .init(provider: .netease, feed: .netease("华语")),
        .init(provider: .qq, feed: .qq(1)),
        .init(provider: .kugou, feed: .kugou(.newest)),
    ])

    @Test func platformsShareOneShelfPerKind() throws {
        let all = ExploreCategory.all(of: MusicProvider.allCases, qqCategories: [
            .init(id: 1, name: "国语"), .init(id: 3317, name: "官方歌单"), .init(id: 64, name: "KTV热歌"),
        ])
        func providers(_ title: String) -> [MusicProvider]? { all.first { $0.title == title }?.sources.map(\.provider) }
        #expect(Set(all.map(\.title)).count == all.count)
        #expect(all.first?.title == "推荐歌单")
        #expect(providers("推荐歌单") == MusicProvider.allCases.filter { $0.supports(.recommendedPlaylists) })
        #expect(providers("热门歌单") == [.netease, .kugou])
        #expect(providers("华语") == [.netease, .qq])
        #expect(providers("官方") == [.netease, .qq])
        #expect(providers("说唱") == [.netease, .bodian])
        #expect(providers("KTV热歌") == [.qq])
        #expect(providers("国语") == nil)
        #expect(ExploreCategory.all(of: []).isEmpty)
    }

    @Test func platformsTakeTurnsAndLaterPagesKeepEarlierCards() async throws {
        let pages: [MusicProvider: [[PlaylistSummary]]] = [
            .netease: [[try playlist(1), try playlist(2)], [try playlist(2), try playlist(3)]],
            .qq: [[try playlist(-1)], [try playlist(-2)]],
            .kugou: [[try playlist(-11)]],
        ]
        let model = ExploreCategoryModel { source, cursor in
            let own = pages[source.provider]!
            var next = cursor
            next.offset += 1
            return .init(playlists: own[cursor.offset], next: next.offset < own.count ? next : nil)
        }
        await model.refresh(category)
        #expect(model.items.map(\.id) == [1, -1, -11, 2])
        #expect(model.items.map(\.provider) == [.netease, .qq, .kugou, .netease])
        #expect(model.hasMore)
        await model.loadMore()
        #expect(model.items.map(\.id) == [1, -1, -11, 2, -2, 3])
        #expect(!model.hasMore)
        #expect(model.errorMessage == nil)
    }

    @Test func aFailedPlatformWaitsForTheOthersAndCanBeRetried() async throws {
        struct Offline: Error {}
        var offline = true
        let lists: [MusicProvider: [PlaylistSummary]] = [.netease: [try playlist(1)], .qq: [try playlist(-1)], .kugou: []]
        let model = ExploreCategoryModel { source, cursor in
            if source.provider == .qq, offline { throw Offline() }
            let more = source.provider == .netease && cursor.offset == 0
            return .init(playlists: lists[source.provider]!, next: more ? .init(offset: 1) : nil)
        }
        await model.refresh(category)
        #expect(model.items.map(\.id) == [1])
        #expect(model.hasMore)
        #expect(model.errorMessage == nil)
        await model.loadMore()
        #expect(!model.hasMore)
        #expect(model.errorMessage != nil)
        offline = false
        await model.loadMore()
        #expect(model.items.map(\.id) == [1, -1])
        #expect(model.errorMessage == nil)
        // Leaving a platform removes its playlists at once.
        offline = true
        await model.refresh(.init(title: "测试", sources: [category.sources[1]]), force: true)
        #expect(model.items.isEmpty)
        #expect(model.errorMessage != nil)
    }
}
