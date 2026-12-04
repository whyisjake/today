//
//  FeedHealthTests.swift
//  TodayTests
//
//  U9 of the periodic-sync plan: feeds that keep failing move to a "Not Responding" group in
//  the Feeds list instead of being silently skipped by backoff.
//
//  The state is derived from `consecutiveSyncFailureCount`, never stored, and is kept apart
//  from `isActive` — OPML sync owns that flag.
//

import XCTest
import SwiftData
@testable import Today

final class FeedHealthTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!

    private static let rssBody = """
    <?xml version="1.0"?>
    <rss version="2.0"><channel><title>T</title>
    <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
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
    }

    override func tearDownWithError() throws {
        MockURLProtocol.mockResponses.removeAll()
        UserDefaults.standard.removeObject(forKey: "com.today.lastGlobalSyncDate")
        mockSession = nil
        container = nil
        try super.tearDownWithError()
    }

    func testThresholdDecidesNotResponding() {
        let feed = Feed(title: "F", url: "https://f.example.com/rss.xml")
        XCTAssertFalse(feed.isNotResponding, "nil count: healthy")

        feed.consecutiveSyncFailureCount = Feed.notRespondingThreshold - 1
        XCTAssertFalse(feed.isNotResponding)

        feed.consecutiveSyncFailureCount = Feed.notRespondingThreshold
        XCTAssertTrue(feed.isNotResponding)
    }

    func testOneSuccessMovesAFeedBack() async throws {
        let url = "https://recovered.example.com/rss.xml"
        try makeFeed(url: url, failures: Feed.notRespondingThreshold)
        XCTAssertTrue(try fetch(url).isNotResponding)

        registerResponse(url: url)
        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        let feed = try fetch(url)
        XCTAssertFalse(feed.isNotResponding)
        XCTAssertNil(feed.lastSyncError)
    }

    /// A failing OPML-managed feed lands in the group but stays active — health must never
    /// touch the flag OPML sync owns.
    func testFailingOPMLFeedStaysActive() async throws {
        let url = "https://opml-dead.example.com/rss.xml" // unmapped → 404
        try makeFeed(url: url, failures: Feed.notRespondingThreshold - 1)
        let context = ModelContext(container)
        let stored = try fetch(url, in: context)
        stored.opmlSubscriptionURL = "https://example.com/list.opml"
        try context.save()

        await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        let reloaded = try fetch(url)
        XCTAssertTrue(reloaded.isNotResponding)
        XCTAssertTrue(reloaded.isActive)
    }

    /// "Retry Now" fetches only the chosen feed.
    func testRetryTouchesOnlyTheChosenFeeds() async throws {
        let retryURL = "https://retry.example.com/rss.xml"
        let otherURL = "https://other.example.com/rss.xml"
        let retry = try makeFeed(url: retryURL, failures: Feed.notRespondingThreshold)
        try makeFeed(url: otherURL)
        registerResponse(url: retryURL)
        registerResponse(url: otherURL)

        let outcome = await BackgroundFeedSync.syncAllFeeds(
            container: container,
            session: mockSession,
            onlyFeedIDs: [retry.persistentModelID]
        )

        XCTAssertEqual(outcome.attempted, 1)
        XCTAssertFalse(try fetch(retryURL).isNotResponding)
        XCTAssertNil(try fetch(otherURL).lastSyncAttempt, "the other feed was not fetched")
    }

    // MARK: - Helpers

    @discardableResult
    private func makeFeed(url: String, failures: Int = 0) throws -> Feed {
        let context = ModelContext(container)
        let feed = Feed(title: "Feed", url: url, category: "Tech")
        feed.consecutiveSyncFailureCount = failures
        if failures > 0 { feed.lastSyncError = "boom" }
        context.insert(feed)
        try context.save()
        return feed
    }

    private func registerResponse(url: String) {
        MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: Data(Self.rssBody.utf8), redirectURL: nil
        )
    }

    private func fetch(_ url: String, in context: ModelContext? = nil) throws -> Feed {
        let context = context ?? ModelContext(container)
        return try XCTUnwrap(
            try context.fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url })).first
        )
    }
}
