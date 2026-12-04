//
//  FeedBackoffTests.swift
//  TodayTests
//
//  Pins FeedBackoff: a feed is fetched every sync until it has failed `threshold` times in a
//  row, then after 6, 12 and finally every 24 hours; and the sync honours it.
//

import XCTest
import SwiftData
@testable import Today

final class FeedBackoffTests: XCTestCase {
    private let hour: TimeInterval = 3_600
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Policy

    func testFetchedEverySyncBelowTheThreshold() {
        for failures in [nil, 0, 1, FeedBackoff.threshold - 1] {
            XCTAssertNil(FeedBackoff.retryInterval(afterFailures: failures ?? 0))
            XCTAssertTrue(FeedBackoff.shouldFetch(failures: failures, lastAttempt: now, now: now))
        }
    }

    func testIntervalsGrowThenCapAtADay() {
        let t = FeedBackoff.threshold
        XCTAssertEqual(FeedBackoff.retryInterval(afterFailures: t), 6 * hour)
        XCTAssertEqual(FeedBackoff.retryInterval(afterFailures: t + 1), 12 * hour)
        XCTAssertEqual(FeedBackoff.retryInterval(afterFailures: t + 2), 24 * hour)
        XCTAssertEqual(FeedBackoff.retryInterval(afterFailures: t + 50), 24 * hour)
    }

    func testBackedOffFeedWaitsForItsInterval() {
        let failures = FeedBackoff.threshold
        let attempt = now.addingTimeInterval(-5 * hour)
        XCTAssertFalse(FeedBackoff.shouldFetch(failures: failures, lastAttempt: attempt, now: now))
        XCTAssertTrue(FeedBackoff.shouldFetch(
            failures: failures, lastAttempt: attempt, now: now.addingTimeInterval(hour)
        ))
    }

    func testMissingAttemptTimeMeansFetch() {
        // A store from before lastFailedSyncAttempt existed has counts but no time.
        XCTAssertTrue(FeedBackoff.shouldFetch(failures: 10, lastAttempt: nil, now: now))
    }

    // MARK: - Sync

    private var mockSession: URLSession!
    private var container: ModelContainer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)
        MockURLProtocol.resetCounters()
        MockURLProtocol.userAgents.removeAll()
        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
    }

    override func tearDownWithError() throws {
        MockURLProtocol.mockResponses.removeAll()
        MockURLProtocol.userAgents.removeAll()
        MockURLProtocol.resetCounters()
        UserDefaults.standard.removeObject(forKey: FeedManager.lastGlobalSyncKey)
        mockSession = nil
        container = nil
        try super.tearDownWithError()
    }

    private func addFeed(_ url: String, status: Int, failures: Int?, lastAttempt: Date?) throws {
        MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
            statusCode: status, headers: [:], data: Data("<html/>".utf8), redirectURL: nil
        )
        let context = ModelContext(container)
        let feed = Feed(title: url, url: url, category: "Tech")
        feed.consecutiveSyncFailureCount = failures
        feed.lastFailedSyncAttempt = lastAttempt
        context.insert(feed)
        try context.save()
    }

    private func requested(_ url: String) -> Bool {
        MockURLProtocol.requestedURLs.contains(URL(string: url)!)
    }

    func testSyncSkipsABackedOffFeedAndFetchesOneDueForRetry() async throws {
        let waiting = "https://waiting.example.com/rss.xml"
        let due = "https://due.example.com/rss.xml"
        try addFeed(waiting, status: 404, failures: FeedBackoff.threshold, lastAttempt: Date())
        try addFeed(due, status: 404, failures: FeedBackoff.threshold,
                    lastAttempt: Date().addingTimeInterval(-7 * hour))

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertFalse(requested(waiting), "a feed inside its back-off must not be fetched")
        XCTAssertTrue(requested(due), "a feed past its back-off must be fetched")

        let feeds = try ModelContext(container).fetch(FetchDescriptor<Feed>())
        let dueFeed = try XCTUnwrap(feeds.first { $0.url == due })
        XCTAssertEqual(dueFeed.consecutiveSyncFailureCount, FeedBackoff.threshold + 1)
        XCTAssertNotNil(dueFeed.lastFailedSyncAttempt)
        XCTAssertEqual(dueFeed.lastSyncError, "HTTP 404")
    }

    func testFailureRecordsTheAttemptAndSuccessClearsIt() async throws {
        let url = "https://flaky.example.com/rss.xml"
        try addFeed(url, status: 500, failures: nil, lastAttempt: nil)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        var feed = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Feed>()).first)
        XCTAssertNotNil(feed.lastFailedSyncAttempt)

        MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:],
            data: Data("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>T</title><item><title>A</title><link>https://e.com/a</link><guid>a</guid></item></channel></rss>".utf8),
            redirectURL: nil
        )
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        feed = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Feed>()).first)
        XCTAssertNil(feed.lastFailedSyncAttempt)
        XCTAssertEqual(feed.consecutiveSyncFailureCount, 0)
    }
}
