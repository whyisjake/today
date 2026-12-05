//
//  SyncRequestQueueTests.swift
//  TodayTests
//
//  U5 of the periodic-sync plan: launch and every return to the foreground run an automatic
//  pass, which fetches only due feeds. Pull to refresh asks for everything. When the two
//  overlap, the full request must not be dropped — before this, `TodayView.refreshFeeds`
//  returned immediately if any sync was running, so pulling to refresh during the launch
//  pass did nothing at all.
//

import XCTest
import SwiftData
@testable import Today

@MainActor
final class SyncRequestQueueTests: XCTestCase {

    private var container: ModelContainer!
    private var manager: BackgroundSyncManager!

    private static let rssBody = """
    <?xml version="1.0"?>
    <rss version="2.0"><channel><title>T</title>
    <item><title>One</title><link>https://example.com/1</link><guid>g1</guid></item>
    </channel></rss>
    """

    override func setUp() async throws {
        try await super.setUp()
        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]

        manager = BackgroundSyncManager()
        manager.modelContainer = container
        manager.sessionOverride = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        MockURLProtocol.mockResponses.removeAll()
        UserDefaults.standard.removeObject(forKey: "com.today.lastGlobalSyncDate")
        manager = nil
        container = nil
        try await super.tearDown()
    }

    /// Pull to refresh during an automatic pass: the automatic pass fetches only the due
    /// feed, then the queued full pass fetches everything, and the spinner flag covers both.
    func testFullSyncRequestedMidPassRunsAfterwards() async throws {
        let freshURL = "https://fresh.example.com/rss.xml"
        let dueURL = "https://due.example.com/rss.xml"
        try addFeed(url: freshURL, delay: 0, lastAttempt: Date())
        try addFeed(url: dueURL, delay: 1, lastAttempt: nil)

        let manager = manager!
        let automatic = Task { await manager.performBackgroundSync(policy: .automatic) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(manager.isSyncInProgress)

        let pull = await manager.performBackgroundSync(policy: .userInitiated)
        XCTAssertEqual(pull, .skippedAlreadyRunning, "queued, not run concurrently")

        let result = await automatic.value
        guard case .ran(let outcome) = result else { return XCTFail("expected a pass, got \(result)") }
        XCTAssertEqual(outcome.attempted, 2, "the last pass was the queued full one")
        XCTAssertFalse(manager.isSyncInProgress)

        let fresh = try fetch(freshURL)
        XCTAssertNotNil(fresh.lastFetched, "the fresh feed was fetched by the queued full pass")
    }

    /// The same, through `syncAndWait` — what pull to refresh actually calls. It must not
    /// return when the automatic pass ends, but when the full pass it queued has.
    func testSyncAndWaitDuringAnAutomaticPassWaitsForTheQueuedFullPass() async throws {
        let freshURL = "https://fresh.example.com/rss.xml"
        let dueURL = "https://due.example.com/rss.xml"
        try addFeed(url: freshURL, delay: 0, lastAttempt: Date())
        try addFeed(url: dueURL, delay: 1, lastAttempt: nil)

        let manager = manager!
        let automatic = Task { await manager.performBackgroundSync(policy: .automatic) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(manager.isSyncInProgress)

        await manager.syncAndWait()

        XCTAssertNotNil(try fetch(freshURL).lastFetched, "returned before the queued full pass ran")
        XCTAssertFalse(manager.isSyncInProgress)
        _ = await automatic.value
    }

    /// Activation while an automatic pass runs (scenePhase fires on every return) must not
    /// queue anything — the running pass already covers what is due.
    func testRepeatedAutomaticRequestsDoNotQueue() async throws {
        try addFeed(url: "https://due.example.com/rss.xml", delay: 0.5, lastAttempt: nil)

        let manager = manager!
        let first = Task { await manager.performBackgroundSync(policy: .automatic) }
        try await Task.sleep(for: .milliseconds(100))

        let second = await manager.performBackgroundSync(policy: .automatic)
        XCTAssertEqual(second, .skippedAlreadyRunning)

        guard case .ran(let outcome) = await first.value else { return XCTFail("expected a pass") }
        XCTAssertEqual(outcome.attempted, 1, "one pass, nothing queued")
    }

    /// A full request while a full pass is already running is covered by that pass.
    func testFullRequestDuringFullPassIsNotRepeated() async throws {
        let url = "https://slow.example.com/rss.xml"
        try addFeed(url: url, delay: 0.5, lastAttempt: nil)

        let manager = manager!
        let start = Date()
        let first = Task { await manager.performBackgroundSync(policy: .userInitiated) }
        try await Task.sleep(for: .milliseconds(100))
        _ = await manager.performBackgroundSync(policy: .userInitiated)
        _ = await first.value

        // One 0.5 s fetch lands at about 0.5 s; a repeated pass would land at about 1.0 s.
        let attempt = try XCTUnwrap(try fetch(url).lastSyncAttempt)
        XCTAssertLessThan(attempt.timeIntervalSince(start), 0.9, "the feed was not fetched a second time")
    }

    /// An automatic activation with nothing due makes no requests and finishes at once.
    func testActivationWithEverythingFreshIsANoOp() async throws {
        let url = "https://fresh.example.com/rss.xml" // unmapped: a request would record a 404
        try addFeed(url: url, delay: 0, lastAttempt: Date(), mapped: false)

        let result = await manager.performBackgroundSync(policy: .automatic)

        XCTAssertEqual(result, .ran(SyncOutcome()))
        XCTAssertEqual(try fetch(url).consecutiveSyncFailureCount ?? 0, 0)
    }

    // MARK: - Helpers

    private func addFeed(url: String, delay: TimeInterval, lastAttempt: Date?, mapped: Bool = true) throws {
        if mapped {
            var response = MockURLProtocol.MockResponse(
                statusCode: 200, headers: [:], data: Data(Self.rssBody.utf8), redirectURL: nil
            )
            response.delay = delay
            MockURLProtocol.mockResponses[URL(string: url)!] = response
        }
        let context = ModelContext(container)
        let feed = Feed(title: "Feed", url: url, category: "Tech")
        feed.lastSyncAttempt = lastAttempt
        context.insert(feed)
        try context.save()
    }

    private func fetch(_ url: String) throws -> Feed {
        try XCTUnwrap(
            try ModelContext(container)
                .fetch(FetchDescriptor<Feed>(predicate: #Predicate { $0.url == url }))
                .first
        )
    }
}
