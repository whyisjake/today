//
//  SyncOutcomeTests.swift
//  TodayTests
//
//  Tests for sync outcome integrity and insertion behaviour (U9).
//
//  The headline bug: the global sync timestamp was written even when every feed failed.
//  `needsSync()` gates on that timestamp with a 2-hour window, so a total failure — offline at
//  launch, a DNS blip — made the app refuse to retry for two hours, precisely when it most
//  needed to.
//

import XCTest
import SwiftData
@testable import Today

final class SyncOutcomeTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!
    private let syncDateKey = "com.today.lastGlobalSyncDate"

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)

        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        UserDefaults.standard.removeObject(forKey: syncDateKey)
    }

    override func tearDownWithError() throws {
        MockURLProtocol.mockResponses.removeAll()
        UserDefaults.standard.removeObject(forKey: syncDateKey)
        mockSession = nil
        container = nil
        try super.tearDownWithError()
    }

    private static let rssBody = """
    <?xml version="1.0"?>
    <rss version="2.0"><channel><title>T</title>
    <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
    <item><title>Two</title><link>https://example.com/2</link><guid>g2</guid></item>
    </channel></rss>
    """

    // MARK: - hadAnySuccess

    func testAllFailuresMeansNoSuccess() throws {
        let feed = try makeFeed()
        let results = FetchPhaseResults(
            parsed: [],
            failures: [FeedFailure(id: feed.persistentModelID, message: "boom")]
        )
        XCTAssertFalse(results.hadAnySuccess)
    }

    func testA304CountsAsSuccess() throws {
        let feed = try makeFeed()
        let results = FetchPhaseResults(
            parsed: [ParsedFeedData(
                feedID: feed.persistentModelID, articles: [], wasModified: false,
                newLastModified: nil, newEtag: nil, finalURL: nil
            )],
            failures: []
        )
        XCTAssertTrue(
            results.hadAnySuccess,
            "the server confirmed freshness, which is a successful sync"
        )
    }

    func testMixedOutcomeCountsAsSuccess() throws {
        let ok = try makeFeed(url: "https://ok.example.com/rss.xml")
        let bad = try makeFeed(url: "https://bad.example.com/rss.xml")
        let results = FetchPhaseResults(
            parsed: [ParsedFeedData(
                feedID: ok.persistentModelID, articles: [], wasModified: true,
                newLastModified: nil, newEtag: nil, finalURL: nil
            )],
            failures: [FeedFailure(id: bad.persistentModelID, message: "boom")]
        )
        XCTAssertTrue(results.hadAnySuccess)
    }

    // MARK: - Timestamp behaviour end to end

    /// Every feed fails, so the timestamp must be left alone and `needsSync()` must still
    /// report that a sync is needed.
    func testTotalFailureLeavesTheSyncDateUntouched() async throws {
        _ = try makeFeed(url: "https://unmapped-a.example.com/rss.xml")
        _ = try makeFeed(url: "https://unmapped-b.example.com/rss.xml")

        XCTAssertNil(UserDefaults.standard.object(forKey: syncDateKey))
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertNil(
            UserDefaults.standard.object(forKey: syncDateKey),
            "a sync where nothing succeeded must not record itself as successful"
        )
        let needsSync = await MainActor.run { FeedManager.needsSync() }
        XCTAssertTrue(
            needsSync,
            "the next launch must retry rather than wait out the 2-hour window"
        )
    }

    func testPartialSuccessRecordsTheSyncDate() async throws {
        try registerFeed(url: "https://good.example.com/rss.xml", body: Self.rssBody)
        _ = try makeFeed(url: "https://unmapped.example.com/rss.xml")

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertNotNil(
            UserDefaults.standard.object(forKey: syncDateKey),
            "one healthy feed is enough to call the sync successful"
        )
    }

    func testNoActiveFeedsDoesNotRecordASync() async throws {
        // Nothing attempted, so nothing to claim.
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        XCTAssertNil(UserDefaults.standard.object(forKey: syncDateKey))
    }

    // MARK: - Per-feed health

    func testFailureRecordsErrorAndIncrementsCount() async throws {
        let feed = try makeFeed(url: "https://unmapped.example.com/rss.xml")

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        let afterFirst = try refetch(feed)
        XCTAssertNotNil(afterFirst.lastSyncError)
        XCTAssertEqual(afterFirst.consecutiveSyncFailureCount, 1)

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        let afterSecond = try refetch(feed)
        XCTAssertEqual(
            afterSecond.consecutiveSyncFailureCount, 2,
            "consecutive failures accumulate so a persistently broken feed is visible"
        )
    }

    func testSuccessClearsPreviousFailureState() async throws {
        let feed = try makeFeed(url: "https://flaky.example.com/rss.xml")
        // Start from a recorded failure.
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        XCTAssertEqual(try refetch(feed).consecutiveSyncFailureCount, 1)

        // Now the feed responds.
        try registerResponse(url: "https://flaky.example.com/rss.xml", body: Self.rssBody)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        let recovered = try refetch(feed)
        XCTAssertNil(recovered.lastSyncError, "recovery must clear the error")
        XCTAssertEqual(recovered.consecutiveSyncFailureCount, 0)
    }

    // MARK: - Insertion

    func testArticlesAreInsertedAndDeduplicatedAcrossSyncs() async throws {
        try registerFeed(url: "https://good.example.com/rss.xml", body: Self.rssBody)

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        XCTAssertEqual(try articleCount(), 2)

        // Same feed, same GUIDs: a second sync must not duplicate anything.
        UserDefaults.standard.removeObject(forKey: syncDateKey)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        XCTAssertEqual(
            try articleCount(), 2,
            "GUID dedup must hold across syncs — this is what the targeted GUID query replaced"
        )
    }

    func testAudioIsBackfilledOntoAnExistingArticle() async throws {
        let url = "https://podcast.example.com/rss.xml"
        // First sync: no enclosure.
        try registerFeed(url: url, body: """
        <?xml version="1.0"?>
        <rss version="2.0"><channel><title>P</title>
        <item><title>Ep</title><link>https://example.com/ep</link><guid>ep1</guid></item>
        </channel></rss>
        """)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        XCTAssertNil(try firstArticle().audioUrl)

        // Second sync: same GUID, now with an enclosure.
        try registerResponse(url: url, body: """
        <?xml version="1.0"?>
        <rss version="2.0"><channel><title>P</title>
        <item><title>Ep</title><link>https://example.com/ep</link><guid>ep1</guid>
        <enclosure url="https://example.com/ep.mp3" type="audio/mpeg" length="1000"/></item>
        </channel></rss>
        """)
        UserDefaults.standard.removeObject(forKey: syncDateKey)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        let article = try firstArticle()
        XCTAssertEqual(
            article.audioUrl, "https://example.com/ep.mp3",
            "audio must be backfilled onto the existing article, not inserted as a new one"
        )
        XCTAssertEqual(try articleCount(), 1, "backfill must not duplicate the article")
    }

    func testDeletedFeedMidSyncIsSkippedWithoutCrashing() async throws {
        let feed = try makeFeed(url: "https://good.example.com/rss.xml")
        try registerResponse(url: "https://good.example.com/rss.xml", body: Self.rssBody)

        // Delete the feed, then hand its identifier to the insert phase — the situation a
        // concurrent delete produces. `context.model(for:)` would have returned a stub here.
        let staleID = feed.persistentModelID
        let context = ModelContext(container)
        if let live = try context.fetch(FetchDescriptor<Feed>()).first {
            context.delete(live)
            try context.save()
        }

        let parsed = ParsedFeedData(
            feedID: staleID, articles: [], wasModified: true,
            newLastModified: nil, newEtag: nil, finalURL: nil
        )
        // Must not trap; the feed is simply skipped.
        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: [parsed], container: container
        )
        XCTAssertEqual(try articleCount(), 0)
        XCTAssertEqual(summary.saveCount, 0, "nothing changed, so there is nothing to save")
    }

    /// The deleted feed sits in the middle of a batch. It is skipped, and the feeds either
    /// side of it are saved together.
    func testDeletedFeedInsideABatchIsSkippedAndTheRestOfTheBatchIsSaved() async throws {
        let feeds = try makeFeeds(3)
        let doomedID = feeds[1].persistentModelID
        let context = ModelContext(container)
        let doomedURL = feeds[1].url
        let doomed = try XCTUnwrap(
            try context.fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == doomedURL })).first
        )
        context.delete(doomed)
        try context.save()

        let parsed = [
            Self.modified(feeds[0].persistentModelID, guids: ["a1", "a2"]),
            Self.modified(doomedID, guids: ["b1", "b2"]),
            Self.modified(feeds[2].persistentModelID, guids: ["c1"])
        ]
        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: parsed, container: container
        )

        XCTAssertEqual(try guids(), ["a1", "a2", "c1"], "the deleted feed's articles must not be inserted")
        XCTAssertEqual(summary.insertedArticleCount, 3)
        XCTAssertEqual(summary.saveCount, 1, "two article-bearing feeds are under one batch")
        XCTAssertNotNil(try refetch(feeds[0]).lastFetched)
        XCTAssertNotNil(try refetch(feeds[2]).lastFetched)
    }

    // MARK: - Save cadence

    /// A save is what refreshes every `@Query` on the main context, so this is the number
    /// the catch-up is trying to keep small.
    func testFeedsThatAllReturn304ShareOneSave() async throws {
        let feeds = try makeFeeds(12)
        let parsed = feeds.map { Self.notModified($0.persistentModelID, etag: "\"kept\"") }

        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: parsed, container: container
        )

        XCTAssertEqual(summary.saveCount, 1, "feeds with no new article must share one save")
        XCTAssertEqual(summary.insertedArticleCount, 0)
        // Read through a fresh context: only what reached the store counts.
        for feed in feeds {
            let stored = try refetch(feed)
            XCTAssertNotNil(stored.lastFetched, "\(feed.url) lastFetched was not persisted")
            XCTAssertEqual(stored.httpEtag, "\"kept\"")
        }
    }

    func testTwelveArticleBearingFeedsSaveInBatchesOfFive() async throws {
        XCTAssertEqual(BackgroundFeedSync.articleFeedsPerSave, 5, "the bound below assumes K of 5")
        let feeds = try makeFeeds(12)
        let parsed = feeds.enumerated().map { index, feed in
            Self.modified(feed.persistentModelID, guids: ["f\(index)-1", "f\(index)-2"])
        }

        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: parsed, container: container
        )

        XCTAssertLessThanOrEqual(summary.saveCount, 3, "twelve feeds at K of 5 is 5 + 5 + 2")
        XCTAssertGreaterThan(summary.saveCount, 1, "one terminal save for the whole sync is the stall this avoids")
        XCTAssertEqual(summary.insertedArticleCount, 24)
        XCTAssertEqual(try articleCount(), 24)
        let expected = (0..<12).flatMap { ["f\($0)-1", "f\($0)-2"] }.sorted()
        XCTAssertEqual(try guids(), expected, "every article must be present afterwards")
        for feed in feeds {
            XCTAssertNotNil(try refetch(feed).lastFetched)
        }
    }

    /// Unchanged feeds do not count towards a batch: they ride along with the next flush.
    func testUnchangedFeedsBetweenArticleFeedsDoNotAddSaves() async throws {
        let feeds = try makeFeeds(9)
        // Three article-bearing feeds, each followed by two that return 304.
        let parsed = feeds.enumerated().map { index, feed in
            index % 3 == 0
                ? Self.modified(feed.persistentModelID, guids: ["g\(index)"])
                : Self.notModified(feed.persistentModelID)
        }

        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: parsed, container: container
        )

        XCTAssertEqual(summary.saveCount, 1)
        XCTAssertEqual(try articleCount(), 3)
        for feed in feeds {
            XCTAssertNotNil(try refetch(feed).lastFetched)
        }
    }

    /// A modified response whose articles are all already stored is not article-bearing.
    func testAModifiedFeedWithNoNewArticlesSharesTheFinalSave() async throws {
        let feeds = try makeFeeds(7)
        let first = feeds.map { Self.modified($0.persistentModelID, guids: ["only-\($0.url)"]) }
        await BackgroundFeedSync.insertArticlesInChunks(parsedResults: first, container: container)
        XCTAssertEqual(try articleCount(), 7)

        // Same GUIDs again: nothing new anywhere.
        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: first, container: container
        )

        XCTAssertEqual(summary.insertedArticleCount, 0)
        XCTAssertEqual(summary.saveCount, 1)
        XCTAssertEqual(try articleCount(), 7, "dedup must hold inside a batch")
    }

    func testFeedHealthJoinsTheFinalSave() async throws {
        let feeds = try makeFeeds(4)
        let broken = try makeFeed(url: "https://broken.example.com/rss.xml")
        let parsed = feeds.map { Self.notModified($0.persistentModelID) }

        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: parsed,
            failures: [FeedFailure(id: broken.persistentModelID, message: "boom")],
            container: container
        )

        XCTAssertEqual(summary.saveCount, 1, "feed health must not cost a save of its own")
        let stored = try refetch(broken)
        XCTAssertEqual(stored.lastSyncError, "boom")
        XCTAssertEqual(stored.consecutiveSyncFailureCount, 1)
    }

    func testNothingToInsertMakesNoSave() async throws {
        let summary = await BackgroundFeedSync.insertArticlesInChunks(
            parsedResults: [], container: container
        )
        XCTAssertEqual(summary, BackgroundFeedSync.InsertionSummary())
    }

    /// Cancellation lands between feeds, in the middle of the second batch. Everything up to
    /// that point is flushed and nothing after it is touched.
    func testCancellingAfterTheSeventhFeedPersistsFeedsOneToSevenAndNothingLater() async throws {
        let feeds = try makeFeeds(12)
        let parsed = feeds.enumerated().map { index, feed in
            Self.modified(feed.persistentModelID, guids: ["f\(index)-1", "f\(index)-2"])
        }
        let container = try XCTUnwrap(self.container)

        let task = Task {
            await BackgroundFeedSync.insertArticlesInChunks(
                parsedResults: parsed,
                container: container,
                afterEachFeed: { processed in
                    // Cancel from inside the insertion, so the point is exact.
                    if processed == 7 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
        }
        let summary = await task.value

        let expected = (0..<7).flatMap { ["f\($0)-1", "f\($0)-2"] }.sorted()
        XCTAssertEqual(try guids(), expected, "feeds one to seven complete, nothing from eight onwards")
        XCTAssertEqual(summary.insertedArticleCount, 14)
        XCTAssertLessThanOrEqual(summary.saveCount, 2, "one full batch, then the flush on cancellation")
        for (index, feed) in feeds.enumerated() {
            let stored = try refetch(feed)
            if index < 7 {
                XCTAssertNotNil(stored.lastFetched, "feed \(index + 1) was not persisted")
            } else {
                XCTAssertNil(stored.lastFetched, "feed \(index + 1) must be untouched")
            }
        }
    }

    /// The whole pipeline, to pin the cadence where it is actually driven from.
    func testSyncAllFeedsStoresEveryArticleFromTwelveFeeds() async throws {
        for index in 0..<12 {
            try registerFeed(url: "https://batch-\(index).example.com/rss.xml", body: """
            <?xml version="1.0"?>
            <rss version="2.0"><channel><title>T</title>
            <item><title>A</title><link>https://example.com/\(index)/a</link><guid>s\(index)-a</guid></item>
            <item><title>B</title><link>https://example.com/\(index)/b</link><guid>s\(index)-b</guid></item>
            </channel></rss>
            """)
        }
        _ = try makeFeed(url: "https://unmapped.example.com/rss.xml")

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertEqual(try guids(), (0..<12).flatMap { ["s\($0)-a", "s\($0)-b"] }.sorted())
        let feeds = try ModelContext(container).fetch(FetchDescriptor<Feed>())
        XCTAssertEqual(feeds.filter { $0.lastFetched != nil }.count, 12)
        XCTAssertEqual(feeds.filter { $0.consecutiveSyncFailureCount == 1 }.count, 1)
    }

    // MARK: - Helpers

    @discardableResult
    private func makeFeed(url: String = "https://feed.example.com/rss.xml") throws -> Feed {
        let context = ModelContext(container)
        let feed = Feed(title: "Feed", url: url, category: "Tech")
        context.insert(feed)
        try context.save()
        return feed
    }

    private func makeFeeds(_ count: Int) throws -> [Feed] {
        let context = ModelContext(container)
        let feeds = (0..<count).map {
            Feed(title: "Feed \($0)", url: "https://feed-\($0).example.com/rss.xml", category: "Tech")
        }
        feeds.forEach(context.insert)
        try context.save()
        return feeds
    }

    private static func notModified(_ id: PersistentIdentifier, etag: String? = nil) -> ParsedFeedData {
        ParsedFeedData(
            feedID: id, articles: [], wasModified: false,
            newLastModified: nil, newEtag: etag, finalURL: nil
        )
    }

    private static func modified(_ id: PersistentIdentifier, guids: [String]) -> ParsedFeedData {
        ParsedFeedData(
            feedID: id,
            articles: guids.map {
                RSSParser.ParsedArticle(
                    title: $0, link: "https://example.com/\($0)", description: nil, content: nil,
                    contentEncoded: nil, imageUrl: nil, publishedDate: nil, author: nil, guid: $0,
                    redditSubreddit: nil, redditCommentsUrl: nil, redditPostId: nil,
                    audioUrl: nil, audioDuration: nil, audioType: nil
                )
            },
            wasModified: true, newLastModified: nil, newEtag: nil, finalURL: nil
        )
    }

    private func guids() throws -> [String] {
        try ModelContext(container).fetch(FetchDescriptor<Article>()).map(\.guid).sorted()
    }

    private func registerResponse(url: String, body: String) throws {
        MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: body.data(using: .utf8), redirectURL: nil
        )
    }

    private func registerFeed(url: String, body: String) throws {
        try registerResponse(url: url, body: body)
        _ = try makeFeed(url: url)
    }

    private func refetch(_ feed: Feed) throws -> Feed {
        let url = feed.url
        let context = ModelContext(container)
        return try XCTUnwrap(
            try context.fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url })).first
        )
    }

    private func articleCount() throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Article>())
    }

    private func firstArticle() throws -> Article {
        try XCTUnwrap(try ModelContext(container).fetch(FetchDescriptor<Article>()).first)
    }
}
