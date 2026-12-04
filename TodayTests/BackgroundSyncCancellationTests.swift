//
//  BackgroundSyncCancellationTests.swift
//  TodayTests
//
//  A BGAppRefreshTask gets roughly 30 seconds. With hundreds of feeds it is routinely
//  expired part-way through, so what happens on cancellation decides whether background
//  refresh does anything useful at all. Before these fixes an expired pass:
//
//  - threw away every feed it had already fetched (insertion stopped before the first one),
//  - still recorded a successful global sync, suppressing the launch sync for two hours,
//  - charged a failure to every feed still in flight (URLError.cancelled), and
//  - reported `setTaskCompleted(success: true)` to iOS.
//
//  The manager tests cover the in-progress flag, which a missing container used to leave
//  set forever, blocking every later sync including manual ones.
//

import XCTest
import SwiftData
@testable import Today

final class BackgroundSyncCancellationTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!
    private let syncDateKey = "com.today.lastGlobalSyncDate"

    private static let rssBody = """
    <?xml version="1.0"?>
    <rss version="2.0"><channel><title>T</title>
    <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
    <item><title>Two</title><link>https://example.com/2</link><guid>g2</guid></item>
    </channel></rss>
    """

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

    // MARK: - Cancelled sync pass

    /// One fast feed finishes, one slow feed is still in flight when the pass is cancelled.
    func testCancelledPassKeepsFinishedFeedsAndDoesNotRecordASync() async throws {
        try registerFeed(url: "https://fast.example.com/rss.xml", delay: 0)
        try registerFeed(url: "https://slow.example.com/rss.xml", delay: 10)

        let session = mockSession!
        let container = container!
        let pass = Task { await BackgroundFeedSync.syncAllFeeds(container: container, session: session) }
        try await Task.sleep(for: .milliseconds(500))
        pass.cancel()
        let outcome = await pass.value

        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(outcome.attempted, 2)
        XCTAssertEqual(outcome.committed, 1, "the feed fetched before expiry must be saved")
        XCTAssertEqual(outcome.failed, 0, "a request cut off by cancellation is not a feed failure")
        XCTAssertEqual(try articleCount(), 2)

        XCTAssertNil(
            UserDefaults.standard.object(forKey: syncDateKey),
            "a cancelled pass must not suppress the next launch's sync"
        )

        let slow = try feed(url: "https://slow.example.com/rss.xml")
        XCTAssertEqual(slow.consecutiveSyncFailureCount ?? 0, 0)
        XCTAssertNil(slow.lastSyncError)
        XCTAssertNil(slow.lastFetched)
    }

    func testCancelBeforeAnyFeedCompletesSavesNothing() async throws {
        try registerFeed(url: "https://slow-a.example.com/rss.xml", delay: 10)
        try registerFeed(url: "https://slow-b.example.com/rss.xml", delay: 10)

        let session = mockSession!
        let container = container!
        let pass = Task { await BackgroundFeedSync.syncAllFeeds(container: container, session: session) }
        try await Task.sleep(for: .milliseconds(200))
        pass.cancel()
        let outcome = await pass.value

        XCTAssertTrue(outcome.cancelled)
        XCTAssertEqual(outcome.committed, 0)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertEqual(try articleCount(), 0)
        XCTAssertNil(UserDefaults.standard.object(forKey: syncDateKey))
        let needsSync = await MainActor.run { FeedManager.needsSync() }
        XCTAssertTrue(needsSync)
    }

    func testUncancelledPassReportsItsOutcome() async throws {
        try registerFeed(url: "https://ok.example.com/rss.xml", delay: 0)
        _ = try makeFeed(url: "https://unmapped.example.com/rss.xml") // 404

        let outcome = await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertEqual(outcome, SyncOutcome(attempted: 2, committed: 1, failed: 1, cancelled: false))
        XCTAssertNotNil(UserDefaults.standard.object(forKey: syncDateKey))
    }

    // MARK: - Insertion grace period

    func testInsertionContinuesWithinTheGracePeriodAfterCancellation() async throws {
        let parsed = try parsedResults(feedCount: 3)
        let container = container!

        let committed = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await BackgroundFeedSync.insertArticlesInChunks(
                parsedResults: parsed, container: container, cancellationGrace: 5
            )
        }.value

        XCTAssertEqual(committed, 3)
        XCTAssertEqual(try articleCount(), 6)
    }

    func testInsertionStopsOnceTheGracePeriodHasElapsed() async throws {
        let parsed = try parsedResults(feedCount: 3)
        let container = container!

        let committed = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await BackgroundFeedSync.insertArticlesInChunks(
                parsedResults: parsed, container: container, cancellationGrace: 0
            )
        }.value

        XCTAssertEqual(committed, 0)
        XCTAssertEqual(try articleCount(), 0)
    }

    // MARK: - BGTask completion reporting

    func testTaskCompletionReflectsWhatThePassDid() {
        XCTAssertTrue(BackgroundSyncManager.reportsSuccess(.ran(SyncOutcome(attempted: 3, committed: 3))))
        XCTAssertFalse(BackgroundSyncManager.reportsSuccess(
            .ran(SyncOutcome(attempted: 300, committed: 40, cancelled: true))
        ))
        XCTAssertFalse(BackgroundSyncManager.reportsSuccess(.skippedNoContainer))
        XCTAssertTrue(
            BackgroundSyncManager.reportsSuccess(.skippedAlreadyRunning),
            "a foreground pass already running is doing the work"
        )
    }

    // MARK: - In-progress flag

    @MainActor
    func testMissingContainerDoesNotWedgeTheSyncFlag() async throws {
        let manager = BackgroundSyncManager()

        let first = await manager.performBackgroundSync()
        XCTAssertEqual(first, .skippedNoContainer)
        XCTAssertFalse(manager.isSyncInProgress, "the old code left this true forever")

        // A container with no feeds: the pass must now actually run.
        manager.modelContainer = container
        let second = await manager.performBackgroundSync()
        XCTAssertEqual(second, .ran(SyncOutcome()))
        XCTAssertFalse(manager.isSyncInProgress)
    }

    // MARK: - Helpers

    @discardableResult
    private func makeFeed(url: String) throws -> Feed {
        let context = ModelContext(container)
        let feed = Feed(title: "Feed", url: url, category: "Tech")
        context.insert(feed)
        try context.save()
        return feed
    }

    private func registerFeed(url: String, delay: TimeInterval) throws {
        var response = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: Self.rssBody.data(using: .utf8), redirectURL: nil
        )
        response.delay = delay
        MockURLProtocol.mockResponses[URL(string: url)!] = response
        try makeFeed(url: url)
    }

    private func feed(url: String) throws -> Feed {
        let context = ModelContext(container)
        return try XCTUnwrap(
            try context.fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url })).first
        )
    }

    private func articleCount() throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Article>())
    }

    /// Parsed results for `feedCount` feeds, two articles each, ready to insert.
    private func parsedResults(feedCount: Int) throws -> [ParsedFeedData] {
        let parser = RSSParser()
        XCTAssertTrue(parser.parse(data: Data(Self.rssBody.utf8)))
        return try (0..<feedCount).map { index in
            let feed = try makeFeed(url: "https://feed\(index).example.com/rss.xml")
            return ParsedFeedData(
                feedID: feed.persistentModelID,
                articles: parser.articles,
                wasModified: true,
                newLastModified: nil,
                newEtag: nil,
                finalURL: nil
            )
        }
    }
}
