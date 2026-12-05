//
//  SyncHTTPStatusTests.swift
//  TodayTests
//
//  The fetch phase reports HTTP error statuses as such, and sends Reddit's required
//  User-Agent on `.rss` feeds as well as `.json` ones.
//
//  On a device sync, 19 of 54 feeds failed with "Failed to parse feed". All were Reddit
//  `.rss` feeds and Reddit was refusing the requests (429, 403, and a 404 whose body is a
//  well-formed, empty Atom feed). The fetch handed those error bodies to the parsers.
//
//  `ConditionalHTTPClient` now throws `HTTPError.unexpectedStatus` for any non-2xx, so the
//  failure message names the status. The exact wording belongs to `HTTPError`; these tests
//  pin only that the status is in it.
//

import XCTest
import SwiftData
@testable import Today

final class SyncHTTPStatusTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        // The 429 below penalises reddit.com in the shared throttle; start and end clean.
        await HostThrottle.shared.reset()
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

    override func tearDown() async throws {
        MockURLProtocol.mockResponses.removeAll()
        MockURLProtocol.userAgents.removeAll()
        MockURLProtocol.resetCounters()
        await HostThrottle.shared.reset()
        mockSession = nil
        container = nil
        try await super.tearDown()
    }

    /// The failure messages, each reduced to whether it names its expected status.
    private func assertStatuses(_ results: FetchPhaseResults, _ codes: [Int], line: UInt = #line) {
        XCTAssertEqual(results.failures.count, codes.count, line: line)
        for code in codes {
            XCTAssertTrue(
                results.failures.contains { $0.message.contains(String(code)) },
                "no failure names \(code): \(results.failures.map(\.message))",
                line: line
            )
        }
    }

    private static let rssBody = """
    <?xml version="1.0"?>
    <rss version="2.0"><channel><title>T</title>
    <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
    </channel></rss>
    """

    /// Reddit's 404 for an unknown subreddit: valid Atom, no entries.
    private static let redditNotFoundBody = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom"><title>Not Found</title></feed>
    """

    private func request(_ urlString: String, status: Int, body: String) throws -> FeedFetchRequest {
        MockURLProtocol.mockResponses[URL(string: urlString)!] = MockURLProtocol.MockResponse(
            statusCode: status, headers: [:], data: Data(body.utf8), redirectURL: nil
        )
        let context = ModelContext(container)
        let feed = Feed(title: "F", url: urlString, category: "Tech")
        context.insert(feed)
        try context.save()
        return FeedFetchRequest(id: feed.persistentModelID, url: urlString, lastModified: nil, etag: nil)
    }

    private func run(_ requests: [FeedFetchRequest]) async throws -> FetchPhaseResults {
        await BackgroundFeedSync.parseAllFeedsInBackground(
            requests: requests, session: try XCTUnwrap(mockSession)
        )
    }

    func testRateLimitedFeedReportsTheStatus() async throws {
        let results = try await run([
            request("https://www.reddit.com/r/swift.rss", status: 429, body: "<html>Too Many Requests</html>")
        ])
        XCTAssertTrue(results.parsed.isEmpty)
        assertStatuses(results, [429])
    }

    func testWellFormedErrorBodyIsNotParsed() async throws {
        let results = try await run([
            request("https://www.reddit.com/r/missing.rss", status: 404, body: Self.redditNotFoundBody)
        ])
        XCTAssertTrue(results.parsed.isEmpty, "the error body must not be parsed as an empty feed")
        assertStatuses(results, [404])
    }

    func testErrorStatusIsReportedOnTheJSONPaths() async throws {
        let results = try await run([
            request("https://www.reddit.com/r/swift.json", status: 403, body: "{}"),
            request("https://example.com/feed.json", status: 500, body: "{}"),
        ])
        assertStatuses(results, [403, 500])
    }

    func testSuccessfulFeedStillParses() async throws {
        let results = try await run([request("https://example.com/rss.xml", status: 200, body: Self.rssBody)])
        XCTAssertTrue(results.failures.isEmpty)
        XCTAssertEqual(results.parsed.first?.articles.count, 1)
    }

    func testRedditRSSFeedSendsTheRedditUserAgent() async throws {
        let reddit = "https://www.reddit.com/r/swift.rss"
        let other = "https://example.com/rss.xml"
        _ = try await run([
            request(reddit, status: 200, body: Self.rssBody),
            request(other, status: 200, body: Self.rssBody),
        ])
        XCTAssertEqual(MockURLProtocol.userAgents[URL(string: reddit)!], BackgroundFeedSync.redditUserAgent)
        XCTAssertNotEqual(MockURLProtocol.userAgents[URL(string: other)!], BackgroundFeedSync.redditUserAgent)
    }

    func testRedditHostMatching() {
        XCTAssertTrue(BackgroundFeedSync.isRedditURL(URL(string: "https://www.reddit.com/r/a.rss")!))
        XCTAssertTrue(BackgroundFeedSync.isRedditURL(URL(string: "https://reddit.com/r/a.rss")!))
        XCTAssertFalse(BackgroundFeedSync.isRedditURL(URL(string: "https://notreddit.com/r/a.rss")!))
        XCTAssertFalse(BackgroundFeedSync.isRedditURL(URL(string: "https://example.com/reddit.com")!))
    }
}
