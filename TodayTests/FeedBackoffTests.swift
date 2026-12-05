//
//  FeedBackoffTests.swift
//  TodayTests
//
//  Feeds that keep failing are not fetched on every sync. Reddit refusing its feeds (404,
//  429, 403) is the case that prompted this: they were fetched on every run anyway.
//
//  The rule lives in `SyncPlanner`: automatic passes back off from the first failure, pull to
//  refresh from `SyncPolicy.userBackoffThreshold`, and "Retry Now" (`.retry`) always fetches.
//  Any success resets the count. These tests drive it through the real sync.
//

import XCTest
import SwiftData
@testable import Today

final class FeedBackoffTests: XCTestCase {
    private let hour: TimeInterval = 3_600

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

    @discardableResult
    private func addFeed(_ url: String, status: Int, failures: Int?, lastAttempt: Date?) throws -> Feed {
        MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
            statusCode: status, headers: [:], data: Data("<html/>".utf8), redirectURL: nil
        )
        let context = ModelContext(container)
        let feed = Feed(title: url, url: url, category: "Tech")
        feed.consecutiveSyncFailureCount = failures
        feed.lastSyncAttempt = lastAttempt
        context.insert(feed)
        try context.save()
        return feed
    }

    private func requested(_ url: String) -> Bool {
        MockURLProtocol.requestedURLs.contains(URL(string: url)!)
    }

    private func storedFeed(_ url: String) throws -> Feed {
        try XCTUnwrap(
            try ModelContext(container)
                .fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url }))
                .first
        )
    }

    func testPullToRefreshSkipsABackedOffFeedAndFetchesOneDueForRetry() async throws {
        let failures = SyncPolicy.userBackoffThreshold
        let waiting = "https://waiting.example.com/rss.xml"
        let due = "https://due.example.com/rss.xml"
        try addFeed(waiting, status: 404, failures: failures, lastAttempt: Date())
        let wait = SyncPlanner.backoff(afterFailures: failures)
        try addFeed(due, status: 404, failures: failures,
                    lastAttempt: Date().addingTimeInterval(-wait - hour))

        await BackgroundFeedSync.syncAllFeeds(container: container, policy: .userInitiated, session: mockSession)

        XCTAssertFalse(requested(waiting), "a feed inside its backoff must not be fetched")
        XCTAssertTrue(requested(due), "a feed past its backoff must be fetched")

        let dueFeed = try storedFeed(due)
        XCTAssertEqual(dueFeed.consecutiveSyncFailureCount, failures + 1)
        XCTAssertNotNil(dueFeed.lastSyncAttempt)
        XCTAssertTrue(dueFeed.lastSyncError?.contains("404") ?? false, "\(dueFeed.lastSyncError ?? "nil")")
    }

    func testRetryFetchesAFeedInsideItsBackoff() async throws {
        let url = "https://waiting.example.com/rss.xml"
        let feed = try addFeed(url, status: 404, failures: 10, lastAttempt: Date())

        await BackgroundFeedSync.syncAllFeeds(
            container: container, policy: .retry, session: mockSession,
            onlyFeedIDs: [feed.persistentModelID]
        )

        XCTAssertTrue(requested(url))
    }

    func testFailureRecordsTheAttemptAndSuccessClearsTheCount() async throws {
        let url = "https://flaky.example.com/rss.xml"
        try addFeed(url, status: 500, failures: nil, lastAttempt: nil)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        var feed = try storedFeed(url)
        XCTAssertNotNil(feed.lastSyncAttempt)
        XCTAssertEqual(feed.consecutiveSyncFailureCount, 1)

        MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:],
            data: Data("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>T</title><item><title>A</title><link>https://e.com/a</link><guid>a</guid></item></channel></rss>".utf8),
            redirectURL: nil
        )
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        feed = try storedFeed(url)
        XCTAssertEqual(feed.consecutiveSyncFailureCount, 0)
        XCTAssertNil(feed.lastSyncError)
    }
}
