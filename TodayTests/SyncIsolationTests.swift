//
//  SyncIsolationTests.swift
//  TodayTests
//
//  Where sync parsing runs, and that moving it did not change what it produces.
//
//  The app module builds with SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so an unannotated
//  parser is main-actor isolated. Called from the `@concurrent` sync pipeline it hops to the
//  main actor and parses there, and nothing at the call site shows it: the pipeline's own
//  entry asserts pass, because the pipeline is off-main. The catch-up baseline measured
//  42 of 42 `sync-feed-parse` intervals on the main thread that way.
//
//  Three kinds of test here:
//
//  1. Stall tests. A heartbeat ticks on the main queue while the pipeline parses a body big
//     enough to take a measurable time. If the parse runs on the main thread the heartbeat
//     stops for the length of the parse. These fail softly, with numbers.
//  2. Guard tests. The pipeline sets a task-local marker, and each parser entry and
//     `Texturizer.texturize` assert in DEBUG that they are off-main while it is set. A
//     main-actor parser called under the marker traps, so those tests fail by crashing.
//  3. Characterization tests. Parsed output is pinned by digest, captured before any
//     isolation change, so "moved off the main actor" cannot quietly become "parses
//     differently".
//

import XCTest
import SwiftData
import CryptoKit
@testable import Today

final class SyncIsolationTests: XCTestCase {

    private var mockSession: URLSession!
    private var container: ModelContainer!
    private let syncDateKey = "com.today.lastGlobalSyncDate"
    private var savedSyncDate: Any?

