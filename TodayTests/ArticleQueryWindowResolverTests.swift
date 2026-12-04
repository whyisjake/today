//
//  ArticleQueryWindowResolverTests.swift
//  TodayTests
//
//  The window resolver decides what a list shows when its normal window is empty: the
//  most recent day that has visible articles ("Latest from <date>"), or the empty state
//  when nothing visible exists at all. These tests pin each outcome, plus the bounded
//  descriptors the fallback list and the "New articles" probe are built from.
//
//  Each test builds its own small store rather than sharing the ArticleQueryTests
//  fixture: that fixture has an article an hour old in every category, which is exactly
//  the condition the fallback exists to handle the absence of.
//
//  A fixed `now` and a UTC calendar keep day boundaries independent of the machine's
//  time zone. `now` is 07:33 UTC, so "an hour ago" is the same UTC day.
//

import XCTest
import SwiftData
@testable import Today

final class ArticleQueryWindowResolverTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!

    private let now = Date(timeIntervalSince1970: 1_760_000_000) // 2025-10-09T07:33:20Z
    private let day: TimeInterval = 86_400

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private var startOfToday: Date { utc.startOfDay(for: now) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: [config])
        context = ModelContext(container)
    }

    override func tearDownWithError() throws {
        context = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixture helpers

    private var feedCount = 0

    private func addFeed(_ category: String) -> Feed {
        feedCount += 1
        let feed = Feed(
            title: "Feed \(category) \(feedCount)",
            url: "https://example.com/\(feedCount)/feed.xml",
            category: category
        )
        context.insert(feed)
        return feed
    }

    @discardableResult
    private func addArticle(_ guid: String, at date: Date, feed: Feed? = nil, audio: Bool = false) -> Article {
        let article = Article(
            title: guid,
            link: "https://example.com/a/\(guid)",
            publishedDate: date,
            guid: guid,
            feed: feed
        )
        if audio { article.audioUrl = "https://example.com/a/\(guid).mp3" }
        context.insert(article)
        return article
    }

    private func resolve(
        selection: ArticleSelection = .all,
        altVisible: Bool = false,
        windowStart: Date? = nil,
        before: Date? = nil
    ) throws -> ArticleQuery.WindowResolution {
        try context.save()
        return ArticleQuery.resolveWindow(
            in: context,
            selection: selection,
            altVisible: altVisible,
            windowStart: windowStart ?? startOfToday,
            now: now,
            before: before,
            calendar: utc
        )
    }

    private func fallback(_ date: Date) -> ArticleQuery.WindowResolution {
        .fallback(anchor: date, dayStart: utc.startOfDay(for: date))
    }

    // MARK: - Resolver outcomes

    func testEmptyStoreResolvesToEmpty() throws {
        XCTAssertEqual(try resolve(), .empty)
    }

    func testArticleFromThisMorningResolvesToToday() throws {
        addArticle("morning", at: now.addingTimeInterval(-3600), feed: addFeed("News"))
        XCTAssertEqual(try resolve(), .today)
    }

    func testNewestArticleThreeDaysOldResolvesToThatDayAsFallback() throws {
        let news = addFeed("News")
        let newest = now.addingTimeInterval(-3 * day)
        addArticle("three-days", at: newest, feed: news)
        addArticle("five-days", at: now.addingTimeInterval(-5 * day), feed: news)

        XCTAssertEqual(try resolve(), fallback(newest))
    }

    /// "Inside the normal window" is the caller's window, not the calendar day: the
    /// sidebar's is a rolling seven days, TodayView's starts a day before today.
    func testArticleInsideTheCallersWindowResolvesToTodayEvenIfNotFromToday() throws {
        addArticle("two-days", at: now.addingTimeInterval(-2 * day), feed: addFeed("News"))

        XCTAssertEqual(try resolve(windowStart: now.addingTimeInterval(-7 * day)), .today)
        XCTAssertEqual(
            try resolve(windowStart: startOfToday),
            fallback(now.addingTimeInterval(-2 * day))
        )
    }

    func testArticleExactlyAtTheWindowStartCountsAsInsideIt() throws {
        addArticle("boundary", at: startOfToday, feed: addFeed("News"))
        XCTAssertEqual(try resolve(), .today)
    }

    // MARK: - Future-dated articles (R3)

    func testFutureDatedArticleIsIgnored() throws {
        let news = addFeed("News")
        addArticle("from-2031", at: Date(timeIntervalSince1970: 1_925_000_000), feed: news)
        let fourDays = now.addingTimeInterval(-4 * day)
        addArticle("four-days", at: fourDays, feed: news)

        XCTAssertEqual(try resolve(), fallback(fourDays))
    }

    func testOnlyFutureDatedArticlesResolveToEmpty() throws {
        addArticle("tomorrow", at: now.addingTimeInterval(day), feed: addFeed("News"))
        XCTAssertEqual(try resolve(), .empty)
    }

    func testArticleDatedExactlyNowIsNotTreatedAsFuture() throws {
        addArticle("right-now", at: now, feed: addFeed("News"))
        XCTAssertEqual(try resolve(), .today)
    }

    // MARK: - Alt visibility

    func testAltArticlesAreSkippedWhenAltIsHiddenForBothStoredSpellings() throws {
        addArticle("alt-upper", at: now.addingTimeInterval(-3600), feed: addFeed("Alt"))
        addArticle("alt-lower", at: now.addingTimeInterval(-7200), feed: addFeed("alt"))
        let visible = now.addingTimeInterval(-3 * day)
        addArticle("news", at: visible, feed: addFeed("News"))

        XCTAssertEqual(try resolve(altVisible: false), fallback(visible))
    }

    func testOnlyAltArticlesResolveToEmptyWhenAltIsHidden() throws {
        addArticle("alt", at: now.addingTimeInterval(-3600), feed: addFeed("Alt"))
        XCTAssertEqual(try resolve(altVisible: false), .empty)
    }

    func testAltShownResolvesAgainstAltArticlesOnly() throws {
        addArticle("news", at: now.addingTimeInterval(-3600), feed: addFeed("News"))
        addArticle("orphan", at: now.addingTimeInterval(-3600))
        let altDate = now.addingTimeInterval(-2 * day)
        addArticle("alt-lower", at: altDate, feed: addFeed("alt"))
        addArticle("alt-upper", at: now.addingTimeInterval(-4 * day), feed: addFeed("Alt"))

        XCTAssertEqual(try resolve(altVisible: true), fallback(altDate))
    }

    /// A thousand hidden rows on top must not hide the visible one beneath them: the
    /// exclusion is in the predicate, so `fetchLimit` 1 lands on a visible row.
    func testVisibleArticleBeneathAThousandHiddenAltArticlesIsFound() throws {
        let alt = addFeed("Alt")
        for index in 0..<1000 {
            addArticle("alt-\(index)", at: now.addingTimeInterval(-Double(index + 1)), feed: alt)
        }
        let visible = now.addingTimeInterval(-3 * day)
        addArticle("news", at: visible, feed: addFeed("News"))

        XCTAssertEqual(try resolve(altVisible: false), fallback(visible))
    }

    /// The predicate names the two stored spellings. Any other casing gets past it and
    /// is caught by the Swift check, which must then look further rather than give up.
    func testAltSpellingThePredicateDoesNotNameIsStillHidden() throws {
        addArticle("shouty", at: now.addingTimeInterval(-3600), feed: addFeed("ALT"))
        let visible = now.addingTimeInterval(-3 * day)
        addArticle("news", at: visible, feed: addFeed("News"))

        XCTAssertEqual(try resolve(altVisible: false), fallback(visible))
    }

    // MARK: - Feed-less articles

    func testFeedLessArticleIsVisibleUnderAllWhenAltIsHidden() throws {
        addArticle("news", at: now.addingTimeInterval(-5 * day), feed: addFeed("News"))
        let orphanDate = now.addingTimeInterval(-2 * day)
        addArticle("orphan", at: orphanDate)

        XCTAssertEqual(try resolve(), fallback(orphanDate))
    }

    func testFeedLessArticleIsNotVisibleWhenAltIsShown() throws {
        addArticle("orphan", at: now.addingTimeInterval(-3600))
        XCTAssertEqual(try resolve(altVisible: true), .empty)
    }

    // MARK: - Category selection

    func testCategorySelectionResolvesAgainstThatCategoryOnly() throws {
        addArticle("news-today", at: now.addingTimeInterval(-3600), feed: addFeed("News"))
        addArticle("orphan-today", at: now.addingTimeInterval(-3600))
        let sixDays = now.addingTimeInterval(-6 * day)
        addArticle("tech-old", at: sixDays, feed: addFeed("Technology"))

        XCTAssertEqual(try resolve(selection: .category("Technology")), fallback(sixDays))
        XCTAssertEqual(try resolve(selection: .category("News")), .today)
    }

    func testUnknownCategoryResolvesToEmpty() throws {
        addArticle("news", at: now.addingTimeInterval(-3600), feed: addFeed("News"))
        XCTAssertEqual(try resolve(selection: .category("NoSuchCategory")), .empty)
    }

    /// Category match is exact, as in `windowDescriptor`, not case-folded.
    func testCategoryMatchIsCaseSensitiveLikeTheWindowDescriptor() throws {
        addArticle("news", at: now.addingTimeInterval(-3600), feed: addFeed("News"))
        XCTAssertEqual(try resolve(selection: .category("news")), .empty)
    }

    func testAltCategorySelectionFollowsAltVisibility() throws {
        addArticle("alt", at: now.addingTimeInterval(-3600), feed: addFeed("Alt"))

        XCTAssertEqual(try resolve(selection: .category("Alt"), altVisible: false), .empty)
        XCTAssertEqual(try resolve(selection: .category("Alt"), altVisible: true), .today)
        XCTAssertEqual(try resolve(selection: .category("News"), altVisible: true), .empty)
    }

    func testPodcastSelectionResolvesAgainstPodcastArticlesOnly() throws {
        let news = addFeed("News")
        addArticle("text", at: now.addingTimeInterval(-3600), feed: news)
        let episode = now.addingTimeInterval(-9 * day)
        addArticle("episode", at: episode, feed: news, audio: true)
        addArticle("alt-episode", at: now.addingTimeInterval(-3600), feed: addFeed("Alt"), audio: true)

        XCTAssertEqual(try resolve(selection: .podcasts), fallback(episode))
    }

    // MARK: - Load Previous (R5)

    func testUpperBoundAtStartOfAnchorDayFindsThePreviousDayWithArticles() throws {
        let news = addFeed("News")
        let anchor = now.addingTimeInterval(-3 * day)
        addArticle("anchor", at: anchor, feed: news)
        addArticle("anchor-earlier", at: anchor.addingTimeInterval(-3600), feed: news)
        // Days 4 to 7 back are empty and must be skipped.
        let previous = now.addingTimeInterval(-8 * day)
        addArticle("previous", at: previous, feed: news)
        addArticle("older", at: now.addingTimeInterval(-10 * day), feed: news)

        let anchorDayStart = utc.startOfDay(for: anchor)
        XCTAssertEqual(try resolve(before: anchorDayStart), fallback(previous))
    }

    /// The bound is exclusive: midnight belongs to the anchor day, which is already shown.
    func testArticleExactlyAtTheUpperBoundIsNotReturned() throws {
        let news = addFeed("News")
        let anchorDayStart = utc.startOfDay(for: now.addingTimeInterval(-3 * day))
        addArticle("midnight", at: anchorDayStart, feed: news)
        let previous = anchorDayStart.addingTimeInterval(-1)
        addArticle("last-second", at: previous, feed: news)

        XCTAssertEqual(try resolve(before: anchorDayStart), fallback(previous))
    }

    func testNothingBeforeTheUpperBoundResolvesToEmpty() throws {
        let anchor = now.addingTimeInterval(-3 * day)
        addArticle("anchor", at: anchor, feed: addFeed("News"))
        XCTAssertEqual(try resolve(before: utc.startOfDay(for: anchor)), .empty)
    }

    /// Stepping back never reports Today, however generous the caller's window is.
    func testUpperBoundNeverResolvesToToday() throws {
        let news = addFeed("News")
        addArticle("today", at: now.addingTimeInterval(-3600), feed: news)
        let yesterday = now.addingTimeInterval(-day)
        addArticle("yesterday", at: yesterday, feed: news)

        XCTAssertEqual(
            try resolve(windowStart: now.addingTimeInterval(-7 * day), before: startOfToday),
            fallback(yesterday)
        )
    }

    func testUpperBoundRespectsAltVisibilityAndCategory() throws {
        let anchorDayStart = utc.startOfDay(for: now.addingTimeInterval(-2 * day))
        addArticle("alt", at: anchorDayStart.addingTimeInterval(-3600), feed: addFeed("alt"))
        addArticle("news", at: anchorDayStart.addingTimeInterval(-day), feed: addFeed("News"))
        let tech = anchorDayStart.addingTimeInterval(-3 * day)
        addArticle("tech", at: tech, feed: addFeed("Technology"))

        XCTAssertEqual(
            try resolve(before: anchorDayStart),
            fallback(anchorDayStart.addingTimeInterval(-day))
        )
        XCTAssertEqual(
            try resolve(selection: .category("Technology"), before: anchorDayStart),
            fallback(tech)
        )
    }

    // MARK: - Resolver descriptor shape

    func testNewestVisibleDescriptorIsASingleRowFetchWithFeedPrefetch() {
        for altVisible in [false, true] {
            for selection in [ArticleSelection.all, .podcasts, .category("News")] {
                let descriptor = ArticleQuery.newestVisibleDescriptor(
                    selection: selection, altVisible: altVisible, through: now
                )
                XCTAssertEqual(descriptor.fetchLimit, 1)
                XCTAssertNotNil(descriptor.predicate)
                XCTAssertEqual(descriptor.relationshipKeyPathsForPrefetching, [\Article.feed])
                XCTAssertEqual(descriptor.sortBy.count, 1)
                XCTAssertEqual(descriptor.sortBy.first?.order, .reverse)
            }
        }
    }

    // MARK: - Bounded window descriptor (KTD6)

    /// Seeds one visible anchor day with rows on either side of it.
    private func seedAnchorDay() throws -> (lower: Date, upper: Date) {
        let news = addFeed("News")
        let tech = addFeed("Technology")
        let anchor = now.addingTimeInterval(-3 * day)          // 07:33 UTC, three days back
        let lower = utc.startOfDay(for: anchor)

        addArticle("anchor", at: anchor, feed: news)
        addArticle("anchor-tech", at: anchor.addingTimeInterval(-600), feed: tech)
        addArticle("anchor-orphan", at: anchor.addingTimeInterval(-1200))
        addArticle("anchor-alt", at: anchor.addingTimeInterval(-1800), feed: addFeed("Alt"))
        addArticle("day-start", at: lower, feed: news)
        addArticle("before-day", at: lower.addingTimeInterval(-1), feed: news)
        addArticle("week-old", at: now.addingTimeInterval(-7 * day), feed: tech)
        try context.save()
        return (lower, anchor)
    }

    func testBoundedWindowReturnsOnlyRowsBetweenTheBoundsInclusiveNewestFirst() throws {
        let bounds = try seedAnchorDay()
        // Dated after the anchor: the same day, later, and today.
        addArticle("later-same-day", at: bounds.upper.addingTimeInterval(1), feed: addFeed("News"))
        addArticle("today", at: now.addingTimeInterval(-60), feed: addFeed("News"))
        try context.save()

        let rows = try context.fetch(ArticleQuery.boundedWindowDescriptor(
            from: bounds.lower, through: bounds.upper, selection: .all
        ))

        XCTAssertEqual(
            rows.map(\.guid),
            ["anchor", "anchor-tech", "anchor-orphan", "anchor-alt", "day-start"],
            "both bounds are inclusive, alt is left to the Swift filters, order is newest first"
        )
    }

    func testBoundedWindowDescriptorIsBoundedAndPrefetchesFeed() throws {
        let bounds = try seedAnchorDay()

        for selection in [ArticleSelection.all, .podcasts, .category("News")] {
            let descriptor = ArticleQuery.boundedWindowDescriptor(
                from: bounds.lower, through: bounds.upper, selection: selection
            )
            XCTAssertEqual(descriptor.fetchLimit, ArticleQuery.defaultFetchLimit)
            XCTAssertNotNil(descriptor.predicate)
            XCTAssertEqual(descriptor.relationshipKeyPathsForPrefetching, [\Article.feed])
        }

        let limited = try context.fetch(ArticleQuery.boundedWindowDescriptor(
            from: bounds.lower, through: bounds.upper, selection: .all, limit: 2
        ))
        XCTAssertEqual(limited.map(\.guid), ["anchor", "anchor-tech"])
    }

    /// Category handling must be the existing `windowDescriptor`'s: exact match in the
    /// predicate for `.category`, date only for `.all`, the date window ignored for
    /// `.podcasts`. With bounds chosen to equal a `windowDescriptor` window, the two
    /// descriptors must return the same rows for every selection.
    func testBoundedWindowMatchesWindowDescriptorForEverySelection() throws {
        let news = addFeed("News")
        let tech = addFeed("Technology")
        let alt = addFeed("alt")
        for offset in 0..<6 {
            let date = now.addingTimeInterval(-Double(offset) * day - 3600)
            addArticle("news-\(offset)", at: date, feed: news, audio: offset % 2 == 0)
            addArticle("tech-\(offset)", at: date.addingTimeInterval(-60), feed: tech)
            addArticle("alt-\(offset)", at: date.addingTimeInterval(-120), feed: alt, audio: offset == 5)
            addArticle("orphan-\(offset)", at: date.addingTimeInterval(-180))
        }
        try context.save()

        let lower = ArticleQuery.cutoff(daysToLoad: 2, now: now, calendar: utc)
        let selections: [ArticleSelection] = [
            .all, .podcasts, .category("News"), .category("Technology"),
            .category("alt"), .category("news"), .category("NoSuchCategory"),
        ]
        for selection in selections {
            let expected = try context.fetch(ArticleQuery.windowDescriptor(
                daysToLoad: 2, selection: selection, now: now, calendar: utc
            ))
            let actual = try context.fetch(ArticleQuery.boundedWindowDescriptor(
                from: lower, through: now, selection: selection
            ))
            XCTAssertEqual(actual.map(\.guid), expected.map(\.guid), "selection \(selection)")
        }

        // And the category predicate really narrows, rather than both sides being empty.
        let newsOnly = try context.fetch(ArticleQuery.boundedWindowDescriptor(
            from: lower, through: now, selection: .category("News")
        ))
        XCTAssertEqual(newsOnly.map(\.guid), ["news-0", "news-1", "news-2"])
    }

    // MARK: - Newer-articles probe (KTD6)

    private func probe(
        after: Date,
        selection: ArticleSelection = .all,
        altVisible: Bool = false
    ) throws -> [String] {
        try context.save()
        return try context.fetch(ArticleQuery.newerArticlesProbeDescriptor(
            after: after, selection: selection, altVisible: altVisible, now: now
        )).map(\.guid)
    }

    private func boundedWindow(_ bounds: (lower: Date, upper: Date)) throws -> [String] {
        try context.save()
        return try context.fetch(ArticleQuery.boundedWindowDescriptor(
            from: bounds.lower, through: bounds.upper, selection: .all
        )).map(\.guid)
    }

    func testProbeIsEmptyWhileNothingIsNewerThanTheAnchor() throws {
        let bounds = try seedAnchorDay()
        XCTAssertEqual(try probe(after: bounds.upper), [])
    }

    func testArticleDatedAfterTheUpperBoundStaysOutOfTheWindowAndAppearsInTheProbe() throws {
        let bounds = try seedAnchorDay()
        let before = try boundedWindow(bounds)

        addArticle("synced", at: now.addingTimeInterval(-600), feed: addFeed("News"))

        XCTAssertEqual(try boundedWindow(bounds), before, "the fallback list must hold still")
        XCTAssertEqual(try probe(after: bounds.upper), ["synced"])
    }

    /// Accepted behaviour (KTD6): a late arrival dated inside the anchor day, at or
    /// before the anchor, joins the list live and does not raise "New articles".
    func testArticleDatedInsideTheBoundsJoinsTheWindowAndStaysOutOfTheProbe() throws {
        let bounds = try seedAnchorDay()

        addArticle("late-arrival", at: bounds.upper.addingTimeInterval(-300), feed: addFeed("News"))

        XCTAssertEqual(
            try boundedWindow(bounds),
            ["anchor", "late-arrival", "anchor-tech", "anchor-orphan", "anchor-alt", "day-start"]
        )
        XCTAssertEqual(try probe(after: bounds.upper), [])
    }

    func testProbeIgnoresFutureDatedArticles() throws {
        let bounds = try seedAnchorDay()
        addArticle("from-2031", at: Date(timeIntervalSince1970: 1_925_000_000), feed: addFeed("News"))
        XCTAssertEqual(try probe(after: bounds.upper), [])
    }

    func testProbeCannotBeFilledByHiddenRows() throws {
        let bounds = try seedAnchorDay()
        let newer = now.addingTimeInterval(-600)
        addArticle("alt-upper", at: newer, feed: addFeed("Alt"))
        addArticle("alt-lower", at: newer, feed: addFeed("alt"))

        XCTAssertEqual(try probe(after: bounds.upper, altVisible: false), [])
        XCTAssertEqual(try probe(after: bounds.upper, altVisible: true).count, 1)
    }

    func testProbeAdmitsFeedLessArticlesWhenAltIsHiddenOnly() throws {
        let bounds = try seedAnchorDay()
        addArticle("orphan-new", at: now.addingTimeInterval(-600))

        XCTAssertEqual(try probe(after: bounds.upper, altVisible: false), ["orphan-new"])
        XCTAssertEqual(try probe(after: bounds.upper, altVisible: true), [])
    }

    func testProbeFollowsTheCategorySelection() throws {
        let bounds = try seedAnchorDay()
        addArticle("news-new", at: now.addingTimeInterval(-600), feed: addFeed("News"))

        XCTAssertEqual(try probe(after: bounds.upper, selection: .category("News")), ["news-new"])
        XCTAssertEqual(try probe(after: bounds.upper, selection: .category("Technology")), [])
        XCTAssertEqual(
            try probe(after: bounds.upper, selection: .category("News"), altVisible: true), [],
            "a non-alt category has nothing visible while alt is shown"
        )
    }

    func testProbeDescriptorIsASingleRowFetchWithFeedPrefetch() {
        let descriptor = ArticleQuery.newerArticlesProbeDescriptor(
            after: now.addingTimeInterval(-day), selection: .all, altVisible: false, now: now
        )
        XCTAssertEqual(descriptor.fetchLimit, 1)
        XCTAssertNotNil(descriptor.predicate)
        XCTAssertEqual(descriptor.relationshipKeyPathsForPrefetching, [\Article.feed])
    }
}
