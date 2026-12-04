//
//  SyncStreamingTests.swift
//  TodayTests
//
//  U3 of the periodic-sync plan: sync commits each feed as it arrives instead of fetching
//  everything first. Before this, nothing reached the store — and so nothing reached the
//  list — until the slowest feed had answered, which at a few hundred feeds meant a minute
//  or more of nothing after launch.
//
//  The user chose live updates over an "N new" affordance, so feeds with new articles are
//  saved immediately; feeds that changed nothing visible (304s, no new items) are coalesced
//  so they do not each trigger an @Query invalidation.
//

import XCTest
import SwiftData
@testable import Today

final class SyncStreamingTests: XCTestCase {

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

    /// The headline behaviour: fast feeds are in the store while a slow one is outstanding.
    func testFastFeedsArePersistedBeforeTheSlowFeedResponds() async throws {
        for index in 0..<9 {
            try registerFeed(url: "https://fast\(index).example.com/rss.xml", delay: 0)
        }
        try registerFeed(url: "https://slow.example.com/rss.xml", delay: 3)

        let session = mockSession!
        let container = container!
        let pass = Task { await BackgroundFeedSync.syncAllFeeds(container: container, session: session) }

        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(
            try articleCount(), 18,
            "the nine fast feeds must be saved while the slow one is still in flight"
        )

        let outcome = await pass.value
        XCTAssertEqual(outcome.committed, 10)
        XCTAssertFalse(outcome.cancelled)
        XCTAssertEqual(try articleCount(), 20)
    }

    /// 40 feeds that all answer 304 change nothing visible, so they must be coalesced.
    func testUnchangedFeedsShareSaves() async throws {
        let feedCount = 40
        for index in 0..<feedCount {
            let url = "https://unchanged\(index).example.com/rss.xml"
            MockURLProtocol.mockResponses[URL(string: url)!] = MockURLProtocol.MockResponse(
                statusCode: 304, headers: [:], data: nil, redirectURL: nil
            )
            try makeFeed(url: url)
        }

        let saves = SaveCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: nil
        ) { _ in saves.increment() }
        defer { NotificationCenter.default.removeObserver(observer) }

        let outcome = await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)

        XCTAssertEqual(outcome.committed, feedCount)
        let ceiling = Int((Double(feedCount) / Double(BackgroundFeedSync.coalescedSaveBatch)).rounded(.up)) + 1
        XCTAssertLessThanOrEqual(saves.value, ceiling, "one save per 304 is what this unit removes")
        XCTAssertNotNil(UserDefaults.standard.object(forKey: syncDateKey), "304s are successes")
    }

    /// Failures are recorded through the same writer and still persist when coalesced.
    func testFailuresAreRecordedInTheStream() async throws {
        try registerFeed(url: "https://ok.example.com/rss.xml", delay: 0)
        try makeFeed(url: "https://missing.example.com/rss.xml") // unmapped → 404

        let outcome = await BackgroundFeedSync.syncAllFeeds(container: container, session: mockSession)
        XCTAssertEqual(outcome.failed, 1)

        let context = ModelContext(container)
        let url = "https://missing.example.com/rss.xml"
        let missing = try XCTUnwrap(
            try context.fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url })).first
        )
        XCTAssertEqual(missing.consecutiveSyncFailureCount, 1)
        XCTAssertNotNil(missing.lastSyncError)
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
        try makeFeed(url: url)
    }

    private func articleCount() throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Article>())
    }
}

/// The didSave observer block is @Sendable, so it cannot mutate a captured var.
private final class SaveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
