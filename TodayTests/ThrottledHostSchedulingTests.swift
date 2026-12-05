//
//  ThrottledHostSchedulingTests.swift
//  TodayTests
//
//  `HostThrottle` spaces Reddit requests two seconds apart, and it waits inside the fetch —
//  so each waiting Reddit request occupies one of the sync's five slots. With several Reddit
//  feeds at the head of the queue, every slot was a Reddit request waiting its turn and every
//  other host stalled behind them.
//
//  The scheduler now allows one request in flight per throttled host.
//

import XCTest
import SwiftData
@testable import Today

final class ThrottledHostSchedulingTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!

    private static let rssBody = """
    <?xml version="1.0"?>
    <rss version="2.0"><channel><title>T</title>
    <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
    </channel></rss>
    """

    override func setUp() async throws {
        try await super.setUp()
        await HostThrottle.shared.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)

        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.mockResponses.removeAll()
        await HostThrottle.shared.reset()
        mockSession = nil
        container = nil
        try await super.tearDown()
    }

    /// Four Reddit feeds first in the queue, then five ordinary feeds at 300 ms each.
    /// Before: four slots held by Reddit waits, the five ordinary feeds trickled through the
    /// one remaining slot (~1.5 s). Now: Reddit holds one slot, the rest finish in ~0.6 s.
    func testThrottledHostDoesNotStarveOtherHosts() async throws {
        var requests: [FeedFetchRequest] = []
        for index in 0..<4 {
            requests.append(try request(url: "https://www.reddit.com/r/sub\(index).rss", delay: 0))
        }
        for index in 0..<5 {
            requests.append(try request(url: "https://site\(index).example.com/rss.xml", delay: 0.3))
        }

        let start = Date()
        let finishTimes = FinishTimes()
        let urlsByID = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, $0.url) })

        await BackgroundFeedSync.forEachFetchResult(requests: requests, session: mockSession) { result in
            if case .success(let data) = result, let url = urlsByID[data.feedID] {
                finishTimes.record(url, Date().timeIntervalSince(start))
            }
        }

        let ordinary = finishTimes.values(where: { !$0.contains("reddit.com") })
        XCTAssertEqual(ordinary.count, 5)
        XCTAssertLessThan(
            ordinary.max() ?? .infinity, 1.0,
            "ordinary feeds must not queue behind Reddit's throttle"
        )

        let reddit = finishTimes.values(where: { $0.contains("reddit.com") }).sorted()
        XCTAssertEqual(reddit.count, 4, "every Reddit feed is still fetched")
        XCTAssertGreaterThan(reddit.last ?? 0, 5.0, "and still paced two seconds apart")
    }

    /// A stored `.json` Reddit feed is repointed before planning, so the same pass fetches
    /// the `.rss` endpoint — not the blocked `.json` one — and the feed never records a 403.
    func testSyncRepointsRedditJSONFeedBeforeFetching() async throws {
        let jsonURL = "https://www.reddit.com/r/swift/.json"
        let rssURL = "https://www.reddit.com/r/swift.rss"
        MockURLProtocol.mockResponses[URL(string: jsonURL)!] = MockURLProtocol.MockResponse(
            statusCode: 403, headers: [:], data: Data(), redirectURL: nil
        )
        MockURLProtocol.mockResponses[URL(string: rssURL)!] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: Data(Self.rssBody.utf8), redirectURL: nil
        )
        let context = ModelContext(container)
        let feed = Feed(title: "r/swift", url: jsonURL, category: "Reddit")
        feed.consecutiveSyncFailureCount = 3
        feed.lastSyncAttempt = Date()
        context.insert(feed)
        try context.save()

        let outcome = await BackgroundFeedSync.syncAllFeeds(
            container: container, policy: .automatic, session: mockSession
        )

        XCTAssertEqual(outcome.attempted, 1, "repointing clears the backoff, so the feed is due")
        let reloaded = try XCTUnwrap(try ModelContext(container).fetch(FetchDescriptor<Feed>()).first)
        XCTAssertEqual(reloaded.url, rssURL)
        XCTAssertEqual(reloaded.consecutiveSyncFailureCount ?? 0, 0)
        XCTAssertGreaterThan(try ModelContext(container).fetchCount(FetchDescriptor<Article>()), 0)
    }

    // MARK: - Helpers

    private func request(url: String, delay: TimeInterval) throws -> FeedFetchRequest {
        var response = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: Data(Self.rssBody.utf8), redirectURL: nil
        )
        response.delay = delay
        MockURLProtocol.mockResponses[URL(string: url)!] = response

        let context = ModelContext(container)
        let feed = Feed(title: "Feed", url: url, category: "Tech")
        context.insert(feed)
        try context.save()
        return FeedFetchRequest(id: feed.persistentModelID, url: url, lastModified: nil, etag: nil)
    }
}

/// The handle closure runs serially, but on a background executor; a lock keeps the test's
/// reads honest.
private final class FinishTimes: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [String: TimeInterval] = [:]

    func record(_ url: String, _ time: TimeInterval) {
        lock.lock(); times[url] = time; lock.unlock()
    }

    func values(where include: (String) -> Bool) -> [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return times.filter { include($0.key) }.map(\.value)
    }
}
