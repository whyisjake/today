//
//  SyncPlannerTests.swift
//  TodayTests
//
//  U4 of the periodic-sync plan: sync is planned per feed instead of gated on one global
//  "synced in the last two hours" date.
//
//  What these protect:
//  - an automatic pass (launch, foreground) does nothing when nothing is due,
//  - deadline-limited passes walk a large library oldest-first without repeating feeds,
//  - failing feeds back off instead of being retried every pass,
//  - stores from before `lastSyncAttempt` existed do not make every feed due at once.
//

import XCTest
import SwiftData
@testable import Today

final class SyncPlannerTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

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
    }

    override func tearDownWithError() throws {
        MockURLProtocol.mockResponses.removeAll()
        UserDefaults.standard.removeObject(forKey: "com.today.lastGlobalSyncDate")
        mockSession = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Pure planner

    func testNeverAttemptedFeedsComeFirstThenOldest() throws {
        let recent = try snapshot("recent", attemptedAgo: 40 * 60)
        let old = try snapshot("old", attemptedAgo: 5 * 3600)
        let never = try snapshot("never", attemptedAgo: nil)

        let plan = SyncPlanner.select([recent, old, never], policy: .automatic, now: now)
        XCTAssertEqual(plan.map(\.request.url), ["never", "old", "recent"])
    }

    func testFreshFeedsAreSkippedByAutomaticPassesOnly() throws {
        let fresh = try snapshot("fresh", attemptedAgo: 10 * 60)
        let stale = try snapshot("stale", attemptedAgo: 31 * 60)

        XCTAssertEqual(
            SyncPlanner.select([fresh, stale], policy: .automatic, now: now).map(\.request.url),
            ["stale"]
        )
        XCTAssertEqual(
            SyncPlanner.select([fresh, stale], policy: .userInitiated, now: now).count, 2,
            "pull to refresh fetches everything"
        )
    }

    func testFailingFeedsBackOff() throws {
        // Three failures: one hour of backoff, longer than the 30-minute freshness target.
        let backedOff = try snapshot("backed-off", attemptedAgo: 45 * 60, failures: 3)
        let waitedOut = try snapshot("waited-out", attemptedAgo: 61 * 60, failures: 3)

        XCTAssertEqual(
            SyncPlanner.select([backedOff, waitedOut], policy: .automatic, now: now).map(\.request.url),
            ["waited-out"]
        )
        XCTAssertEqual(
            SyncPlanner.select([backedOff, waitedOut], policy: .userInitiated, now: now).map(\.request.url),
            ["waited-out"],
            "at the threshold, pull to refresh leaves a feed to its backoff too"
        )
        XCTAssertEqual(
            SyncPlanner.select([backedOff, waitedOut], policy: .retry, now: now).count, 2,
            "Retry Now always fetches"
        )
    }

    /// One or two failures are usually a blip: pull to refresh retries them at once, while
    /// automatic passes already back off.
    func testPullToRefreshRetriesFeedsBelowTheThreshold() throws {
        let blip = try snapshot(
            "blip", attemptedAgo: 60, failures: SyncPolicy.userBackoffThreshold - 1
        )
        XCTAssertEqual(SyncPlanner.select([blip], policy: .userInitiated, now: now).count, 1)
        XCTAssertTrue(SyncPlanner.select([blip], policy: .automatic, now: now).isEmpty)
    }

    func testBackoffDoublesAndCapsAtADay() {
        XCTAssertEqual(SyncPlanner.backoff(afterFailures: 0), 0)
        XCTAssertEqual(SyncPlanner.backoff(afterFailures: 1), 15 * 60)
        XCTAssertEqual(SyncPlanner.backoff(afterFailures: 2), 30 * 60)
        XCTAssertEqual(SyncPlanner.backoff(afterFailures: 4), 2 * 3600)
        XCTAssertEqual(SyncPlanner.backoff(afterFailures: 9), SyncPlanner.maxBackoff)
        XCTAssertEqual(SyncPlanner.backoff(afterFailures: 1_000), SyncPlanner.maxBackoff)
    }

    // MARK: - End to end

    func testAutomaticPassWithNothingDueIssuesNoRequests() async throws {
        // Unmapped URLs: any request would 404 and be recorded as a failure.
        let feed = try makeFeed(url: "https://fresh.example.com/rss.xml")
        try setAttempt(feed, Date())

        let outcome = await BackgroundFeedSync.syncAllFeeds(
            container: container, policy: .automatic, session: mockSession
        )

        XCTAssertEqual(outcome.attempted, 0)
        XCTAssertEqual(try refetch(feed).consecutiveSyncFailureCount ?? 0, 0, "no request was made")
    }

    /// 12 feeds at 300 ms each, 5 in flight, a 500 ms deadline: roughly 10 per pass. Passes
    /// must cover every feed exactly once before the planner returns nothing.
    func testDeadlineLimitedPassesWalkTheWholeLibrary() async throws {
        for index in 0..<12 {
            try registerFeed(url: "https://walk\(index).example.com/rss.xml", delay: 0.3)
        }
        var policy = SyncPolicy.automatic
        policy.deadline = 0.5

        var handledPerPass: [Int] = []
        for _ in 0..<5 {
            let outcome = await BackgroundFeedSync.syncAllFeeds(
                container: container, policy: policy, session: mockSession
            )
            if outcome.attempted == 0 { break }
            XCTAssertFalse(outcome.cancelled)
            handledPerPass.append(outcome.attempted - outcome.remaining)
        }

        XCTAssertGreaterThan(handledPerPass.count, 1, "the deadline should have split the work")
        XCTAssertEqual(handledPerPass.reduce(0, +), 12, "every feed once, none twice")
        XCTAssertEqual(try articleCount(), 24)
    }

    func testEveryAttemptIsRecordedSuccessOrFailure() async throws {
        let ok = try registerFeed(url: "https://ok.example.com/rss.xml", delay: 0)
        let broken = try makeFeed(url: "https://broken.example.com/rss.xml") // 404

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertNotNil(try refetch(ok).lastSyncAttempt)
        XCTAssertNotNil(try refetch(broken).lastSyncAttempt, "failures must advance the clock too")
    }

    func testUncountedFailureRecordsTheAttemptOnly() throws {
        let feed = try makeFeed(url: "https://slow.example.com/rss.xml")
        let context = ModelContext(container)
        let failure = FeedFailure(id: feed.persistentModelID, message: "timed out", isTimeout: true)

        XCTAssertTrue(BackgroundFeedSync.applyFeedFailure(failure, in: context, countsAgainstHealth: false))
        try context.save()

        let reloaded = try refetch(feed)
        XCTAssertNotNil(reloaded.lastSyncAttempt)
        XCTAssertEqual(reloaded.consecutiveSyncFailureCount ?? 0, 0)
        XCTAssertNil(reloaded.lastSyncError)
    }

    /// Stores from before `lastSyncAttempt` fall back to `lastFetched`, so upgrading does not
    /// turn the first launch into a full sweep.
    func testUpgradedStoreFallsBackToLastFetched() async throws {
        let recentlyFetched = try makeFeed(url: "https://recent.example.com/rss.xml")
        let neverFetched = try makeFeed(url: "https://never.example.com/rss.xml") // 404
        let context = ModelContext(container)
        try fetchFeed(recentlyFetched.url, in: context).lastFetched = Date()
        try context.save()

        let outcome = await BackgroundFeedSync.syncAllFeeds(
            container: container, policy: .automatic, session: mockSession
        )

        XCTAssertEqual(outcome.attempted, 1)
        XCTAssertNil(try refetch(recentlyFetched).lastSyncAttempt, "recently fetched: not due")
        XCTAssertNotNil(try refetch(neverFetched).lastSyncAttempt)
    }

    // MARK: - Helpers

    private func snapshot(_ url: String, attemptedAgo: TimeInterval?, failures: Int = 0) throws -> FeedSyncSnapshot {
        let feed = try makeFeed(url: url)
        return FeedSyncSnapshot(
            request: FeedFetchRequest(id: feed.persistentModelID, url: url, lastModified: nil, etag: nil),
            lastAttempt: attemptedAgo.map { now.addingTimeInterval(-$0) },
            consecutiveFailures: failures
        )
    }

    @discardableResult
    private func makeFeed(url: String) throws -> Feed {
        let context = ModelContext(container)
        let feed = Feed(title: "Feed", url: url, category: "Tech")
        context.insert(feed)
        try context.save()
        return feed
    }

    @discardableResult
    private func registerFeed(url: String, delay: TimeInterval) throws -> Feed {
        let body = """
        <?xml version="1.0"?>
        <rss version="2.0"><channel><title>T</title>
        <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
        <item><title>Two</title><link>https://example.com/2</link><guid>g2</guid></item>
        </channel></rss>
        """
        var response = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: Data(body.utf8), redirectURL: nil
        )
        response.delay = delay
        MockURLProtocol.mockResponses[URL(string: url)!] = response
        return try makeFeed(url: url)
    }

    private func setAttempt(_ feed: Feed, _ date: Date) throws {
        let context = ModelContext(container)
        try fetchFeed(feed.url, in: context).lastSyncAttempt = date
        try context.save()
    }

    private func fetchFeed(_ url: String, in context: ModelContext) throws -> Feed {
        try XCTUnwrap(
            try context.fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url })).first
        )
    }

    private func refetch(_ feed: Feed) throws -> Feed {
        try fetchFeed(feed.url, in: ModelContext(container))
    }

    private func articleCount() throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Article>())
    }
}