    /// Several tests here fetch Reddit URLs, which `HostThrottle` spaces two seconds apart
    /// across the whole process. Start each test with a clear throttle, so a Reddit request
    /// left over from an earlier test cannot delay this one's and break its overlap checks.
    override func setUp() async throws {
        try await super.setUp()
        await HostThrottle.shared.reset()
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)
        MockURLProtocol.resetCounters()

        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        savedSyncDate = UserDefaults.standard.object(forKey: syncDateKey)
    }

    override func tearDownWithError() throws {
        MockURLProtocol.mockResponses.removeAll()
        MockURLProtocol.resetCounters()
        // syncAllFeeds writes the global sync date. Put back whatever was there.
        if let savedSyncDate {
            UserDefaults.standard.set(savedSyncDate, forKey: syncDateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: syncDateKey)
        }
        mockSession = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Main-thread heartbeat

    /// Ticks on the main queue and reports the longest silence inside a window.
    ///
    /// A dispatch timer does not queue missed fires, so a main thread blocked for 400ms shows
    /// up as one 400ms gap between two ticks, which is the thing being measured.
    private final class MainHeartbeat: @unchecked Sendable {
        private let lock = NSLock()
        private var ticks: [UInt64] = []
        private let timer: DispatchSourceTimer

        init() {
            timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
        }

        private func tick() {
            let now = DispatchTime.now().uptimeNanoseconds
            lock.lock()
            ticks.append(now)
            lock.unlock()
        }

        func tickCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return ticks.count
        }

        func cancel() { timer.cancel() }

        /// Longest gap between consecutive ticks inside `start...end`, counting the window
        /// edges as ticks. A main thread blocked for the whole window reports the window.
        func longestGap(from start: UInt64, to end: UInt64) -> TimeInterval {
            lock.lock()
            let inside = ticks.filter { $0 > start && $0 < end }
            lock.unlock()
            let points = [start] + inside + [end]
            let longest = zip(points, points.dropFirst()).map { $1 - $0 }.max() ?? 0
            return TimeInterval(longest) / 1e9
        }
    }

    private struct StallReading {
        let duration: TimeInterval
        let longestMainGap: TimeInterval
    }

    /// Runs `work` and reports how long it took and the longest main-thread silence meanwhile.
    private func measureMainStall(
        _ work: @Sendable () async throws -> Void
    ) async throws -> StallReading {
        let heartbeat = MainHeartbeat()
        defer { heartbeat.cancel() }

        // Let the main queue settle and prove the heartbeat is alive before measuring. A
        // heartbeat that never ticked would read as a stall whatever the work did.
        var waited = 0
        while heartbeat.tickCount() < 10 && waited < 200 {
            try await Task.sleep(for: .milliseconds(5))
            waited += 1
        }
        XCTAssertGreaterThanOrEqual(heartbeat.tickCount(), 10, "main-queue heartbeat never started")

        let start = DispatchTime.now().uptimeNanoseconds
        try await work()
        let end = DispatchTime.now().uptimeNanoseconds

        return StallReading(
            duration: TimeInterval(end - start) / 1e9,
            longestMainGap: heartbeat.longestGap(from: start, to: end)
        )
    }

    /// The plan's pass signal: the longest main-thread gap is under half the work's duration.
    /// A parse on the main thread blocks it for essentially the whole duration.
    private func assertDidNotStallMain(
        _ reading: StallReading,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let summary = String(
            format: "%@: took %.0fms, longest main-thread gap %.0fms",
            what, reading.duration * 1000, reading.longestMainGap * 1000
        )
        print("🧪 [SyncIsolation] \(summary)")
        // A body that parses too fast cannot tell the two cases apart. Fail loudly rather
        // than pass for the wrong reason.
        XCTAssertGreaterThan(
            reading.duration, 0.15,
            "fixture too small to measure a stall — \(summary)", file: file, line: line
        )
        XCTAssertLessThan(
            reading.longestMainGap, reading.duration / 2,
            "the main thread was blocked for most of the parse — \(summary)", file: file, line: line
        )
    }

    // MARK: - Large bodies for the stall tests

    /// Text with enough quotes, dashes and entities to make `texturize` do real work.
    private static func busyParagraph(_ seed: Int) -> String {
        """
        "Item \(seed)" isn't the '\(seed % 90 + 10)s -- it's a 9x\(seed % 9 + 1) grid... \
        she said 'don't' &amp; left 'til noon. The 6' 2" frame -- "quoted" -- cost \
        &#8216;about&#8217; $\(seed).50 (tm) and 'twas fine. Read on---or don't.
        """
    }

    private static func largeRSSBody(items: Int) -> Data {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
        <channel><title>Large "Feed"</title><description>A big one -- for stall tests</description>
        """
        for index in 0..<items {
            let paragraphs = (0..<6).map { "<p>\(busyParagraph(index * 7 + $0))</p>" }.joined()
            xml += """
            <item><title>\(busyParagraph(index))</title>
            <link>https://example.com/large/\(index)</link><guid>large-\(index)</guid>
            <pubDate>Mon, 02 Nov 2026 10:00:00 +0000</pubDate>
            <description><![CDATA[\(paragraphs)]]></description>
            <content:encoded><![CDATA[\(paragraphs)<pre>"raw" -- code</pre>\(paragraphs)]]></content:encoded>
            </item>
            """
        }
        xml += "</channel></rss>"
        return Data(xml.utf8)
    }

    private static func largeJSONFeedBody(items: Int) -> Data {
        let entries: [[String: Any]] = (0..<items).map { index in
            let paragraphs = (0..<12).map { "<p>\(busyParagraph(index * 5 + $0))</p>" }.joined()
            return [
                "id": "json-\(index)",
                "url": "https://example.com/json/\(index)",
                "title": busyParagraph(index),
                "summary": busyParagraph(index + 1),
                "content_html": paragraphs,
                "date_published": "2026-11-02T10:00:00Z"
            ]
        }
        let feed: [String: Any] = [
            "version": "https://jsonfeed.org/version/1.1",
            "title": "Large JSON Feed",
            "items": entries
        ]
        return try! JSONSerialization.data(withJSONObject: feed)
    }

    private static func largeRedditBody(posts: Int) -> Data {
        let children: [[String: Any]] = (0..<posts).map { index in
            let title = (0..<40).map { busyParagraph(index + $0) }.joined(separator: " ")
            return [
                "kind": "t3",
                "data": [
                    "id": "p\(index)",
                    "title": title,
                    "author": "user\(index)",
                    "subreddit": "swift",
                    "permalink": "/r/swift/comments/p\(index)/post/",
                    "created_utc": 1_793_000_000.0 + Double(index),
                    "url": "https://example.com/reddit/\(index)",
                    "selftext": title,
                    "score": index,
                    "num_comments": index % 50
                ] as [String: Any]
            ]
        }
        let listing: [String: Any] = ["kind": "Listing", "data": ["children": children]]
        return try! JSONSerialization.data(withJSONObject: listing)
    }

    private static func largeOPMLBody(feeds: Int) -> Data {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0"><head><title>Large OPML</title></head><body>
        """
        for group in 0..<(feeds / 50) {
            xml += "<outline text=\"Group \(group)\">\n"
            for index in 0..<50 {
                let n = group * 50 + index
                xml += "<outline type=\"rss\" text=\"Feed \(n) & \"friends\"\" "
                    + "title=\"Feed \(n) & \"friends\"\" xmlUrl=\"https://feed\(n).example.com/rss?a=1&b=2\"/>\n"
            }
            xml += "</outline>\n"
        }
        xml += "</body></opml>"
        return Data(xml.utf8)
    }

    // MARK: - Pipeline helpers

    private func register(_ urlString: String, body: Data, delay: TimeInterval = 0) {
        MockURLProtocol.mockResponses[URL(string: urlString)!] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: body, redirectURL: nil, delay: delay
        )
    }

    /// Registers a mock body and returns the request the pipeline would issue for it.
    private func makeRequest(
        _ urlString: String, body: Data, delay: TimeInterval = 0
    ) throws -> FeedFetchRequest {
        register(urlString, body: body, delay: delay)
        let context = ModelContext(container)
        let feed = Feed(title: urlString, url: urlString, category: "Tech")
        context.insert(feed)
        try context.save()
        return FeedFetchRequest(id: feed.persistentModelID, url: urlString, lastModified: nil, etag: nil)
    }

    // MARK: - Stall tests: the pipeline must not parse on the main thread

    func testPipelineParsesLargeRSSBodyWithoutStallingMain() async throws {
        let request = try makeRequest(
            "https://large.example.com/rss.xml", body: Self.largeRSSBody(items: 150)
        )
        let session = try XCTUnwrap(mockSession)
        let parsedCount = Counter()

        let reading = try await measureMainStall {
            let results = await BackgroundFeedSync.parseAllFeedsInBackground(
                requests: [request], session: session
            )
            parsedCount.set(results.parsed.first?.articles.count ?? -1)
        }

        // 150 items are read; the parser keeps the newest `maxArticlesPerParse` of them.
        XCTAssertEqual(
            parsedCount.value, min(150, RSSParser.maxArticlesPerParse),
            "the body must actually have been parsed"
        )
        assertDidNotStallMain(reading, "RSS via parseAllFeedsInBackground")
    }

    func testPipelineParsesLargeJSONFeedBodyWithoutStallingMain() async throws {
        let request = try makeRequest(
            "https://large.example.com/feed.json", body: Self.largeJSONFeedBody(items: 150)
        )
        let session = try XCTUnwrap(mockSession)
        let parsedCount = Counter()

        let reading = try await measureMainStall {
            let results = await BackgroundFeedSync.parseAllFeedsInBackground(
                requests: [request], session: session
            )
            parsedCount.set(results.parsed.first?.articles.count ?? -1)
        }

        XCTAssertEqual(parsedCount.value, 150, "the body must actually have been parsed")
        assertDidNotStallMain(reading, "JSON Feed via parseAllFeedsInBackground")
    }

    func testPipelineParsesLargeRedditBodyWithoutStallingMain() async throws {
        let request = try makeRequest(
            "https://www.reddit.com/r/swift/.json", body: Self.largeRedditBody(posts: 500)
        )
        let session = try XCTUnwrap(mockSession)
        let parsedCount = Counter()

        let reading = try await measureMainStall {
            let results = await BackgroundFeedSync.parseAllFeedsInBackground(
                requests: [request], session: session
            )
            parsedCount.set(results.parsed.first?.articles.count ?? -1)
        }

        XCTAssertEqual(parsedCount.value, 500, "the body must actually have been parsed")
        assertDidNotStallMain(reading, "Reddit JSON via parseAllFeedsInBackground")
    }

    func testOPMLFetchAndParseDoesNotStallMain() async throws {
        let url = "https://opml.example.com/large.opml"
        register(url, body: Self.largeOPMLBody(feeds: 3000))
        let session = try XCTUnwrap(mockSession)
        let snapshot = OPMLSubscriptionManager.SubscriptionSnapshot(
            url: url, title: "Large", defaultCategory: "News", httpLastModified: nil, httpEtag: nil
        )
        let parsedCount = Counter()

        let reading = try await measureMainStall {
            let fetched = try await OPMLSubscriptionManager.fetchAndParse(snapshot, session: session)
            parsedCount.set(fetched.feeds.count)
        }

        XCTAssertEqual(parsedCount.value, 3000, "the body must actually have been parsed")
        assertDidNotStallMain(reading, "OPML via fetchAndParse")
    }

    @concurrent nonisolated private static func texturizeFromConcurrent(_ text: String) async -> String {
        Texturizer.texturize(text)
    }

    func testTexturizeCalledFromConcurrentFunctionDoesNotStallMain() async throws {
        let text = (0..<1500).map { "<p>\(Self.busyParagraph($0))</p>" }.joined()
        let outputLength = Counter()

        let reading = try await measureMainStall {
            outputLength.set(await Self.texturizeFromConcurrent(text).count)
        }

        XCTAssertGreaterThan(outputLength.value, 0)
        assertDidNotStallMain(reading, "Texturizer.texturize from a @concurrent function")
    }

    // MARK: - Parse body thread, read inside the parser

    private struct ConcurrentParse: Sendable {
        let ranOnMain: Bool?
        let succeeded: Bool
        let articles: [String]
    }

    @concurrent nonisolated private static func parseRSSFromConcurrent(_ data: Data) async -> ConcurrentParse {
        let parser = RSSParser()
        let ok = parser.parse(data: data)
        return ConcurrentParse(
            ranOnMain: parser.parseThreadProbe.ranOnMainThread,
            succeeded: ok,
            articles: parser.articles.map(Self.canonical)
        )
    }

    @concurrent nonisolated private static func parseJSONFeedFromConcurrent(_ data: Data) async -> ConcurrentParse {
        let parser = JSONFeedParser()
        let ok = (try? parser.parse(data: data)) ?? false
        return ConcurrentParse(
            ranOnMain: parser.parseThreadProbe.ranOnMainThread,
            succeeded: ok,
            articles: parser.articles.map(Self.canonical)
        )
    }

    @concurrent nonisolated private static func parseRedditFromConcurrent(_ data: Data) async -> ConcurrentParse {
        let parser = RedditJSONParser()
        let posts = (try? parser.parseSubredditFeed(data: data))?.articles
        return ConcurrentParse(
            ranOnMain: parser.parseThreadProbe.ranOnMainThread,
            succeeded: posts != nil,
            articles: (posts ?? []).map { Self.canonical($0.toArticle()) }
        )
    }

    @concurrent nonisolated private static func parseOPMLFromConcurrent(_ data: Data) async -> [OPMLParser.ParsedFeed] {
        (try? OPMLParser().parse(data: data)) ?? []
    }

    func testRSSParserCalledFromConcurrentFunctionParsesOffMain() async {
        let result = await Self.parseRSSFromConcurrent(Data(Self.rssFixture.utf8))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.ranOnMain, false, "RSSParser.parse hopped to the main actor")
        XCTAssertEqual(Self.digest(result.articles), Self.rssGolden, "off-main parse changed the output")
    }

    func testJSONFeedParserCalledFromConcurrentFunctionParsesOffMain() async {
        let result = await Self.parseJSONFeedFromConcurrent(Data(Self.jsonFeedFixture.utf8))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.ranOnMain, false, "JSONFeedParser.parse hopped to the main actor")
        XCTAssertEqual(Self.digest(result.articles), Self.jsonFeedGolden, "off-main parse changed the output")
    }

    func testRedditParserCalledFromConcurrentFunctionParsesOffMain() async {
        let result = await Self.parseRedditFromConcurrent(Data(Self.redditFixture.utf8))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.ranOnMain, false, "RedditJSONParser.parseSubredditFeed hopped to the main actor")
        XCTAssertEqual(Self.digest(result.articles), Self.redditArticlesGolden, "off-main parse changed the output")
    }

    // MARK: - The sync marker and the guard inside the parse

    func testSyncMarkerIsOffByDefault() {
        XCTAssertFalse(SyncIsolation.isSyncPipeline)
        XCTAssertFalse(
            SyncIsolation.isViolation(onMainThread: true),
            "with no marker, a parse on the main thread is the legitimate FeedManager.addFeed case"
        )
    }

    func testGuardTrapsOnlyWhenTheMarkerIsSetAndTheThreadIsMain() {
        SyncIsolation.$isSyncPipeline.withValue(true) {
            XCTAssertTrue(SyncIsolation.isSyncPipeline)
            XCTAssertTrue(SyncIsolation.isViolation(onMainThread: true), "sync work on main is the regression")
            XCTAssertFalse(SyncIsolation.isViolation(onMainThread: false), "sync work off-main is correct")
        }
        XCTAssertFalse(SyncIsolation.isSyncPipeline, "the marker must not outlive its scope")
    }

    private struct MarkerReadings: Sendable {
        let onMainActor: Bool
        let violationOnMainActor: Bool
        let inChildTask: Bool
        let violationOffMain: Bool
    }

    @concurrent nonisolated private static func readMarkerAcrossHops() async -> MarkerReadings {
        await SyncIsolation.$isSyncPipeline.withValue(true) {
            let main = await MainActor.run {
                (SyncIsolation.isSyncPipeline, SyncIsolation.isViolation())
            }
            let child = await withTaskGroup(of: Bool.self) { group in
                group.addTask { SyncIsolation.isSyncPipeline }
                return await group.next() ?? false
            }
            return MarkerReadings(
                onMainActor: main.0,
                violationOnMainActor: main.1,
                inChildTask: child,
                violationOffMain: SyncIsolation.isViolation()
            )
        }
    }

    func testSyncMarkerFollowsTheTaskOntoTheMainActorAndIntoChildTasks() async {
        // This is what makes the guard work. A main-actor parser is reached by an actor hop
        // from the pipeline's task, and the fetches run in task-group children. The marker
        // has to be visible in both places or the assertion inside the parse never fires.
        let readings = await Self.readMarkerAcrossHops()
        XCTAssertTrue(readings.onMainActor, "the marker must survive a hop to the main actor")
        XCTAssertTrue(readings.violationOnMainActor, "sync work that hopped to main must read as a violation")
        XCTAssertTrue(readings.inChildTask, "task-group children must inherit the marker")
        XCTAssertFalse(readings.violationOffMain)
    }

    #if DEBUG
    func testGuardedEntriesRunOffMainUnderTheSyncMarker() async {
        // Each call below runs the guard with the marker set, from a @concurrent function.
        // If any of these types were main-actor again, the call would hop to the main thread
        // with the marker still set and the DEBUG assertion inside it would trap this test.
        let before = SyncIsolation.Site.allCases.map { SyncIsolation.guardedEntries.count($0) }

        let rss = await SyncIsolation.$isSyncPipeline.withValue(true) {
            await Self.parseRSSFromConcurrent(Data(Self.rssFixture.utf8))
        }
        let json = await SyncIsolation.$isSyncPipeline.withValue(true) {
            await Self.parseJSONFeedFromConcurrent(Data(Self.jsonFeedFixture.utf8))
        }
        let reddit = await SyncIsolation.$isSyncPipeline.withValue(true) {
            await Self.parseRedditFromConcurrent(Data(Self.redditFixture.utf8))
        }
        let opml = await SyncIsolation.$isSyncPipeline.withValue(true) {
            await Self.parseOPMLFromConcurrent(Data(Self.opmlFixture.utf8))
        }
        let texturized = await SyncIsolation.$isSyncPipeline.withValue(true) {
            await Self.texturizeFromConcurrent(Self.texturizerInputs[0])
        }

        XCTAssertEqual(rss.ranOnMain, false)
        XCTAssertEqual(json.ranOnMain, false)
        XCTAssertEqual(reddit.ranOnMain, false)
        XCTAssertEqual(Self.digest(rss.articles), Self.rssGolden, "the marker must not change the output")
        XCTAssertEqual(Self.digest(json.articles), Self.jsonFeedGolden)
        XCTAssertEqual(Self.digest(reddit.articles), Self.redditArticlesGolden)
        XCTAssertEqual(opml.count, 5)
        XCTAssertEqual(texturized, Texturizer.texturize(Self.texturizerInputs[0]))

        for (site, earlier) in zip(SyncIsolation.Site.allCases, before) {
            XCTAssertGreaterThan(
                SyncIsolation.guardedEntries.count(site), earlier,
                "\(site.rawValue) did not run its guard under the sync marker"
            )
        }
    }

    // MARK: - The real pipeline sets the marker

    func testSyncAllFeedsParsesEveryFeedKindUnderTheMarkerAndStoresTheParsedOutput() async throws {
        let rssURL = "https://marker.example.com/rss.xml"
        let jsonURL = "https://marker.example.com/feed.json"
        let brokenURL = "https://marker.example.com/broken.xml"
        _ = try makeRequest(rssURL, body: Data(Self.rssFixture.utf8))
        _ = try makeRequest(jsonURL, body: Data(Self.jsonFeedFixture.utf8))
        _ = try makeRequest(brokenURL, body: Data("<rss><channel><item><title>cut off".utf8))

        // No Reddit `.json` feed: `syncAllFeeds` repoints those to `.rss` before fetching
        // (Reddit refuses unauthenticated JSON), so the sync no longer reaches
        // RedditJSONParser. Its isolation is covered through `parseAllFeedsInBackground` and
        // `parseRedditFromConcurrent` above.
        let guarded: [SyncIsolation.Site] = [.rssParser, .jsonFeedParser, .texturizer]
        let before = guarded.map { SyncIsolation.guardedEntries.count($0) }

        // Runs with the marker set by `syncAllFeeds` itself. A parser that hopped to the main
        // actor would trap here, inside the parse.
        await BackgroundFeedSync.syncAllFeeds(container: container, session: try XCTUnwrap(mockSession))

        for (site, earlier) in zip(guarded, before) {
            XCTAssertGreaterThan(
                SyncIsolation.guardedEntries.count(site), earlier,
                "syncAllFeeds did not reach \(site.rawValue) with the sync marker set"
            )
        }
        XCTAssertFalse(SyncIsolation.isSyncPipeline, "the marker must not leak out of the sync")

        // What was stored is what the parsers produce when called directly.
        let context = ModelContext(container)
        let stored = try context.fetch(FetchDescriptor<Article>())
        XCTAssertEqual(stored.count, 9, "6 RSS + 3 JSON Feed; the broken feed adds none")

        let direct = RSSParser()
        XCTAssertTrue(direct.parse(data: Data(Self.rssFixture.utf8)))
        let expected = try XCTUnwrap(direct.articles.first { $0.guid == "guid-one" })
        let storedOne = try XCTUnwrap(stored.first { $0.guid == "guid-one" })
        XCTAssertEqual(storedOne.title, expected.title)
        XCTAssertEqual(storedOne.articleDescription, expected.description)
        XCTAssertEqual(storedOne.contentEncoded, expected.contentEncoded)
        XCTAssertEqual(storedOne.publishedDate, expected.publishedDate)

        // The malformed feed is a per-feed failure, not a trap and not a lost sync.
        let feeds = try context.fetch(FetchDescriptor<Feed>())
        let broken = try XCTUnwrap(feeds.first { $0.url == brokenURL })
        XCTAssertNotNil(broken.lastSyncError)
        XCTAssertNil(try XCTUnwrap(feeds.first { $0.url == rssURL }).lastSyncError)
    }

    func testOPMLFetchAndParseRunsTheParserUnderTheMarker() async throws {
        let url = "https://opml.example.com/marker.opml"
        register(url, body: Data(Self.opmlFixture.utf8))
        let snapshot = OPMLSubscriptionManager.SubscriptionSnapshot(
            url: url, title: "Marker", defaultCategory: "News", httpLastModified: nil, httpEtag: nil
        )
        let before = SyncIsolation.guardedEntries.count(.opmlParser)

        let fetched = try await OPMLSubscriptionManager.fetchAndParse(
            snapshot, session: try XCTUnwrap(mockSession)
        )

        XCTAssertTrue(fetched.wasModified)
        XCTAssertEqual(fetched.feeds.count, 5)
        XCTAssertEqual(fetched.opmlTitle, "My \"Subscriptions\"")
        XCTAssertGreaterThan(
            SyncIsolation.guardedEntries.count(.opmlParser), before,
            "fetchAndParse did not reach OPMLParser.parse with the sync marker set"
        )
    }
    #endif

    func testOPMLFetchAndParseThrowsOnAnHTMLBodyWithoutTrapping() async throws {
        let url = "https://opml.example.com/login.opml"
        register(url, body: Data("<!DOCTYPE html><html><body>Sign in</body></html>".utf8))
        let snapshot = OPMLSubscriptionManager.SubscriptionSnapshot(
            url: url, title: "HTML", defaultCategory: "News", httpLastModified: nil, httpEtag: nil
        )

        do {
            _ = try await OPMLSubscriptionManager.fetchAndParse(snapshot, session: try XCTUnwrap(mockSession))
            XCTFail("an HTML body is not OPML")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTML page"), "\(error.localizedDescription)")
        }
    }

    // MARK: - Characterization: output is byte-identical to the pre-change parsers
    //
    // The golden digests below were captured from the parsers while they were still
    // main-actor isolated (commit 03bfb65), before any annotation changed. These run on the
    // main thread with no sync marker set, which is also the `FeedManager.addFeed` case: a
    // parser called from the main actor returns its normal result and does not trap.

    func testRSSOutputMatchesPreChangeGolden() {
        XCTAssertTrue(Thread.isMainThread)
        let parser = RSSParser()
        XCTAssertTrue(parser.parse(data: Data(Self.rssFixture.utf8)))
        XCTAssertEqual(parser.parseThreadProbe.ranOnMainThread, true, "a main-actor caller parses on main")
        XCTAssertEqual(parser.articles.count, 6)
        let feedLevel = [
            parser.feedTitle, parser.feedDescription, parser.feedImageUrl,
            parser.cloudDomain ?? "∅", parser.cloudPort.map(String.init) ?? "∅",
            parser.cloudPath ?? "∅", parser.cloudRegisterProcedure ?? "∅", parser.cloudProtocol ?? "∅"
        ].joined(separator: "\u{1F}")
        XCTAssertEqual(Self.digest([feedLevel]), Self.rssFeedLevelGolden)
        XCTAssertEqual(Self.digest(parser.articles.map(Self.canonical)), Self.rssGolden)
    }

    func testAtomOutputMatchesPreChangeGolden() {
        let parser = RSSParser()
        XCTAssertTrue(parser.parse(data: Data(Self.atomFixture.utf8)))
        XCTAssertEqual(parser.articles.count, 2)
        XCTAssertEqual(
            Self.digest([parser.feedTitle, parser.feedDescription] + parser.articles.map(Self.canonical)),
            Self.atomGolden
        )
    }

    func testJSONFeedOutputMatchesPreChangeGolden() throws {
        let parser = JSONFeedParser()
        XCTAssertTrue(try parser.parse(data: Data(Self.jsonFeedFixture.utf8)))
        XCTAssertEqual(parser.articles.count, 3)
        XCTAssertEqual(
            Self.digest([parser.feedTitle, parser.feedDescription]), Self.jsonFeedLevelGolden
        )
        XCTAssertEqual(Self.digest(parser.articles.map(Self.canonical)), Self.jsonFeedGolden)
    }

    func testRedditOutputMatchesPreChangeGolden() throws {
        let parser = RedditJSONParser()
        let parsed = try parser.parseSubredditFeed(data: Data(Self.redditFixture.utf8))
        XCTAssertEqual(parsed.articles.count, 3)
        let posts = parsed.articles.map { post -> String in
            let gallery = post.galleryImages.map {
                "\($0.url)|\($0.videoUrl ?? "∅")|\($0.width)x\($0.height)|\($0.isAnimated)"
            }.joined(separator: ",")
            return [
                post.id, post.title, post.author, post.subreddit, post.url, post.permalink,
                post.commentsUrl, post.selftext ?? "∅", post.selftextHtml ?? "∅",
                String(post.score), String(post.numComments),
                String(post.createdUtc.timeIntervalSince1970), post.imageUrl ?? "∅", gallery,
                post.mediaEmbedHtml ?? "∅", post.mediaEmbedWidth.map(String.init) ?? "∅",
                post.mediaEmbedHeight.map(String.init) ?? "∅"
            ].joined(separator: "\u{1F}")
        }
        XCTAssertEqual(
            Self.digest([parsed.feedTitle, parsed.feedDescription] + posts), Self.redditPostsGolden
        )
        XCTAssertEqual(
            Self.digest(parsed.articles.map { Self.canonical($0.toArticle()) }), Self.redditArticlesGolden
        )
    }

    @MainActor func testRedditCommentsOutputMatchesPreChangeGolden() throws {
        // `parsePostWithComments` is the view-side entry (`RedditPostView`). It is not on the
        // sync path, but it shares the parser type, so it is pinned too.
        let parser = RedditJSONParser()
        let parsed = try parser.parsePostWithComments(data: Data(Self.redditCommentsFixture.utf8))
        func flatten(_ comments: [RedditComment]) -> [String] {
            comments.flatMap { comment -> [String] in
                [[
                    comment.id, comment.author, comment.body, comment.decodedBody,
                    comment.bodyHtml ?? "∅", String(comment.score),
                    String(comment.createdUtc.timeIntervalSince1970), String(comment.depth),
                    String(comment.isOP)
                ].joined(separator: "\u{1F}")] + flatten(comment.replies)
            }
        }
        let flat = flatten(parsed.comments)
        XCTAssertEqual(flat.count, 3, "AutoModerator is filtered, the nested reply is kept")
        XCTAssertEqual(Self.digest([parsed.post.id, parsed.post.title] + flat), Self.redditCommentsGolden)
        // `timeAgo` is view-side and main-actor; it must still be reachable from here.
        XCTAssertFalse(parsed.comments[0].timeAgo.isEmpty)
    }

    func testOPMLOutputMatchesPreChangeGolden() throws {
        let parser = OPMLParser()
        let feeds = try parser.parse(data: Data(Self.opmlFixture.utf8))
        XCTAssertEqual(feeds.count, 5)
        let lines = feeds.map { [$0.url, $0.title, $0.category].joined(separator: "\u{1F}") }
        XCTAssertEqual(Self.digest([parser.opmlTitle ?? "∅"] + lines), Self.opmlGolden)

        // The string entry point (OPML import in `FeedListView`) must agree with the data one.
        let viaString = try OPMLParser().parse(Self.opmlFixture)
        XCTAssertEqual(viaString, feeds)
    }

    func testTexturizerOutputMatchesPreChangeGolden() {
        let outputs = Self.texturizerInputs.map { Texturizer.texturize($0) }
        XCTAssertEqual(outputs, Self.texturizerInputs.map { $0.texturize() }, "the String extension must agree")
        XCTAssertEqual(Self.digest(outputs), Self.texturizerGolden)
    }

    // MARK: - Error and edge cases, from the main thread with no marker

    func testParsersRejectMalformedInputFromTheMainThreadWithoutTrapping() {
        XCTAssertFalse(RSSParser().parse(data: Data("<rss><channel><item>".utf8)))
        XCTAssertFalse(RSSParser().parse(data: Data()))

        XCTAssertEqual(try? JSONFeedParser().parse(data: Data("not json".utf8)), false)
        XCTAssertEqual(try? JSONFeedParser().parse(data: Data(#"{"version":"1"}"#.utf8)), false)

        XCTAssertThrowsError(try RedditJSONParser().parseSubredditFeed(data: Data("{}".utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "Failed to parse Reddit JSON")
        }
        XCTAssertThrowsError(try RedditJSONParser().parsePostWithComments(data: Data("[]".utf8)))

        XCTAssertThrowsError(try OPMLParser().parse(data: Data("<html><body>nope</body></html>".utf8)))
        XCTAssertThrowsError(try OPMLParser().parse("<opml><body></body></opml>")) { error in
            XCTAssertTrue(error.localizedDescription.contains("No valid feeds"))
        }

        XCTAssertEqual(Texturizer.texturize(""), "")
        XCTAssertEqual("".texturize(), "")
    }

    func testEmptyButValidFeedsParseToNoArticles() throws {
        let rss = RSSParser()
        XCTAssertTrue(rss.parse(data: Data("<rss><channel><title>Empty</title></channel></rss>".utf8)))
        XCTAssertTrue(rss.articles.isEmpty)
        XCTAssertEqual(rss.feedTitle, "Empty")

        let json = JSONFeedParser()
        XCTAssertTrue(try json.parse(data: Data(#"{"version":"https://jsonfeed.org/version/1.1","title":"E"}"#.utf8)))
        XCTAssertTrue(json.articles.isEmpty)

        let reddit = try RedditJSONParser().parseSubredditFeed(data: Data(#"{"data":{"children":[]}}"#.utf8))
        XCTAssertTrue(reddit.articles.isEmpty)
    }

    // MARK: - Concurrent parsing gives the same articles as sequential parsing

    func testFiveLargeFeedsParsedConcurrentlyMatchTheSameFiveParsedOneAtATime() async throws {
        // One of each parser kind, plus repeats, so shared static state in any of them — the
        // Texturizer tables above all — would show up as a difference.
        let bodies: [(String, Data)] = [
            ("https://c0.example.com/rss.xml", Self.largeRSSBody(items: 60)),
            ("https://c1.example.com/feed.json", Self.largeJSONFeedBody(items: 60)),
            ("https://www.reddit.com/r/c2/.json", Self.largeRedditBody(posts: 120)),
            ("https://c3.example.com/rss.xml", Self.largeRSSBody(items: 80)),
            ("https://c4.example.com/feed.json", Self.largeJSONFeedBody(items: 80))
        ]
        // A short response delay holds all five requests open together, so the five parses
        // start close enough to overlap.
        let requests = try bodies.map { try makeRequest($0.0, body: $0.1, delay: 0.1) }
        let session = try XCTUnwrap(mockSession)

        let concurrent = await BackgroundFeedSync.parseAllFeedsInBackground(requests: requests, session: session)
        XCTAssertTrue(concurrent.failures.isEmpty)
        XCTAssertEqual(MockURLProtocol.peakConcurrency(), 5, "the five feeds must genuinely overlap")

        var sequential: [ParsedFeedData] = []
        for request in requests {
            let one = await BackgroundFeedSync.parseAllFeedsInBackground(requests: [request], session: session)
            XCTAssertTrue(one.failures.isEmpty)
            sequential.append(contentsOf: one.parsed)
        }

        XCTAssertEqual(concurrent.parsed.count, 5)
        XCTAssertEqual(sequential.count, 5)
        for request in requests {
            let fromConcurrent = try XCTUnwrap(concurrent.parsed.first { $0.feedID == request.id })
            let fromSequential = try XCTUnwrap(sequential.first { $0.feedID == request.id })
            XCTAssertFalse(fromConcurrent.articles.isEmpty, request.url)
            XCTAssertEqual(
                fromConcurrent.articles.map(Self.canonical),
                fromSequential.articles.map(Self.canonical),
                "concurrent and sequential parses differ for \(request.url)"
            )
        }
    }

    // MARK: - Sync-path helpers must not need the main actor (U3)

    /// Holds the main thread inside a main-queue block until released.
    ///
    /// The stall tests above measure how long main went quiet. These tests ask the opposite
    /// question: with main unavailable, does the work finish at all? A helper that is
    /// main-actor isolated by default cannot, so it waits out the block and the elapsed time
    /// reads as the ceiling rather than as the few milliseconds a mock fetch takes. The
    /// ceiling is why a regression fails with a number instead of hanging the suite.
    private final class MainThreadBlock: @unchecked Sendable {
        static let ceiling: TimeInterval = 3
        private let release = DispatchSemaphore(value: 0)

        /// Returns once the main thread is parked inside the block.
        func hold() async {
            let release = self.release
            await withCheckedContinuation { (parked: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    parked.resume()
                    _ = release.wait(timeout: .now() + Self.ceiling)
                }
            }
        }

        func letGo() { release.signal() }
    }

    /// Runs `work` with the main thread blocked and returns how long it took.
    private func elapsedWithMainBlocked(
        _ work: @Sendable () async throws -> Void
    ) async rethrows -> TimeInterval {
        let block = MainThreadBlock()
        await block.hold()
        defer { block.letGo() }
        let start = DispatchTime.now().uptimeNanoseconds
        try await work()
        return TimeInterval(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    private func assertDidNotWaitForMain(
        _ elapsed: TimeInterval, _ what: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        print("🧪 [SyncIsolation] \(what): \(Int(elapsed * 1000))ms with the main thread blocked")
        XCTAssertLessThan(
            elapsed, MainThreadBlock.ceiling / 2,
            "\(what) waited for the main thread, so something it calls is main-actor isolated",
            file: file, line: line
        )
    }

    private struct FetchReading: Sendable {
        let wasModified: Bool
        let byteCount: Int
        let etag: String?
    }

    @concurrent nonisolated private static func conditionalFetchFromConcurrent(
        _ url: URL, etag: String? = nil, session: URLSession
    ) async throws -> FetchReading {
        let response = try await ConditionalHTTPClient.conditionalFetch(
            url: url, lastModified: nil, etag: etag, session: session
        )
        return FetchReading(
            wasModified: response.wasModified,
            byteCount: response.data?.count ?? -1,
            etag: response.etag
        )
    }

    func testConditionalFetchFromConcurrentFunctionCompletesWhileMainIsBlocked() async throws {
        let url = try XCTUnwrap(URL(string: "https://blocked.example.com/rss.xml"))
        MockURLProtocol.mockResponses[url] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: ["ETag": "\"v1\""], data: Data("body".utf8), redirectURL: nil
        )
        let session = try XCTUnwrap(mockSession)
        let reading = Box<FetchReading>()

        let elapsed = try await elapsedWithMainBlocked {
            reading.set(try await Self.conditionalFetchFromConcurrent(url, session: session))
        }

        XCTAssertEqual(reading.value?.wasModified, true)
        XCTAssertEqual(reading.value?.byteCount, 4)
        XCTAssertEqual(reading.value?.etag, "\"v1\"")
        assertDidNotWaitForMain(elapsed, "conditionalFetch from a @concurrent function")
    }

    func testConditionalFetch304FromConcurrentFunctionCompletesWhileMainIsBlocked() async throws {
        let url = try XCTUnwrap(URL(string: "https://blocked.example.com/unchanged.xml"))
        MockURLProtocol.mockResponses[url] = MockURLProtocol.MockResponse(
            statusCode: 304, headers: [:], data: nil, redirectURL: nil
        )
        let session = try XCTUnwrap(mockSession)
        let reading = Box<FetchReading>()

        let elapsed = try await elapsedWithMainBlocked {
            reading.set(try await Self.conditionalFetchFromConcurrent(url, etag: "\"v1\"", session: session))
        }

        XCTAssertEqual(reading.value?.wasModified, false)
        XCTAssertEqual(reading.value?.byteCount, -1, "a 304 carries no body")
        XCTAssertEqual(reading.value?.etag, "\"v1\"", "a 304 keeps the caller's validator")
        assertDidNotWaitForMain(elapsed, "conditionalFetch 304 from a @concurrent function")
    }

    /// The error path must not need main either: a cancelled fetch throws straight away.
    func testCancelledConditionalFetchThrowsWhileMainIsBlocked() async throws {
        let url = try XCTUnwrap(URL(string: "https://blocked.example.com/slow.xml"))
        MockURLProtocol.mockResponses[url] = MockURLProtocol.MockResponse(
            statusCode: 200, headers: [:], data: Data("late".utf8), redirectURL: nil, delay: 10
        )
        let session = try XCTUnwrap(mockSession)
        let threw = Counter()

        let elapsed = await elapsedWithMainBlocked {
            let task = Task {
                try await Self.conditionalFetchFromConcurrent(url, session: session)
            }
            task.cancel()
            do {
                _ = try await task.value
            } catch {
                threw.set(1)
            }
        }

        XCTAssertEqual(threw.value, 1, "a cancelled fetch must throw rather than return a response")
        assertDidNotWaitForMain(elapsed, "cancelled conditionalFetch")
    }

    /// The fetch phase end to end, mixing a body, a 304 and a failure, with main unavailable.
    func testFetchPhaseCompletesWhileMainIsBlocked() async throws {
        let rss = try makeRequest("https://blocked.example.com/a.xml", body: Self.largeRSSBody(items: 3))
        let unchanged = try makeRequest("https://blocked.example.com/b.xml", body: Data())
        MockURLProtocol.mockResponses[try XCTUnwrap(URL(string: unchanged.url))] =
            MockURLProtocol.MockResponse(statusCode: 304, headers: [:], data: nil, redirectURL: nil)
        let broken = try makeRequest("https://blocked.example.com/c.xml", body: Data("not a feed".utf8))
        let session = try XCTUnwrap(mockSession)
        let results = Box<FetchPhaseResults>()

        let elapsed = await elapsedWithMainBlocked {
            results.set(await BackgroundFeedSync.parseAllFeedsInBackground(
                requests: [rss, unchanged, broken], session: session
            ))
        }

        let phase = try XCTUnwrap(results.value)
        XCTAssertEqual(phase.parsed.count, 2)
        XCTAssertEqual(phase.parsed.first { $0.feedID == rss.id }?.articles.count, 3)
        XCTAssertEqual(phase.parsed.first { $0.feedID == unchanged.id }?.wasModified, false)
        XCTAssertEqual(phase.failures.map(\.id), [broken.id])
        XCTAssertTrue(phase.hadAnySuccess)
        assertDidNotWaitForMain(elapsed, "parseAllFeedsInBackground")
    }

    @concurrent nonisolated private static func diffFromConcurrent(
        managed: [OPMLSubscriptionManager.ManagedFeedSnapshot],
        remote: [OPMLParser.ParsedFeed]
    ) async -> OPMLSubscriptionManager.OPMLDiff {
        OPMLSubscriptionManager.computeDiff(
            fetched: OPMLSubscriptionManager.FetchedOPML(
                wasModified: true, feeds: remote, opmlTitle: nil, lastModified: nil, etag: nil
            ),
            managed: managed,
            defaultCategory: "General"
        )
    }

    /// `computeDiff`, `matchURL` and `FeedURLNormalizer.httpOnlyDomains` from the pool. The
    /// http-only domain is the case that reads the static set.
    func testOPMLDiffAndURLNormalizerRunFromConcurrentFunctionWhileMainIsBlocked() async throws {
        let kept = try makeRequest("https://kept.example.com/rss.xml", body: Data())
        let exempt = try makeRequest("http://scripting.com/rss.xml", body: Data())
        let gone = try makeRequest("https://gone.example.com/rss.xml", body: Data())
        let managed = [
            // Stored upgraded to https, listed remotely as http: must still match.
            OPMLSubscriptionManager.ManagedFeedSnapshot(
                id: kept.id, url: "https://moved.example.com/rss.xml",
                sourceURL: "https://kept.example.com/rss.xml"
            ),
            OPMLSubscriptionManager.ManagedFeedSnapshot(id: exempt.id, url: exempt.url, sourceURL: nil),
            OPMLSubscriptionManager.ManagedFeedSnapshot(id: gone.id, url: gone.url, sourceURL: nil)
        ]
        let remote = [
            OPMLParser.ParsedFeed(url: "http://kept.example.com/rss.xml", title: "Kept", category: "Tech"),
            OPMLParser.ParsedFeed(url: "http://scripting.com/rss.xml", title: "Exempt", category: "Tech")
        ]
        let diff = Box<OPMLSubscriptionManager.OPMLDiff>()

        let elapsed = await elapsedWithMainBlocked {
            diff.set(await Self.diffFromConcurrent(managed: managed, remote: remote))
        }

        let computed = try XCTUnwrap(diff.value)
        XCTAssertTrue(computed.feedsToAdd.isEmpty, "both remote feeds are already managed")
        XCTAssertEqual(computed.feedIDsToDeactivate, [gone.id])
        XCTAssertTrue(computed.feedIDsToReactivate.isEmpty)
        assertDidNotWaitForMain(elapsed, "computeDiff from a @concurrent function")
    }

    func testBackfillDerivedArticleFieldsFromDetachedTaskCompletesAndSetsItsFlag() async throws {
        let key = "hasCompletedDerivedArticleFieldsBackfill_v1"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let context = ModelContext(container)
        for index in 0..<3 {
            let article = Article(
                title: "Old \(index)", link: "https://example.com/old/\(index)",
                articleDescription: "<p>Body \(index)</p>",
                publishedDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                guid: "old-\(index)", feed: nil
            )
            article.plainTextDescription = nil
            article.isMinimalContentCached = nil
            context.insert(article)
        }
        try context.save()

        let container = try XCTUnwrap(self.container)
        let elapsed = await elapsedWithMainBlocked {
            await Task.detached {
                await DatabaseMigration.shared.backfillDerivedArticleFields(container: container)
            }.value
        }

        XCTAssertTrue(UserDefaults.standard.bool(forKey: key), "a full pass must set the completion flag")
        let filled = try ModelContext(container).fetch(FetchDescriptor<Article>())
        XCTAssertEqual(filled.count, 3)
        XCTAssertTrue(filled.allSatisfy { $0.plainTextDescription != nil && $0.isMinimalContentCached != nil })
        assertDidNotWaitForMain(elapsed, "backfillDerivedArticleFields from a detached task")
    }

    /// A value a `@Sendable` closure can write and the test can read afterwards.
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        func set(_ newValue: Value) { lock.lock(); stored = newValue; lock.unlock() }
        var value: Value? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    // MARK: - Canonical form and digest

    /// Every field of a parsed article, in a fixed order. Compared as text so a failure in
    /// the concurrent test shows the differing field.
    nonisolated private static func canonical(_ article: RSSParser.ParsedArticle) -> String {
        [
            article.title, article.link, article.description ?? "∅", article.content ?? "∅",
            article.contentEncoded ?? "∅", article.imageUrl ?? "∅",
            article.publishedDate.map { String($0.timeIntervalSince1970) } ?? "∅",
            article.author ?? "∅", article.guid, article.redditSubreddit ?? "∅",
            article.redditCommentsUrl ?? "∅", article.redditPostId ?? "∅",
            article.audioUrl ?? "∅", article.audioDuration.map { String($0) } ?? "∅",
            article.audioType ?? "∅"
        ].joined(separator: "\u{1F}")
    }

    /// SHA-256 over the UTF-8 bytes, so "identical" means byte-identical.
    nonisolated private static func digest(_ records: [String]) -> String {
        let joined = records.joined(separator: "\u{1E}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A value a `@Sendable` closure can write and the test can read afterwards.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        func set(_ newValue: Int) { lock.lock(); stored = newValue; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return stored }
    }

    // MARK: - Golden digests (captured at 03bfb65, before the isolation change)

    private static let rssFeedLevelGolden = "26b158ca422f753dd97ce62eee6aa2507ff22e08fd0d379dd48ff5a993614591"
    private static let rssGolden = "1329c7fc4f8b270ecb78b4356abe402756d19a8b971c4dc9495fddc6d871cad8"
    private static let atomGolden = "ddb130c5c697c4c6fa14b9c4b3971b778651d329d9846bd2630aa03e352f3663"
    private static let jsonFeedLevelGolden = "78afeea29c820143285addfcf7474664db6d0d8e670a449ff9e476785b3b283d"
    private static let jsonFeedGolden = "682ca59fff961bfbdc5a1524d7973b0882839ae7007646ca5ee3e003cae8ce8a"
    private static let redditPostsGolden = "cd6b2995e147dcd29465551f810abecfe9ed4c6b9104fdb4653755d24f9c3c8d"
    private static let redditArticlesGolden = "05e4b1792369978f92d6733433ad5cbbb35a70a95646f398b4d2290680f5d2af"
    private static let redditCommentsGolden = "3ca40147918ada83323a5a5279a13dfb2d0676b2171eb74a126dbb34419af4a1"
    private static let opmlGolden = "b42ac37038701779ef2994ae14576cafbfaaf0de55ddac224ac29fbe0d0a642e"
    private static let texturizerGolden = "3a157783087cfac90969b120cdea69f7e990f34040f52b7cb39791c8cd609dd0"

    // MARK: - Fixtures

    private static let rssFixture = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"
         xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/"
         xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
    <channel>
      <title>  The "Daily"   Feed -- News  </title>
      <description>It's   the feed... for 'everyone'</description>
      <itunes:image href="https://example.com/channel.jpg"/>
      <cloud domain="rpc.example.com" port="5337" path="/rsscloud" registerProcedure="notify" protocol="http-post"/>
      <item>
        <title>Biden &#8216;Dark Days&#8217; -- "Trump" isn't 9x9 in the '90s...</title>
        <link> https://example.com/one </link>
        <guid>guid-one</guid>
        <pubDate>Mon, 02 Nov 2026 10:30:00 +0000</pubDate>
        <dc:creator>  Jane   Doe </dc:creator>
        <description><![CDATA[<p>She said "hello" &amp; left -- 'til 5' 10" tall.</p><img src="https://example.com/inline.png" alt="x">]]></description>
        <content:encoded><![CDATA[<p>"Quoted" text---with dashes.</p><pre>keep "this" -- raw</pre><code>'x'</code><p>3x4 and 0x1F 'twas (tm)</p>]]></content:encoded>
      </item>
      <item>
        <title>Podcast: Episode 12 &amp; more</title>
        <link>https://example.com/ep12</link>
        <guid>ep-12</guid>
        <pubDate>Tue, 03 Nov 2026 08:00:00 -0500</pubDate>
        <enclosure url="https://example.com/ep12.mp3" type="audio/mpeg" length="12345"/>
        <itunes:duration>01:02:03</itunes:duration>
        <itunes:image href="https://example.com/ep12.jpg"/>
        <description>Plain 'description' with "quotes" and a dash - here</description>
      </item>
      <item>
        <title>No guid, media thumbnail</title>
        <link>https://example.com/three</link>
        <media:thumbnail url="https://example.com/thumb.jpg"/>
        <description>Short &lt;b&gt;escaped&lt;/b&gt; markup &#38; an ampersand</description>
      </item>
      <item>
        <title>Reddit style post</title>
        <link>https://www.reddit.com/r/swift/comments/abc123/a_post/</link>
        <guid>t3_abc123</guid>
        <content:encoded><![CDATA[<div>submitted by /u/someone t3_abc123 <a href="x">[link]</a></div>]]></content:encoded>
      </item>
      <item>
        <title>Image enclosure &amp; bad date</title>
        <link>https://example.com/five</link>
        <guid>guid-five</guid>
        <pubDate>not a date</pubDate>
        <enclosure url="https://example.com/five.jpg" type="image/jpeg" length="1"/>
        <itunes:duration>-5</itunes:duration>
      </item>
      <item>
        <title>Falls back to the channel image</title>
        <link>https://example.com/six</link>
        <guid>guid-six</guid>
        <pubDate>2026-11-04T12:00:00Z</pubDate>
        <itunes:duration>754</itunes:duration>
        <enclosure url="https://example.com/six.m4a" type="audio/x-m4a" length="2"/>
      </item>
    </channel>
    </rss>
    """

    private static let atomFixture = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Atom "Feed"</title>
      <subtitle>An Atom feed -- with a subtitle</subtitle>
      <entry>
        <title>Atom entry "one" isn't RSS</title>
        <link rel="alternate" type="text/html" href="https://example.com/atom/1"/>
        <link rel="self" href="https://example.com/atom/1.xml"/>
        <id>tag:example.com,2026:1</id>
        <published>2026-11-02T10:30:00.123Z</published>
        <updated>2026-11-03T10:30:00Z</updated>
        <author><name>Ada</name></author>
        <summary>Summary with 'single' quotes...</summary>
        <content type="html">&lt;p&gt;Body "text" -- here&lt;/p&gt;&lt;img src='https://example.com/atom.png'/&gt;</content>
      </entry>
      <entry>
        <title>Second entry</title>
        <link href="https://example.com/atom/2"/>
        <id>tag:example.com,2026:2</id>
        <updated>2026-11-05T09:00:00+01:00</updated>
        <summary>Only a summary</summary>
      </entry>
    </feed>
    """

    private static let jsonFeedFixture = """
    {
      "version": "https://jsonfeed.org/version/1.1",
      "title": "  JSON   \\"Feed\\"  ",
      "description": "A JSON feed -- described",
      "items": [
        {
          "id": "json-1",
          "url": "https://example.com/json/1",
          "title": "It's a \\"JSON\\" item &amp; more...",
          "summary": "A 'summary' -- with dashes",
          "content_html": "<p>\\"Hello\\" world -- 9x9</p><pre>raw \\"code\\"</pre><img src=\\"https://example.com/j1.png\\">",
          "image": "https://example.com/j1-banner.png",
          "date_published": "2026-11-02T10:30:00Z",
          "authors": [{"name": "Grace"}]
        },
        {
          "id": "json-2",
          "external_url": "https://example.com/json/2-external",
          "content_text": "Plain   text\\nwith 'quotes' and   spaces",
          "date_published": "2026-11-03T10:30:00.500-08:00",
          "author": {"name": "Linus"},
          "attachments": [{"url": "https://example.com/j2.mp3", "mime_type": "audio/mpeg", "duration_in_seconds": 321}]
        },
        {
          "id": 3,
          "url": "https://example.com/json/3",
          "title": "Numeric id, no date"
        }
      ]
    }
    """

    private static let redditFixture = """
    {"kind":"Listing","data":{"children":[
      {"kind":"t3","data":{"id":"aaa111","title":"A &quot;quoted&quot; title &amp; more","author":"alice",
        "subreddit":"swift","permalink":"/r/swift/comments/aaa111/a_title/","created_utc":1793615400.0,
        "url":"https://example.com/external","selftext":"","score":42,"num_comments":7,
        "preview":{"images":[{"source":{"url":"https://preview.redd.it/a.jpg?width=640&amp;s=abc","width":640,"height":480}}]}}},
      {"kind":"t3","data":{"id":"bbb222","title":"Text post isn't a link","author":"bob",
        "subreddit":"swift","permalink":"/r/swift/comments/bbb222/text/","created_utc":1793619000.5,
        "url":"https://www.reddit.com/r/swift/comments/bbb222/text/","selftext":"Body with \\"quotes\\" -- and dashes",
        "selftext_html":"&lt;div&gt;Body&lt;/div&gt;","score":3,"num_comments":0,"thumbnail":"self",
        "media_embed":{"content":"&lt;iframe src=&quot;https://video.example.com/1&quot;&gt;&lt;/iframe&gt;","width":640,"height":360}}},
      {"kind":"t3","data":{"id":"ccc333","title":"Gallery","author":"carol",
        "subreddit":"pics","permalink":"/r/pics/comments/ccc333/gallery/","created_utc":1793622600.0,
        "url":"https://www.reddit.com/gallery/ccc333","score":100,"num_comments":12,
        "gallery_data":{"items":[{"media_id":"m1"},{"media_id":"m2"},{"media_id":"m3"}]},
        "media_metadata":{
          "m1":{"status":"valid","e":"Image","s":{"x":1000,"y":800,"u":"https://i.redd.it/m1.jpg?a=1&amp;b=2"}},
          "m2":{"status":"valid","e":"AnimatedImage","s":{"x":320,"y":240,"gif":"https://i.redd.it/m2.gif","mp4":"https://i.redd.it/m2.mp4?x=1&amp;y=2"}},
          "m3":{"status":"failed"}}}},
      {"kind":"t1","data":{"id":"not-a-post"}}
    ]}}
    """

    private static let redditCommentsFixture = """
    [
      {"kind":"Listing","data":{"children":[
        {"kind":"t3","data":{"id":"ppp999","title":"Post &amp; comments","author":"op_user","subreddit":"swift",
          "permalink":"/r/swift/comments/ppp999/post/","created_utc":1793615400.0,"url":"https://example.com/p"}}]}},
      {"kind":"Listing","data":{"children":[
        {"kind":"t1","data":{"id":"c1","author":"AutoModerator","body":"rules","score":1,"created_utc":1793615500.0}},
        {"kind":"t1","data":{"id":"c2","author":"reader","body":"Nice &amp;lt;b&amp;gt; &gt; post","body_html":"&lt;p&gt;Nice&lt;/p&gt;",
          "score":5,"created_utc":1793615600.0,
          "replies":{"kind":"Listing","data":{"children":[
            {"kind":"t1","data":{"id":"c3","author":"op_user","body":"Thanks &quot;reader&quot;","score":2,"created_utc":1793615700.0,"replies":""}},
            {"kind":"more","data":{"id":"more1"}}]}}}},
        {"kind":"t1","data":{"id":"c4","author":"other","body":"Plain","created_utc":1793615800.0}}
      ]}}
    ]
    """

    private static let opmlFixture = """
    \u{FEFF}<?xml version="1.0" encoding="UTF-8"?>
    <!-- exported -->
    <opml version="2.0">
      <head><title>  My "Subscriptions"  </title></head>
      <body>
        <outline text="Tech News">
          <outline type="rss" text="Feed One" title="Feed One" xmlUrl="https://one.example.com/rss"/>
          <outline type="rss" text= "Spaced & "Quoted" Feed" title= "Spaced & "Quoted" Feed" xmlUrl="http://two.example.com/feed?a=1&b=2"/>
          <outline text="Nested">
            <outline type="rss" text="Deep" xmlUrl="https://deep.example.com/atom.xml"/>
          </outline>
          <outline type="rss" text="After Nested" XMLURL="https://after.example.com/rss"/>
        </outline>
        <outline type="rss" text="Feedland" xmlUrl="https://land.example.com/rss" category="all,Bloggers,tech"/>
        <outline type="rss" text="" xmlUrl="https://untitled.example.com/rss"/>
        <outline type="link" url="https://not-a-feed.example.com"/>
      </body>
    </opml>
    """

    private static let texturizerInputs: [String] = [
        "\"Hello,\" she said -- 'goodbye' isn't the '90s...",
        "It's 6' 2\" tall, 9x9 wide, 0x1F hex and 1,000x2.5 big",
        "<p>\"Quoted\" <code>\"raw\" -- code</code> and <pre>'pre' --- text</pre> then \"more\"</p>",
        "'Tis 'twas 'TIL 'bout 'em 'cause 'nuff 'round 'tain't 'twere 'twill",
        "A -- B --- C - D xn--domain 10--20 word--word",
        "'0.42' and \"42\" and '99 problems (tm) ``backticks''",
        "<a href=\"https://example.com/?q='x'\">Link's \"text\"</a><br/><script>var s = \"x\" -- 'y';</script>",
        "Unicode: café’s “already” curly — fine… naïve 'quote'",
        "<tt>'keep'</tt><kbd>\"keep\"</kbd><style>a{content:\"--\"}</style>(\"paren\") [\"bracket\"] {'brace'}",
        "",
        "plain text with nothing to change",
        "Ends with quote\" and starts 'mid-word's possessive' multi\nline -- \"text\"\n'again'"
    ]
}
