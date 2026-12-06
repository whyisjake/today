//
//  ArticleQueryPagingTests.swift
//  TodayTests
//
//  The paged list query moves every filter into the predicate. These tests hold it to the
//  Swift filters it replaced: for every combination of selection, Alt, hide-read,
//  favourites-only and search, the paged fetch must return exactly the rows, in the same
//  order, that `windowDescriptor` + `applyInMemoryFilters` returned — and the background
//  stats must match what `derive` computed from the whole window.
//
//  The fixture covers the cases the predicate forms are known to get wrong if written
//  naively: articles with no feed (SQL NULL semantics), both stored Alt spellings, podcasts
//  (which ignore the date window), descriptions that are nil, and rows outside the window.
//

import XCTest
import SwiftData
@testable import Today

@MainActor
final class ArticleQueryPagingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private let now = Date()

    override func setUpWithError() throws {
        try super.setUpWithError()
        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
        try seed()
    }

    override func tearDownWithError() throws {
        context = nil
        container = nil
        try super.tearDownWithError()
    }

    /// 72 articles an hour apart, so they span three days and some fall outside the
    /// window. Every attribute cycles on a different period, so the combinations mix.
    private func seed() throws {
        let feeds: [Feed?] = [
            Feed(title: "Tech", url: "https://tech.example.com/rss", category: "Tech"),
            Feed(title: "News", url: "https://news.example.com/rss", category: "News"),
            Feed(title: "Alt", url: "https://alt.example.com/rss", category: "Alt"),
            Feed(title: "alt", url: "https://alt2.example.com/rss", category: "alt"),
            nil
        ]
        for case let feed? in feeds { context.insert(feed) }

        for index in 0..<72 {
            let article = Article(
                title: index % 5 == 0 ? "Swift news \(index)" : "Item \(index)",
                link: "https://example.com/\(index)",
                articleDescription: index % 11 == 0 ? nil : (index % 6 == 0 ? "about SWIFT" : "other"),
                publishedDate: now.addingTimeInterval(-Double(index) * 3600 - 60),
                guid: "g\(index)",
                feed: feeds[index % feeds.count],
                audioUrl: index % 7 == 0 ? "https://example.com/\(index).mp3" : nil
            )
            article.isRead = index % 3 == 0
            article.isFavorite = index % 4 == 0
            context.insert(article)
        }
        try context.save()
    }

    private let selections: [ArticleSelection] = [
        .all, .podcasts, .category("Tech"), .category("Alt"), .category("alt")
    ]

    private var todayRange: ArticleQuery.ListRange {
        ArticleQuery.ListRange(
            from: ArticleQuery.cutoff(daysToLoad: 1, now: now),
            through: .distantFuture
        )
    }

    /// What the list showed before: the whole window, filtered in Swift.
    private func reference(
        _ selection: ArticleSelection,
        _ filter: ArticleQuery.ListFilter
    ) throws -> [String] {
        let window = try context.fetch(ArticleQuery.windowDescriptor(
            daysToLoad: 1, selection: ArticleQuery.descriptorSelection(for: selection), now: now
        ))
        return ArticleQuery.applyInMemoryFilters(
            window,
            selection: selection,
            altVisible: filter.altVisible,
            hideRead: filter.hideRead,
            favoritesOnly: filter.favoritesOnly,
            searchText: filter.searchText
        ).map(\.guid)
    }

    private func paged(
        _ selection: ArticleSelection,
        _ filter: ArticleQuery.ListFilter,
        limit: Int = ArticleQuery.defaultFetchLimit
    ) throws -> [String] {
        try context.fetch(ArticleQuery.listDescriptor(
            selection: selection, filter: filter, range: todayRange, limit: limit
        )).map(\.guid)
    }

    private var filters: [ArticleQuery.ListFilter] {
        var result: [ArticleQuery.ListFilter] = []
        for altVisible in [false, true] {
            for hideRead in [false, true] {
                for favoritesOnly in [false, true] {
                    for searchText in ["", "swift"] {
                        result.append(ArticleQuery.ListFilter(
                            altVisible: altVisible,
                            hideRead: hideRead,
                            favoritesOnly: favoritesOnly,
                            searchText: searchText
                        ))
                    }
                }
            }
        }
        return result
    }

    // MARK: - Rows

    func testPagedFetchReturnsExactlyWhatTheSwiftFiltersReturned() throws {
        var nonEmpty = 0
        for selection in selections {
            for filter in filters {
                let expected = try reference(selection, filter)
                XCTAssertEqual(
                    try paged(selection, filter), expected,
                    "selection \(selection), filter \(filter)"
                )
                if !expected.isEmpty { nonEmpty += 1 }
            }
        }
        XCTAssertGreaterThan(nonEmpty, 20, "the fixture should exercise non-empty lists")
    }

    /// Search must not drop a title match whose description is nil — the optional half of
    /// the predicate is the part most likely to translate badly.
    func testSearchMatchesTitlesWhenTheDescriptionIsNil() throws {
        let filter = ArticleQuery.ListFilter(altVisible: false, searchText: "swift")
        let rows = try context.fetch(ArticleQuery.listDescriptor(
            selection: .all, filter: filter, range: .unbounded, limit: 500
        ))
        XCTAssertTrue(rows.contains { $0.articleDescription == nil }, "g55 has a matching title and no description")
    }

    func testAPageIsThePrefixOfTheFullList() throws {
        let filter = ArticleQuery.ListFilter(altVisible: false)
        let full = try paged(.all, filter)
        XCTAssertGreaterThan(full.count, 5)
        XCTAssertEqual(try paged(.all, filter, limit: 5), Array(full.prefix(5)))
    }

    func testSortsMatchTheColumnsSwiftSorts() throws {
        let filter = ArticleQuery.ListFilter(altVisible: false)
        let oldest = try context.fetch(ArticleQuery.listDescriptor(
            selection: .all, filter: filter, range: todayRange, sort: .oldest, limit: 500
        ))
        XCTAssertEqual(oldest.map(\.publishedDate), oldest.map(\.publishedDate).sorted())

        let byTitle = try context.fetch(ArticleQuery.listDescriptor(
            selection: .all, filter: filter, range: todayRange, sort: .title, limit: 500
        ))
        // A String sort descriptor defaults to `.localizedStandard` ("Item 2" before
        // "Item 10"); the column's old Swift sort was a plain localized compare. Either
        // order is a title sort; what matters is that the store did the sorting.
        let titles = byTitle.map(\.title)
        XCTAssertEqual(titles.count, oldest.count)
        let standard = titles.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let plain = titles.sorted { $0.localizedCompare($1) == .orderedAscending }
        XCTAssertTrue(titles == standard || titles == plain, "not sorted by title: \(titles)")
    }

    // MARK: - Stats

    func testBackgroundStatsMatchTheWholeWindowDerivation() async throws {
        for selection in selections {
            for altVisible in [false, true] {
                let window = try context.fetch(ArticleQuery.windowDescriptor(
                    daysToLoad: 1, selection: ArticleQuery.descriptorSelection(for: selection), now: now
                ))
                let derived = ArticleQuery.derive(
                    window: window, selection: selection, altVisible: altVisible,
                    hideRead: false, favoritesOnly: false, searchText: ""
                )
                let stats = await ArticleQuery.listStats(
                    container: container, selection: selection, altVisible: altVisible, range: todayRange
                ).window

                let label = "selection \(selection), alt \(altVisible)"
                XCTAssertEqual(stats.unreadCount, derived.unreadCount, label)
                XCTAssertEqual(stats.favoritesCount, derived.favoritesCount, label)
                XCTAssertEqual(stats.categories, derived.categories, label)
                XCTAssertEqual(stats.hasPodcastArticles, derived.hasPodcastArticles, label)
                XCTAssertEqual(stats.hasVisibleArticle, derived.hasVisibleArticle, label)
            }
        }
    }

    func testStoreTotalsCountTheWholeStore() async throws {
        let totals = await ArticleQuery.listStats(
            container: container, selection: .all, altVisible: false, range: nil
        ).totals
        XCTAssertEqual(totals.unread, (0..<72).filter { $0 % 3 != 0 }.count)
        XCTAssertEqual(totals.favorites, (0..<72).filter { $0 % 4 == 0 }.count)
        XCTAssertTrue(totals.hasArticles)
        XCTAssertTrue(totals.hasFeeds)
    }

    func testNoRangeLeavesTheWindowStatsEmpty() async throws {
        let stats = await ArticleQuery.listStats(
            container: container, selection: .all, altVisible: false, range: nil
        )
        XCTAssertEqual(stats.window, ArticleQuery.WindowStats())
    }
}
